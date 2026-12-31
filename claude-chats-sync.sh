#!/usr/bin/env bash
# claude-chat-sync: move Claude Code chats between computers through Google Drive (or any synced folder).
# https://github.com/basem-yasser/claude-chat-sync  (MIT licence; unofficial, not made by Anthropic)
#
#   push : pick chats on this computer and copy them to the synced folder.
#          Chats already there are updated automatically if you continued them here.
#   pull : copy the chats from the synced folder onto this computer (new ones, and newer copies).
#   status : show every shared chat and whether it is up to date. Changes nothing.
#
# Layout:  <Drive>/claude-chats/<project folder name>/<chat id>.jsonl   (same as the Windows version,
#          so chats can move between Windows, Linux and macOS)
#
# Usage:   bash claude-chats-sync.sh push|pull|status [--project DIR] [--drive DIR] [--pick "1,3"] [--use-drive]
#          bash claude-chats-sync.sh push --chat current|ID     (one chat, no questions)
#          bash claude-chats-sync.sh push --all                 (every shared chat, no questions)
#
# Needs only bash 3.2+ and standard tools (sed, grep, awk, stat, date, cp): Linux, macOS, Git Bash.

CLAUDE_HOME="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_PROJECTS="$CLAUDE_HOME/projects"
CONFIG_FILE="$CLAUDE_HOME/chat-sync-drive.txt"
SKIP_FILE="$CLAUDE_HOME/chat-sync-skip.txt"   # Drive projects pull should never ask about
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

ACTION=""; PROJECT=""; DRIVE_ROOT=""; PICK=""; PICK_SET=0; CHAT=""; ALL=0; USE_LAPTOP=0; NO_QUESTIONS=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
    C_DIM=$'\033[90m'; C_BOLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_DIM=""; C_BOLD=""; C_OFF=""
fi

# ---------- helpers ----------

usage() {
    cat <<'EOF'
Usage: bash claude-chats-sync.sh push|pull [options]

  push               Pick chats on this computer and copy them to Google Drive.
  pull               Copy the chats on Google Drive onto this computer.

  --project DIR      The project's code folder (default: this folder, or a menu).
  --drive DIR        The synced folder to use, e.g. ~/gdrive (found and remembered otherwise).
  --pick "1,3"       push only: chat numbers to add, e.g. "1,3" or "2-4", or "none".
  --use-drive        pull only: when a chat was continued on both computers, take the
                     Drive copy without asking (this computer's copy is backed up first).
  status             Show every shared chat and whether it is up to date. Changes nothing.
  --chat ID          push only: just this chat, with no questions. ID is a chat id, its
                     start, or "current" (the Claude Code session this runs in).
  --all              push only: update every shared chat, with no questions.
  --use-laptop       push only: when a chat was continued on both computers, replace the
                     Drive copy without asking (the Drive copy is backed up first).
EOF
}

die() { printf '%sError: %s%s\n' "$C_YELLOW" "$*" "$C_OFF" >&2; exit 1; }

# Claude Code names a project's chat folder after its path: every non letter/digit becomes '-'.
encode() { printf '%s' "$1" | sed -E 's#[/\\]+$##; s#[^A-Za-z0-9]#-#g'; }
lower()  { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
leaf()   { printf '%s' "$1" | sed -E 's#[/\\]+$##; s#.*[/\\]##'; }

fsize() { wc -c < "$1" | tr -d ' '; }
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }                       # GNU, then BSD/macOS
fmt_time() { date -d "@$1" '+%d %b %H:%M' 2>/dev/null || date -r "$1" '+%d %b %H:%M'; }
fmt_size() { awk -v b="$1" 'BEGIN { if (b >= 1048576) printf "%.1f MB", b / 1048576; else printf "%d KB", b / 1024 + 0.5 }'; }

list_chats() {  # chat file names in a folder, newest first
    ls -1t "$1" 2>/dev/null | grep '\.jsonl$' || true
}

chat_cwd() {
    head -n 300 "$1" | grep -o '"cwd":"[^"]*"' | head -n 1 | sed -e 's/^"cwd":"//; s/"$//; s/\\\\/\\/g'
}

chat_title() {
    # The chat's name as Claude Code shows it (yours if you renamed it, else the one it made),
    # or the first message for a chat that has no name yet. Claude Code writes the name again
    # every few messages, so the end of the file has the latest one.
    local t="" key
    for key in customTitle aiTitle; do
        t=$( { head -n 300 "$1"; tail -c 65536 "$1"; } 2>/dev/null \
            | grep -aoE "\"$key\":\"([^\"\\\\]|\\\\.)+\"" | tail -n 1 | sed -e "s/^\"$key\":\"//; s/\"\$//")
        if [ -n "$t" ]; then break; fi
    done
    if [ -z "$t" ]; then
        t=$(head -n 300 "$1" | grep '"type":"user"' | grep -v '"tool_result"' | grep -v '"isMeta":true' \
            | sed -nE \
                -e 's/.*"message":\{"role":"user","content":"(([^"\\]|\\.)*)".*/\1/p' \
                -e 's/.*"message":\{"role":"user","content":\[\{"type":"text","text":"(([^"\\]|\\.)*)".*/\1/p' \
            | grep -v '^[[:space:]]*<' | head -n 1)
    fi
    t=$(printf '%s' "$t" | sed -e 's/\\[nrt]/ /g; s/\\"/"/g; s/\\\\/\\/g' | tr -s '[:space:]' ' ' \
        | sed -e 's/^ //; s/ $//')
    if [ -z "$t" ]; then t="(no message)"; fi
    printf '%s' "$t" | awk '{ if (length($0) > 60) print substr($0, 1, 57) "..."; else print }'
}

find_project_dir() {  # the chat folder for an encoded name, matched without regard to case
    local want name
    want=$(lower "$1")
    for name in $(ls -1 "$CLAUDE_PROJECTS" 2>/dev/null); do
        if [ "$(lower "$name")" = "$want" ] && [ -d "$CLAUDE_PROJECTS/$name" ]; then
            printf '%s' "$CLAUDE_PROJECTS/$name"; return
        fi
    done
}

project_path_for_dir() {  # sets PP_PATH (the project path a chat folder belongs to) and PP_FOREIGN
    local dir="$1" want f c
    want=$(lower "$(basename "$dir")")
    PP_PATH=""; PP_FOREIGN=0
    for f in $(list_chats "$dir" | head -n 10); do
        c=$(chat_cwd "$dir/$f")
        if [ -z "$c" ]; then continue; fi
        # Chats pulled from another computer carry that computer's path: prefer one made here.
        if [ "$(lower "$(encode "$c")")" = "$want" ]; then PP_PATH="$c"; PP_FOREIGN=0; return; fi
        if [ -z "$PP_PATH" ]; then PP_PATH="$c"; PP_FOREIGN=1; fi
    done
}

abs_path() {  # absolute path, also for a folder that doesn't exist on this computer
    local p="$1"
    case "$p" in "~") p="$HOME" ;; "~/"*) p="$HOME/${p#\~/}" ;; esac
    if [ -d "$p" ]; then (cd "$p" && pwd -P); return; fi
    case "$p" in /*) printf '%s' "$p" ;; *) printf '%s/%s' "$(pwd -P)" "$p" ;; esac
}

set_local_project() {
    LOCAL_PATH=$(abs_path "$1")
    local name; name=$(encode "$LOCAL_PATH")
    LOCAL_DIR=$(find_project_dir "$name")
    if [ -z "$LOCAL_DIR" ]; then
        LOCAL_DIR="$CLAUDE_PROJECTS/$name"
        mkdir -p "$LOCAL_DIR" || die "Could not create $LOCAL_DIR"
    fi
    LOCAL_LABEL=$(leaf "$LOCAL_PATH")
}

resolve_local_project() {
    if [ -n "$PROJECT" ]; then set_local_project "$PROJECT"; return; fi

    # Run from inside the project folder? Use it.
    local here; here=$(pwd -P)
    if [ -n "$(find_project_dir "$(encode "$here")")" ]; then set_local_project "$here"; return; fi

    # Otherwise ask.
    local n=0 name d count p ans note
    local -a dirs paths
    echo
    echo "${C_CYAN}Which project?${C_OFF}"
    for name in $(ls -1t "$CLAUDE_PROJECTS" 2>/dev/null); do
        d="$CLAUDE_PROJECTS/$name"
        if [ ! -d "$d" ]; then continue; fi
        count=$(list_chats "$d" | wc -l | tr -d ' ')
        if [ "$count" -eq 0 ]; then continue; fi
        n=$((n + 1))
        project_path_for_dir "$d"; p="$PP_PATH"; if [ -z "$p" ]; then p="$name"; fi
        note=""; if [ "$PP_FOREIGN" -eq 1 ]; then note=", from another computer"; fi
        dirs[$n]="$d"; paths[$n]="$p"
        printf '  %2d) %s   (%s chats%s)\n' "$n" "$p" "$count" "$note"
    done
    echo "   0) Type a project folder path (e.g. a project that has no chats on this computer yet)"
    read -r -p "Number: " ans || die "No answer."
    if [ "$ans" = "0" ]; then
        read -r -p "Project folder path: " p || die "No answer."
        p="${p%\"}"; p="${p#\"}"
        set_local_project "$p"; return
    fi
    case "$ans" in ''|*[!0-9]*) die "No project number '$ans'." ;; esac
    if [ "$ans" -lt 1 ] || [ "$ans" -gt "$n" ]; then die "No project number $ans."; fi
    LOCAL_DIR="${dirs[$ans]}"; LOCAL_PATH="${paths[$ans]}"; LOCAL_LABEL=$(leaf "$LOCAL_PATH")
}

resolve_drive_root() {
    if [ -n "$DRIVE_ROOT" ]; then
        DRIVE_ROOT=$(abs_path "$DRIVE_ROOT")
        [ -d "$DRIVE_ROOT" ] || die "Folder not found: $DRIVE_ROOT"
        return
    fi
    if [ -f "$CONFIG_FILE" ]; then
        local saved; saved=$(head -n 1 "$CONFIG_FILE" | tr -d '\r')
        if [ -n "$saved" ] && [ -d "$saved" ]; then DRIVE_ROOT="$saved"; return; fi
    fi
    local c
    for c in "$HOME"/Library/CloudStorage/GoogleDrive-*/"My Drive" \
             "/Volumes/GoogleDrive/My Drive" \
             "$HOME/Google Drive/My Drive" "$HOME/Google Drive" "$HOME/GoogleDrive" \
             "$HOME/gdrive" "$HOME/google-drive" \
             "$HOME"/Insync/*/"My Drive" "$HOME"/Insync/*/"Google Drive"; do
        if [ -d "$c" ]; then DRIVE_ROOT="$c"; break; fi
    done
    if [ -z "$DRIVE_ROOT" ]; then
        echo
        echo "${C_YELLOW}Google Drive folder not found.${C_OFF}"
        echo "On macOS install Google Drive for desktop. On Linux mount your Drive with rclone"
        echo "(see the README), or use any folder that syncs, such as Dropbox or Nextcloud."
        read -r -p "Synced folder (e.g. ~/gdrive): " DRIVE_ROOT || die "No answer."
        DRIVE_ROOT="${DRIVE_ROOT%\"}"; DRIVE_ROOT="${DRIVE_ROOT#\"}"
        DRIVE_ROOT=$(abs_path "$DRIVE_ROOT")
        [ -d "$DRIVE_ROOT" ] || die "Folder not found: $DRIVE_ROOT"
    fi
    mkdir -p "$CLAUDE_HOME" && printf '%s\n' "$DRIVE_ROOT" > "$CONFIG_FILE"
    echo "${C_DIM}Using synced folder: $DRIVE_ROOT${C_OFF}"
}

sync_state() {
    # Compares what is inside the two copies, not file times (an open chat keeps getting a new time).
    # A chat file only grows, so when one copy is the start of the other, the longer one is ahead.
    #   missing  = not at destination        same  = identical
    #   newer    = $1 is ahead               older = $2 is ahead
    #   diverged = continued on both computers since they last matched
    if [ ! -f "$2" ]; then echo missing; return; fi
    local a b n
    a=$(fsize "$1"); b=$(fsize "$2")
    if [ "$a" -lt "$b" ]; then n=$a; else n=$b; fi
    if ! cmp -s <(head -c "$n" "$1") <(head -c "$n" "$2"); then echo diverged; return; fi
    if [ "$a" -eq "$b" ]; then echo same
    elif [ "$a" -gt "$b" ]; then echo newer
    else echo older; fi
}

save_chat_backup() {  # id, folder, label: keeps a copy outside the projects folder (not shown as a chat)
    BACKUP_DIR="$CLAUDE_HOME/chat-sync-backups/$(date '+%Y-%m-%d_%H%M%S')/$3"
    mkdir -p "$BACKUP_DIR" || die "Could not create $BACKUP_DIR"
    copy_chat "$1" "$2" "$BACKUP_DIR"
}

copy_chat() {  # id, from folder, to folder
    cp -p "$2/$1.jsonl" "$3/" 2>/dev/null || cp "$2/$1.jsonl" "$3/" || die "Could not copy chat $1"
    # A chat can have a folder with the same id (sub-agent chats, large tool outputs).
    if [ -d "$2/$1" ]; then
        mkdir -p "$3/$1" || die "Could not create $3/$1"
        cp -Rp "$2/$1/." "$3/$1/" 2>/dev/null || cp -R "$2/$1/." "$3/$1/" || die "Could not copy $2/$1"
    fi
}

parse_pick() {  # sets PICKED to the chosen numbers, without repeats
    local text="$1" max="$2" part a b i
    PICKED=" "
    for part in $(printf '%s' "$text" | tr ',' ' '); do
        case "$part" in
            *-*) a="${part%%-*}"; b="${part#*-}" ;;
            *)   a="$part"; b="$part" ;;
        esac
        case "$a" in ''|*[!0-9]*) die "Not a number: $part" ;; esac
        case "$b" in ''|*[!0-9]*) die "Not a number: $part" ;; esac
        if [ "$a" -lt 1 ] || [ "$b" -gt "$max" ] || [ "$a" -gt "$b" ]; then die "No chat number $part."; fi
        i=$a
        while [ "$i" -le "$b" ]; do
            case "$PICKED" in *" $i "*) ;; *) PICKED="$PICKED$i " ;; esac
            i=$((i + 1))
        done
    done
}

# ---------- push ----------

inside_project() {  # true when run from a project folder that has Claude Code chats
    [ -n "$(find_project_dir "$(encode "$(pwd -P)")")" ]
}

local_chat_file() {  # the newest copy of a chat on this computer, in any project
    ls -1t "$CLAUDE_PROJECTS"/*/"$1.jsonl" 2>/dev/null | head -n 1
}

send_diverged() {  # id, local folder, drive folder, title: the chat was continued on both computers
    # Offers to replace Drive's copy with this computer's. Sets SENT_BACKUP to where Drive's copy
    # was saved, or to "" when the answer is no.
    local id="$1" ld="$2" dd="$3" title="$4" name ans
    name=$(basename "$dd")
    SENT_BACKUP=""
    echo
    echo "${C_YELLOW}'$title' ($name) was continued on both computers. Only one copy can be kept:${C_OFF}"
    printf '    Drive:          %8s, last changed %s\n' "$(fmt_size "$(fsize "$dd/$id.jsonl")")" "$(fmt_time "$(mtime "$dd/$id.jsonl")")"
    printf '    This computer:  %8s, last changed %s\n' "$(fmt_size "$(fsize "$ld/$id.jsonl")")" "$(fmt_time "$(mtime "$ld/$id.jsonl")")"
    if [ "$USE_LAPTOP" -eq 1 ]; then ans=y
    elif [ "$NO_QUESTIONS" -eq 1 ]; then
        echo "${C_YELLOW}  Not sent. To replace the Drive copy with this one (Drive's copy is backed up first),${C_OFF}"
        echo "${C_YELLOW}  push again with --use-laptop.${C_OFF}"
        ans=""
    else read -r -p "  Replace the Drive copy with this computer's? Drive's copy is backed up first. (y/N) " ans || ans=""; fi
    case "$ans" in
        y|Y|yes|YES|Yes)
            save_chat_backup "$id" "$dd" "$name-drive-copy"
            copy_chat "$id" "$ld" "$dd"
            SENT_BACKUP="$BACKUP_DIR" ;;
    esac
}

update_shared_chats() {  # sends every chat already on Drive that was continued here; sets ANY_SHARED
    # Shows only what changed: chats updated now, and chats to pull first. Up-to-date ones stay quiet.
    local drive_chats="$1" pd df id lf st project title line updated="" pull_first=""
    local nl=$'\n'
    ANY_SHARED=0
    for pd in "$drive_chats"/*/; do
        project=$(basename "$pd")
        if [ "$project" = "_sync-tool" ] || [ ! -d "$pd" ]; then continue; fi
        for df in $(list_chats "$pd"); do
            ANY_SHARED=1
            id="${df%.jsonl}"
            lf=$(local_chat_file "$id")
            if [ -z "$lf" ]; then continue; fi   # only on the other computer
            st=$(sync_state "$lf" "$pd$df")
            title=$(chat_title "$lf")
            line=$(printf '  %-16s %s' "$project" "$title")
            case "$st" in
                newer) copy_chat "$id" "$(dirname "$lf")" "${pd%/}"; updated="$updated$line$nl" ;;
                older) pull_first="$pull_first$line$nl" ;;
                diverged)
                    send_diverged "$id" "$(dirname "$lf")" "${pd%/}" "$title"
                    if [ -n "$SENT_BACKUP" ]; then updated="$updated$line   (Drive's old copy saved in $SENT_BACKUP)$nl"
                    else pull_first="$pull_first$line   (continued on both computers)$nl"; fi ;;
            esac
        done
    done
    if [ "$ANY_SHARED" -eq 0 ]; then return; fi
    echo
    if [ -n "$updated" ]; then printf '%sUpdated on Drive:\n%s%s' "$C_GREEN" "$updated" "$C_OFF"
    else echo "Nothing changed since your last push."; fi
    if [ -n "$pull_first" ]; then
        echo
        printf '%sNewer on Drive - pull these first:\n%s%s' "$C_YELLOW" "$pull_first" "$C_OFF"
    fi
}

copy_tool_to_drive() {  # keep a copy of this tool on Drive so the other computer can run it from there
    local tool_dir="$1/_sync-tool" f drive_root
    # Not needed when it already runs from inside the Drive (e.g. My Drive/claude-chat-sync).
    drive_root=$(abs_path "$(dirname "$1")")
    case "$(lower "$SCRIPT_DIR/")" in "$(lower "${drive_root%/}/")"*) return ;; esac
    if [ -d "$SCRIPT_DIR" ]; then
        mkdir -p "$tool_dir"
        for f in "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/*.ps1 "$SCRIPT_DIR"/*.cmd "$SCRIPT_DIR"/*.txt; do
            if [ -f "$f" ]; then cp "$f" "$tool_dir/"; fi
        done
        # The Claude Code skill, for the other computer too.
        if [ -f "$SCRIPT_DIR/skill/chat-sync/SKILL.md" ]; then
            mkdir -p "$tool_dir/skill/chat-sync" && cp "$SCRIPT_DIR/skill/chat-sync/SKILL.md" "$tool_dir/skill/chat-sync/"
        fi
    fi
}

push_done() {
    echo
    echo "Wait for your Drive to finish syncing before you pull on the other computer."
}

do_push() {
    if [ -n "$CHAT" ]; then do_push_chat; return; fi
    if [ "$ALL" -eq 1 ]; then
        resolve_drive_root
        update_shared_chats "$DRIVE_ROOT/claude-chats"
        if [ "$ANY_SHARED" -eq 0 ]; then echo "No shared chats yet: nothing to update."; fi
        copy_tool_to_drive "$DRIVE_ROOT/claude-chats"
        push_done
        return
    fi
    # Plain push: update every shared chat, then offer to share new ones.
    if [ -z "$PROJECT" ] && [ "$PICK_SET" -eq 0 ] && ! inside_project; then
        resolve_drive_root
        update_shared_chats "$DRIVE_ROOT/claude-chats"
        copy_tool_to_drive "$DRIVE_ROOT/claude-chats"
        echo
        if [ "$ANY_SHARED" -eq 1 ]; then
            local ans
            read -r -p "Share a new chat too? Type y, or press Enter to finish: " ans || ans=""
            case "$ans" in y|Y|yes|YES|Yes) ;; *) push_done; return ;; esac
        else
            echo "${C_CYAN}No shared chats yet. Pick a project to share chats from.${C_OFF}"
        fi
    fi
    do_push_project
}

do_push_project() {
    resolve_local_project
    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats"
    local drive_dir="$drive_chats/$LOCAL_LABEL"
    mkdir -p "$drive_dir" || die "Could not create $drive_dir"

    local n=0 f id p st title tag col i
    local -a ids states titles added updated
    local chats; chats=$(list_chats "$LOCAL_DIR")
    if [ -z "$chats" ]; then echo "No chats for $LOCAL_PATH on this computer."; return; fi

    echo
    echo "${C_CYAN}Chats for $LOCAL_PATH on this computer:${C_OFF}"
    for f in $chats; do
        n=$((n + 1)); id="${f%.jsonl}"; p="$LOCAL_DIR/$f"
        st=$(sync_state "$p" "$drive_dir/$f")
        title=$(chat_title "$p")
        case "$st" in
            missing) tag="";                                   col="" ;;
            same)    tag="[on Drive]";                         col="$C_DIM" ;;
            newer)   tag="[on Drive - will update]";           col="$C_GREEN" ;;
            older)   tag="[Drive copy is newer - pull first]"; col="$C_YELLOW" ;;
            diverged) tag="[continued on both computers]";      col="$C_YELLOW" ;;
        esac
        printf '%s  %2d) %s  %8s  %s  %s%s\n' "$col" "$n" "$(fmt_time "$(mtime "$p")")" \
            "$(fmt_size "$(fsize "$p")")" "$title" "$tag" "$C_OFF"
        ids[$n]="$id"; states[$n]="$st"; titles[$n]="$title"
    done

    # Chats already on Drive that you continued here: update them.
    i=1
    while [ "$i" -le "$n" ]; do
        if [ "${states[$i]}" = "newer" ]; then
            copy_chat "${ids[$i]}" "$LOCAL_DIR" "$drive_dir"
            updated[${#updated[@]}]="${titles[$i]}"
        fi
        i=$((i + 1))
    done
    i=1
    while [ "$i" -le "$n" ]; do
        if [ "${states[$i]}" = "diverged" ]; then
            send_diverged "${ids[$i]}" "$LOCAL_DIR" "$drive_dir" "${titles[$i]}"
            if [ -n "$SENT_BACKUP" ]; then updated[${#updated[@]}]="${titles[$i]}   (Drive's old copy saved in $SENT_BACKUP)"; fi
        fi
        i=$((i + 1))
    done

    echo
    if [ "$PICK_SET" -eq 0 ]; then
        read -r -p "Numbers of the chats to ADD to Drive (e.g. 1,3 or 2-4), or press Enter for none: " PICK || PICK=""
    fi
    if [ -n "$PICK" ] && [ "$PICK" != "none" ]; then
        parse_pick "$PICK" "$n"
        for i in $PICKED; do
            if [ "${states[$i]}" = "older" ]; then
                echo "${C_YELLOW}  Skipped $i) ${titles[$i]}: Drive has a newer copy. Run pull first.${C_OFF}"
            elif [ "${states[$i]}" = "missing" ]; then
                copy_chat "${ids[$i]}" "$LOCAL_DIR" "$drive_dir"
                added[${#added[@]}]="${titles[$i]}"
            fi
        done
    fi

    copy_tool_to_drive "$drive_chats"

    echo
    for i in "${added[@]}";   do echo "${C_GREEN}  Added:   $i${C_OFF}"; done
    for i in "${updated[@]}"; do echo "${C_GREEN}  Updated: $i${C_OFF}"; done
    if [ "${#added[@]}" -eq 0 ] && [ "${#updated[@]}" -eq 0 ]; then echo "  Nothing new to send."; fi
    echo
    echo "Drive folder: $drive_dir"
    push_done
}

find_local_chat() {  # "current", an id or its start -> sets FOUND_FILE (the chat file on this computer)
    local want="$1" dir ids n
    FOUND_FILE=""
    if [ "$want" = "current" ]; then
        if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then FOUND_FILE=$(local_chat_file "$CLAUDE_CODE_SESSION_ID"); fi
        if [ -n "$FOUND_FILE" ]; then return; fi
        # Not run by Claude Code: the newest chat of the project this runs in.
        dir=$(find_project_dir "$(encode "$(pwd -P)")")
        if [ -z "$dir" ]; then die "No Claude Code chats for $(pwd -P). Run this from the project folder, or give a chat id."; fi
        n=$(list_chats "$dir" | head -n 1)
        if [ -z "$n" ]; then die "No Claude Code chats for $(pwd -P)."; fi
        FOUND_FILE="$dir/$n"; return
    fi
    ids=$(ls -1 "$CLAUDE_PROJECTS"/*/"$want"*.jsonl 2>/dev/null | sed 's#.*/##' | sort -u)
    n=$(printf '%s' "$ids" | grep -c . || true)
    if [ "$n" -eq 0 ]; then die "No chat on this computer has an id starting with '$want'."; fi
    if [ "$n" -gt 1 ]; then die "'$want' is the start of $n chat ids. Give more of the id."; fi
    FOUND_FILE=$(local_chat_file "${ids%.jsonl}")
}

do_push_chat() {  # push one chat without any question: add it if Drive doesn't have it, update it if newer here
    local lf f id ld title drive_chats dd pd label what
    find_local_chat "$CHAT"
    lf="$FOUND_FILE"; f=$(basename "$lf"); id="${f%.jsonl}"; ld=$(dirname "$lf")
    title=$(chat_title "$lf")
    resolve_drive_root
    drive_chats="$DRIVE_ROOT/claude-chats"
    # Where on Drive: the project folder that already has it, else one named after its project.
    dd=""
    for pd in "$drive_chats"/*/; do
        if [ "$(basename "$pd")" = "_sync-tool" ]; then continue; fi
        if [ -f "$pd$f" ]; then dd="${pd%/}"; break; fi
    done
    if [ -z "$dd" ]; then
        project_path_for_dir "$ld"
        if [ -n "$PP_PATH" ]; then label=$(leaf "$PP_PATH"); else label=$(basename "$ld"); fi
        dd="$drive_chats/$label"
        mkdir -p "$dd" || die "Could not create $dd"
    fi
    what="$(basename "$dd")  $title"
    echo
    case "$(sync_state "$lf" "$dd/$f")" in
        missing) copy_chat "$id" "$ld" "$dd"; echo "${C_GREEN}  Added to Drive:  $what${C_OFF}" ;;
        newer)   copy_chat "$id" "$ld" "$dd"; echo "${C_GREEN}  Updated on Drive:  $what${C_OFF}" ;;
        same)    echo "  Already up to date on Drive:  $what" ;;
        older)   echo "${C_YELLOW}  Not sent: Drive has a newer copy of  $what  (continued on the other computer). Pull first.${C_OFF}" ;;
        diverged)
            send_diverged "$id" "$ld" "$dd" "$title"
            if [ -n "$SENT_BACKUP" ]; then echo "${C_GREEN}  Updated on Drive:  $what   (Drive's old copy saved in $SENT_BACKUP)${C_OFF}"; fi ;;
    esac
    copy_tool_to_drive "$drive_chats"
    push_done
}

# ---------- pull ----------

sync_project_from_drive() {  # drive project folder -> LOCAL_DIR; adds to PULL_GOT / PULL_NEWER, counts PULL_SAME
    local dd="$1" name f id st title what
    name=$(basename "$dd")
    for f in $(list_chats "$dd"); do
        id="${f%.jsonl}"
        st=$(sync_state "$dd/$f" "$LOCAL_DIR/$f")
        title=$(chat_title "$dd/$f")
        what=$(printf '%-16s %s' "$name" "$title")
        case "$st" in
            missing)  copy_chat "$id" "$dd" "$LOCAL_DIR"; PULL_GOT[${#PULL_GOT[@]}]="  New:      $what" ;;
            newer)    copy_chat "$id" "$dd" "$LOCAL_DIR"; PULL_GOT[${#PULL_GOT[@]}]="  Updated:  $what" ;;
            older)    PULL_NEWER[${#PULL_NEWER[@]}]="  Kept this computer's newer copy: $what (push it to update Drive)" ;;
            same)     PULL_SAME=$((PULL_SAME + 1)) ;;
            diverged) resolve_diverged "$id" "$dd" "$title" "$what" ;;
        esac
    done
}

write_pull_result() {
    local f
    echo
    for f in "${PULL_GOT[@]}";   do echo "${C_GREEN}$f${C_OFF}"; done
    for f in "${PULL_NEWER[@]}"; do echo "${C_YELLOW}$f${C_OFF}"; done
    if [ "${#PULL_GOT[@]}" -eq 0 ]; then echo "  Nothing new on Drive."; fi
    if [ "$PULL_SAME" -gt 0 ]; then echo "${C_DIM}  $PULL_SAME chat(s) already up to date.${C_OFF}"; fi
}

load_local_projects() {  # LP_DIRS / LP_PATHS: every project on this computer and the path it belongs to
    local name d
    LP_DIRS=(); LP_PATHS=(); LP_N=0
    for name in $(ls -1 "$CLAUDE_PROJECTS" 2>/dev/null); do
        d="$CLAUDE_PROJECTS/$name"
        if [ ! -d "$d" ]; then continue; fi
        project_path_for_dir "$d"
        LP_DIRS[$LP_N]="$d"; LP_PATHS[$LP_N]="$PP_PATH"; LP_N=$((LP_N + 1))
    done
}

find_local_for_drive_project() {  # sets LOCAL_DIR / LOCAL_PATH / LOCAL_LABEL; fails if the project is new here
    local dp="$1" name f lf i hits=0 hit=-1 cwd
    name=$(basename "$dp")
    # 1. One of its chats is already here: use that folder.
    for f in $(list_chats "$dp"); do
        lf=$(local_chat_file "${f%.jsonl}")
        if [ -n "$lf" ]; then
            LOCAL_DIR=$(dirname "$lf"); LOCAL_LABEL="$name"; LOCAL_PATH="$LOCAL_DIR"
            i=0; while [ "$i" -lt "$LP_N" ]; do
                if [ "${LP_DIRS[$i]}" = "$LOCAL_DIR" ] && [ -n "${LP_PATHS[$i]}" ]; then LOCAL_PATH="${LP_PATHS[$i]}"; fi
                i=$((i + 1))
            done
            return 0
        fi
    done
    # 2. Exactly one project here has the same folder name.
    i=0; while [ "$i" -lt "$LP_N" ]; do
        if [ -n "${LP_PATHS[$i]}" ] && [ "$(lower "$(leaf "${LP_PATHS[$i]}")")" = "$(lower "$name")" ]; then
            hits=$((hits + 1)); hit=$i
        fi
        i=$((i + 1))
    done
    if [ "$hits" -eq 1 ]; then LOCAL_DIR="${LP_DIRS[$hit]}"; LOCAL_PATH="${LP_PATHS[$hit]}"; LOCAL_LABEL="$name"; return 0; fi
    # 3. The folder it came from on the other computer exists here too.
    cwd=$(chat_cwd "$dp/$(list_chats "$dp" | head -n 1)")
    case "$cwd" in /*) if [ -d "$cwd" ]; then set_local_project "$cwd"; LOCAL_LABEL="$name"; return 0; fi ;; esac
    return 1
}

do_pull() {
    # With a project (given, or run from inside one): that project only. Otherwise: everything on Drive.
    if [ -n "$PROJECT" ] || inside_project; then do_pull_project; return; fi

    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats" dp name n from ans found=0 not_now=""
    PULL_GOT=(); PULL_NEWER=(); PULL_SAME=0
    load_local_projects
    for dp in "$drive_chats"/*/; do
        dp="${dp%/}"; name=$(basename "$dp")
        if [ "$name" = "_sync-tool" ] || [ ! -d "$dp" ]; then continue; fi
        n=$(list_chats "$dp" | wc -l | tr -d ' ')
        if [ "$n" -eq 0 ]; then continue; fi
        found=1
        if ! find_local_for_drive_project "$dp"; then
            if [ -f "$SKIP_FILE" ] && grep -qxF "$name" "$SKIP_FILE"; then continue; fi
            from=$(chat_cwd "$dp/$(list_chats "$dp" | head -n 1)")
            echo
            echo "${C_CYAN}New on Drive: $name  ($n chat(s), from $from on the other computer)${C_OFF}"
            read -r -p "  Folder for it on this computer (Enter = not now, n = never ask again): " ans || ans=""
            ans="${ans%\"}"; ans="${ans#\"}"
            case "$ans" in
                "") not_now="$not_now${not_now:+, }$name"; continue ;;
                n|N|no|never)
                    mkdir -p "$CLAUDE_HOME" && echo "$name" >> "$SKIP_FILE"
                    echo "${C_DIM}  OK, won't ask about $name again. (To undo, delete $SKIP_FILE)${C_OFF}"
                    continue ;;
            esac
            mkdir -p "$(abs_path "$ans")" || die "Could not create $ans"   # so VS Code can open it
            set_local_project "$ans"; LOCAL_LABEL="$name"
        fi
        sync_project_from_drive "$dp"
    done
    if [ "$found" -eq 0 ]; then die "No chats on Drive yet ($drive_chats). Push from the other computer first."; fi

    write_pull_result
    if [ -n "$not_now" ]; then echo "${C_DIM}  Not pulled this time: $not_now${C_OFF}"; fi
    if [ "${#PULL_GOT[@]}" -gt 0 ]; then
        echo
        echo "Run 'claude --resume' in the project folder, or reload VS Code, to see them."
    fi
}

do_pull_project() {
    resolve_local_project
    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats"
    local drive_dir="$drive_chats/$LOCAL_LABEL"

    if [ ! -d "$drive_dir" ]; then
        local k=0 name ans
        local -a choices
        for name in $(ls -1 "$drive_chats" 2>/dev/null); do
            if [ "$name" = "_sync-tool" ] || [ ! -d "$drive_chats/$name" ]; then continue; fi
            k=$((k + 1)); choices[$k]="$name"
        done
        if [ "$k" -eq 0 ]; then die "No chats on Drive yet ($drive_chats). Push from the other computer first."; fi
        echo
        echo "${C_CYAN}No Drive chats named '$LOCAL_LABEL'. Which Drive project should go into $LOCAL_PATH?${C_OFF}"
        local j=1
        while [ "$j" -le "$k" ]; do printf '  %2d) %s\n' "$j" "${choices[$j]}"; j=$((j + 1)); done
        read -r -p "Number: " ans || die "No answer."
        case "$ans" in ''|*[!0-9]*) die "No project number '$ans'." ;; esac
        if [ "$ans" -lt 1 ] || [ "$ans" -gt "$k" ]; then die "No project number $ans."; fi
        drive_dir="$drive_chats/${choices[$ans]}"
    fi

    PULL_GOT=(); PULL_NEWER=(); PULL_SAME=0
    sync_project_from_drive "$drive_dir"
    write_pull_result
    echo
    echo "Chats are in: $LOCAL_DIR"
    if [ "${#PULL_GOT[@]}" -gt 0 ]; then
        echo "Run 'claude --resume' in the project folder, or reload VS Code, to see them."
    fi
}

resolve_diverged() {  # id, drive folder, title, line: the chat was continued on both computers
    local id="$1" dd="$2" title="$3" what="$4" df lf mins ans
    df="$dd/$id.jsonl"; lf="$LOCAL_DIR/$id.jsonl"
    echo
    echo "${C_YELLOW}'$title' ($(basename "$dd")) was continued on both computers. Only one copy can be kept:${C_OFF}"
    printf '    Drive:          %8s, last changed %s\n' "$(fmt_size "$(fsize "$df")")" "$(fmt_time "$(mtime "$df")")"
    printf '    This computer:  %8s, last changed %s\n' "$(fmt_size "$(fsize "$lf")")" "$(fmt_time "$(mtime "$lf")")"
    mins=$(( ($(date +%s) - $(mtime "$lf")) / 60 ))
    if [ "$mins" -lt 10 ]; then
        echo "${C_YELLOW}    This chat changed $mins min ago here: if it is open in Claude Code, close it first,${C_OFF}"
        echo "${C_YELLOW}    or it keeps writing to the old copy.${C_OFF}"
    fi
    if [ "$USE_DRIVE" -eq 1 ]; then ans=y
    else read -r -p "  Replace this computer's copy with the Drive copy? Yours is backed up first. (y/N) " ans || ans=""; fi
    case "$ans" in
        y|Y|yes|YES|Yes)
            save_chat_backup "$id" "$LOCAL_DIR" "$LOCAL_LABEL"
            copy_chat "$id" "$dd" "$LOCAL_DIR"
            PULL_GOT[${#PULL_GOT[@]}]="  Replaced: $what (this computer's copy saved in $BACKUP_DIR)" ;;
        *)
            PULL_NEWER[${#PULL_NEWER[@]}]="  Kept this computer's copy: $what (continued on both computers; push to send it to Drive instead)" ;;
    esac
}

# ---------- status ----------

status_row() {  # state, file, project heading: prints one chat line and counts it
    local st="$1" file="$2" sym col word t id tag
    case "$st" in
        same)       sym="●"; col="$C_GREEN";  word="up to date";                  ST_SAME=$((ST_SAME + 1)) ;;
        newer)      sym="▲"; col="$C_CYAN";   word="newer here: push";            ST_NEWER=$((ST_NEWER + 1)) ;;
        older)      sym="▼"; col="$C_YELLOW"; word="newer on Drive: pull";        ST_OLDER=$((ST_OLDER + 1)) ;;
        diverged)   sym="×"; col="$C_RED";    word="continued on both computers"; ST_BOTH=$((ST_BOTH + 1)) ;;
        drive-only) sym="○"; col="$C_DIM";    word="only on Drive";               ST_DRIVE=$((ST_DRIVE + 1)) ;;
        *)          sym="+"; col="";          word="not shared yet";              ST_NEW=$((ST_NEW + 1)) ;;
    esac
    t=$(chat_title "$file" | awk '{ if (length($0) > 44) print substr($0, 1, 42) ".."; else print }')
    id=$(basename "$file" .jsonl); tag="${id:0:8}"
    if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ "$id" = "$CLAUDE_CODE_SESSION_ID" ]; then tag="$tag  < this chat"; fi
    printf '    %s%s%s  %-44s %8s  %s  %s%-27s%s %s%s%s\n' "$col" "$sym" "$C_OFF" "$t" "$(fmt_size "$(fsize "$file")")" \
        "$(fmt_time "$(mtime "$file")")" "$col" "$word" "$C_OFF" "$C_DIM" "$tag" "$C_OFF"
}

do_status() {  # every shared chat and how it compares with this computer, plus this project's chats not shared yet
    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats" pd df id lf project here_dir="" here_label="" f any=0 line
    ST_SAME=0; ST_NEWER=0; ST_OLDER=0; ST_BOTH=0; ST_DRIVE=0; ST_NEW=0
    echo
    echo "  ${C_CYAN}claude-chat-sync${C_OFF}   ${C_DIM}status at $(date '+%d %b %H:%M')   Drive: $drive_chats${C_OFF}"
    for pd in "$drive_chats"/*/; do
        project=$(basename "$pd")
        if [ "$project" = "_sync-tool" ] || [ ! -d "$pd" ]; then continue; fi
        if [ -z "$(list_chats "$pd")" ]; then continue; fi
        echo; echo "  ${C_BOLD}$project${C_OFF}"
        for df in $(list_chats "$pd"); do
            any=1; id="${df%.jsonl}"
            lf=$(local_chat_file "$id")
            if [ -n "$lf" ]; then status_row "$(sync_state "$lf" "$pd$df")" "$lf"
            else status_row drive-only "$pd$df"; fi
        done
    done
    # This project's chats that aren't on Drive yet (when run from a project folder, or with --project).
    if [ -n "$PROJECT" ]; then set_local_project "$PROJECT"; here_dir="$LOCAL_DIR"; here_label="$LOCAL_LABEL"
    elif inside_project; then set_local_project "$(pwd -P)"; here_dir="$LOCAL_DIR"; here_label="$LOCAL_LABEL"; fi
    if [ -n "$here_dir" ]; then
        line=0
        for f in $(list_chats "$here_dir"); do
            if ls "$drive_chats"/*/"$f" >/dev/null 2>&1; then continue; fi
            if [ "$line" -eq 0 ]; then echo; echo "  ${C_BOLD}$here_label (not shared)${C_OFF}"; line=1; fi
            any=1; status_row not-shared "$here_dir/$f"
        done
    fi
    if [ "$any" -eq 0 ]; then echo; echo "  No shared chats yet. Push some first."; return; fi
    echo
    line="  "
    if [ "$ST_SAME"  -gt 0 ]; then line="$line${C_GREEN}● $ST_SAME up to date${C_OFF}    "; fi
    if [ "$ST_NEWER" -gt 0 ]; then line="$line${C_CYAN}▲ $ST_NEWER newer here: push${C_OFF}    "; fi
    if [ "$ST_OLDER" -gt 0 ]; then line="$line${C_YELLOW}▼ $ST_OLDER newer on Drive: pull${C_OFF}    "; fi
    if [ "$ST_BOTH"  -gt 0 ]; then line="$line${C_RED}× $ST_BOTH continued on both computers${C_OFF}    "; fi
    if [ "$ST_DRIVE" -gt 0 ]; then line="$line${C_DIM}○ $ST_DRIVE only on Drive${C_OFF}    "; fi
    if [ "$ST_NEW"   -gt 0 ]; then line="$line+ $ST_NEW not shared yet    "; fi
    printf '%s\n' "$line"
}

# ---------- main ----------

USE_DRIVE=0
while [ $# -gt 0 ]; do
    case "$1" in
        push|pull|status) ACTION="$1" ;;
        --project|-p) PROJECT="$2"; shift ;;
        --drive|-d)   DRIVE_ROOT="$2"; shift ;;
        --pick)       PICK="$2"; PICK_SET=1; shift ;;
        --use-drive)  USE_DRIVE=1 ;;
        --chat)       CHAT="$2"; shift ;;
        --all)        ALL=1 ;;
        --use-laptop) USE_LAPTOP=1 ;;
        -h|--help)    usage; exit 0 ;;
        *)            usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done
if [ -n "$CHAT" ] || [ "$ALL" -eq 1 ]; then NO_QUESTIONS=1; fi   # for scripts and Claude Code: never wait for an answer

if [ -z "$ACTION" ]; then
    read -r -p "Type push (send chats to Drive) or pull (get chats from Drive): " ACTION || die "No answer."
fi
case "$ACTION" in
    push)   do_push ;;
    pull)   do_pull ;;
    status) do_status ;;
    *)      die "Unknown action '$ACTION'. Use push, pull or status." ;;
esac
