#!/usr/bin/env bash
# claude-chat-sync: move Claude Code chats between computers through Google Drive (or any synced folder).
# https://github.com/basem-yasser/claude-chat-sync  (MIT licence; unofficial, not made by Anthropic)
#
#   push : pick chats on this computer and copy them to the synced folder.
#          Chats already there are updated automatically if you continued them here.
#   pull : copy the chats from the synced folder onto this computer (new ones, and newer copies).
#   status : show every shared chat and whether it is up to date. Changes nothing.
#   auto   : turn automatic sync on or off: Claude Code sends each shared chat to Drive after every reply.
#   delete : pick chats to delete from Drive, this computer or both, biggest first.
#
# Layout:  <Drive>/claude-chats/<project folder name>/<chat id>.jsonl   (same as the Windows version,
#          so chats can move between Windows, Linux and macOS)
#
# Usage:   bash claude-chats-sync.sh push|pull|status [--project DIR] [--drive DIR] [--pick "1,3"] [--use-drive]
#          bash claude-chats-sync.sh push --chat current|ID     (one chat, no questions)
#          bash claude-chats-sync.sh push --all                 (every shared chat, no questions)
#          bash claude-chats-sync.sh auto on|off|status
#          bash claude-chats-sync.sh delete [--chat ID --from drive|here|both [--yes]]
#
# Needs only bash 3.2+ and standard tools (sed, grep, awk, stat, date, cp): Linux, macOS, Git Bash.

CLAUDE_HOME="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_PROJECTS="$CLAUDE_HOME/projects"
CONFIG_FILE="$CLAUDE_HOME/chat-sync-drive.txt"
SKIP_FILE="$CLAUDE_HOME/chat-sync-skip.txt"   # Drive projects pull should never ask about
DELETED_FILE="$CLAUDE_HOME/chat-sync-deleted.txt"   # chats deleted from this computer but kept on Drive: pull leaves them there
AUTO_DIR="$CLAUDE_HOME/skills/chat-sync-auto"   # automatic sync: the plugin, with its own copy of this tool
AUTO_STATE="$CLAUDE_HOME/chat-sync-auto"        # automatic sync: its log, and what it remembers about each chat
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
TOOL_VERSION="1.9"   # the release. Raise it with every change, here and in the .ps1: push won't put an older tool over a newer one

ACTION=""; PROJECT=""; DRIVE_ROOT=""; PICK=""; PICK_SET=0; CHAT=""; ALL=0; USE_LAPTOP=0; NO_QUESTIONS=0; MODE=""; FROM=""; YES=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
    C_DIM=$'\033[90m'; C_BOLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_DIM=""; C_BOLD=""; C_OFF=""
fi

# ---------- helpers ----------

usage() {
    cat <<'EOF'
Usage: bash claude-chats-sync.sh push|pull|status|auto|delete [options]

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
  auto on|off        Automatic sync: Claude Code sends each shared chat to Drive after every
                     reply. "auto status" shows what it did last.
  delete             Pick chats to delete from Drive, this computer or both, biggest first.
                     Without questions: --chat ID --from drive|here|both --yes
                     (chats whose messages would be lost are not deleted then).
EOF
}

die() {
    if [ "$ACTION" = "hook" ]; then auto_log "Problem: $*"; exit 0; fi   # automatic sync never gets in the way of the chat
    printf '%sError: %s%s\n' "$C_YELLOW" "$*" "$C_OFF" >&2; exit 1
}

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

find_drive_root() {  # sets DRIVE_ROOT: given, remembered, or one of the usual places. Fails if none of those is there. Never asks
    local c saved
    if [ -n "$DRIVE_ROOT" ]; then DRIVE_ROOT=$(abs_path "$DRIVE_ROOT"); [ -d "$DRIVE_ROOT" ]; return; fi
    DRIVE_FOUND=saved
    if [ -f "$CONFIG_FILE" ]; then
        saved=$(head -n 1 "$CONFIG_FILE" | tr -d '\r')
        if [ -n "$saved" ] && [ -d "$saved" ]; then DRIVE_ROOT="$saved"; return 0; fi
    fi
    DRIVE_FOUND=new
    for c in "$HOME"/Library/CloudStorage/GoogleDrive-*/"My Drive" \
             "/Volumes/GoogleDrive/My Drive" \
             "$HOME/Google Drive/My Drive" "$HOME/Google Drive" "$HOME/GoogleDrive" \
             "$HOME/gdrive" "$HOME/google-drive" \
             "$HOME"/Insync/*/"My Drive" "$HOME"/Insync/*/"Google Drive"; do
        if [ -d "$c" ]; then DRIVE_ROOT="$c"; return 0; fi
    done
    return 1
}

resolve_drive_root() {  # the same, but asks when it isn't found, and remembers the answer
    if [ -n "$DRIVE_ROOT" ]; then find_drive_root || die "Folder not found: $DRIVE_ROOT"; return; fi
    if find_drive_root && [ "$DRIVE_FOUND" = "saved" ]; then return; fi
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

last_message_time() {  # when the last message in a chat was sent (epoch), or nothing if that can't be read
    # The file's own time doesn't tell: just opening a chat in Claude Code changes it. Nor do the lines Claude Code
    # adds by itself when it reopens an interrupted chat (isMeta, <synthetic>).
    local size count line t
    size=$(fsize "$1")
    for count in 262144 4194304 67108864; do   # from the end of the file; further back only when needed
        line=$(tail -c "$count" "$1" | grep -aE '"type":"(user|assistant)"' | grep -avE '"isMeta":true|"model":"<synthetic>"' \
            | grep -aE '"timestamp":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z"' | tail -n 1)
        if [ -n "$line" ]; then
            t=$(printf '%s\n' "$line" | grep -aoE '"timestamp":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z"' | cut -c 14-32)
            # What a tool was given comes before the message's own time, and what it returned comes after.
            case "$line" in
                *'"type":"assistant"'*) t=$(printf '%s\n' "$t" | tail -n 1) ;;
                *)                      t=$(printf '%s\n' "$t" | head -n 1) ;;
            esac
            date -u -d "${t}Z" '+%s' 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%S' "$t" '+%s' 2>/dev/null   # GNU, then BSD/macOS
            return
        fi
        if [ "$count" -ge "$size" ]; then return; fi
    done
}

chat_time() {  # for lists: when the last message was sent, or the file's own time if that can't be read (epoch)
    local t; t=$(last_message_time "$1")
    if [ -n "$t" ]; then printf '%s' "$t"; else mtime "$1"; fi
}

fmt_last_message() {
    local t; t=$(last_message_time "$1")
    if [ -n "$t" ]; then printf 'last message %s' "$(fmt_time "$t")"
    else printf 'last changed %s' "$(fmt_time "$(mtime "$1")")"; fi
}

# What Claude Code writes in a chat for itself. Any other kind of line counts as part of the conversation.
OWN_LINES='"type":"(session-owner|api-request|api-request-route|api-request-shape|api-request-blob|call-started|tools-used|derived-from|data-flow-records|atis-latch|cost-state|last-prompt|ai-title|custom-title|agent-name|mode|permission-mode|queue-operation|attachment|system|file-history-snapshot|file-history-delta|frame-link|pr-link|bridge-session|artifact-comment-monitor|artifact-autoreact-ledger)"'

has_messages() {  # file, line: whether the chat has part of the conversation from that line on
    tail -n "+$2" "$1" | LC_ALL=C awk -v own="$OWN_LINES" '
        /"type":"(user|assistant)"/ { if ($0 !~ /"isMeta":true|"model":"<synthetic>"/) { found = 1; exit } next }
        $0 ~ own { next }
        /[^ \t\r]/ { found = 1; exit }
        END { exit !found }'
}

compare_chat() {  # sets CC_STATE, CC_STARTS (1 = $2 is exactly the start of $1) and CC_SIZE (of $2)
    # Compares what is inside the two copies, not file times (an open chat keeps getting a new time).
    # A chat file only grows, so the copy with more conversation after the part they share is ahead.
    #   missing  = not at destination        same  = the same conversation
    #   newer    = $1 is ahead               older = $2 is ahead
    #   diverged = continued on both computers since they last matched
    # Claude Code also adds lines of its own, like costs, just by opening or closing a chat: those alone don't count.
    local a b line more_a=0 more_b=0
    CC_STATE=missing; CC_STARTS=0
    if [ ! -f "$2" ]; then return; fi
    a=$(fsize "$1"); b=$(fsize "$2"); CC_SIZE="$b"
    line=$(LC_ALL=C cmp "$1" "$2" 2>/dev/null)   # "... differ: byte 123, line 4", or nothing when one is the start of the other
    if [ $? -gt 1 ]; then die "Could not read $1 or $2"; fi   # not the same as no difference: never go on with a guess
    if [ -n "$line" ]; then
        line="${line##* }"
        if has_messages "$1" "$line"; then more_a=1; fi
        if has_messages "$2" "$line"; then more_b=1; fi
    elif [ "$a" -eq "$b" ]; then CC_STATE=same; CC_STARTS=1; return
    elif [ "$a" -gt "$b" ]; then
        CC_STARTS=1
        if has_messages "$1" $(($(wc -l < "$2") + 1)); then more_a=1; fi
    else
        if has_messages "$2" $(($(wc -l < "$1") + 1)); then more_b=1; fi
    fi
    case "$more_a$more_b" in
        11) CC_STATE=diverged ;;
        10) CC_STATE=newer ;;
        01) CC_STATE=older ;;
        *)  if [ "$(chat_title "$1")" = "$(chat_title "$2")" ]; then CC_STATE=same
            elif [ "$a" -ge "$b" ]; then CC_STATE=newer; else CC_STATE=older; fi ;;   # only the chat's name changed
    esac
}

sync_state() { compare_chat "$1" "$2"; echo "$CC_STATE"; }   # use as: x=$(sync_state a b) || exit 1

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

local_chat_file() {  # a chat's file on this computer, in any project. If it is in two places: the copy with the
    # newest message (not the newest file: just opening a chat changes that), then the longer one.
    local f t s best="" best_t=0 best_s=0
    set -- "$CLAUDE_PROJECTS"/*/"$1.jsonl"
    if [ $# -eq 1 ]; then if [ -f "$1" ]; then printf '%s' "$1"; fi; return; fi
    for f in "$@"; do
        t=$(chat_time "$f"); s=$(fsize "$f")
        if [ "$t" -gt "$best_t" ] || { [ "$t" -eq "$best_t" ] && [ "$s" -gt "$best_s" ]; }; then best="$f"; best_t=$t; best_s=$s; fi
    done
    printf '%s' "$best"
}

send_diverged() {  # id, local folder, drive folder, title: the chat was continued on both computers
    # Offers to replace Drive's copy with this computer's. Sets SENT_BACKUP to where Drive's copy
    # was saved, or to "" when the answer is no.
    local id="$1" ld="$2" dd="$3" title="$4" name ans
    name=$(basename "$dd")
    SENT_BACKUP=""
    echo
    echo "${C_YELLOW}'$title' ($name) was continued on both computers. Only one copy can be kept:${C_OFF}"
    printf '    Drive:          %8s, %s\n' "$(fmt_size "$(fsize "$dd/$id.jsonl")")" "$(fmt_last_message "$dd/$id.jsonl")"
    printf '    This computer:  %8s, %s\n' "$(fmt_size "$(fsize "$ld/$id.jsonl")")" "$(fmt_last_message "$ld/$id.jsonl")"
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
            st=$(sync_state "$lf" "$pd$df") || exit 1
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

tool_version() {  # the version of the tool in a folder (the higher of its two scripts); 0.0 if none, or from before v1.7
    local f
    {
        echo 0.0
        for f in "$1/claude-chats-sync.ps1" "$1/claude-chats-sync.sh"; do
            if [ -f "$f" ]; then head -n 100 "$f" | sed -nE "s/^(\\\$ToolVersion|TOOL_VERSION) *= *['\"]([0-9]+(\.[0-9]+)+)['\"].*/\2/p"; fi
        done
    } | highest_version
}

highest_version() { sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1; }

copy_tool_to_drive() {  # keep a copy of this tool on Drive so the other computer can run it from there
    local tool_dir="$1/_sync-tool" f drive_root on_drive
    # Not needed when it already runs from inside the Drive (e.g. My Drive/claude-chat-sync).
    drive_root=$(abs_path "$(dirname "$1")")
    case "$(lower "$SCRIPT_DIR/")" in "$(lower "${drive_root%/}/")"*) return ;; esac
    on_drive=$(tool_version "$tool_dir")
    if [ "$on_drive" != "$TOOL_VERSION" ] && [ "$(printf '%s\n' "$on_drive" "$TOOL_VERSION" | highest_version)" = "$on_drive" ]; then
        echo
        echo "${C_YELLOW}This tool is out of date: it is version $TOOL_VERSION, and Drive has $on_drive. Drive's copy was not replaced.${C_OFF}"
        echo "${C_YELLOW}To update, copy everything in $tool_dir into $SCRIPT_DIR${C_OFF}"
        return
    fi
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

    local n=0 f id p st title tag col i time
    local -a ids states titles added updated
    local chats   # time:file, newest message first
    chats=$(for f in $(list_chats "$LOCAL_DIR"); do printf '%s:%s\n' "$(chat_time "$LOCAL_DIR/$f")" "$f"; done | sort -rn)
    if [ -z "$chats" ]; then echo "No chats for $LOCAL_PATH on this computer."; return; fi

    echo
    echo "${C_CYAN}Chats for $LOCAL_PATH on this computer:${C_OFF}"
    for f in $chats; do
        time="${f%%:*}"; f="${f#*:}"
        n=$((n + 1)); id="${f%.jsonl}"; p="$LOCAL_DIR/$f"
        st=$(sync_state "$p" "$drive_dir/$f") || exit 1
        title=$(chat_title "$p")
        case "$st" in
            missing) tag="";                                   col="" ;;
            same)    tag="[on Drive]";                         col="$C_DIM" ;;
            newer)   tag="[on Drive - will update]";           col="$C_GREEN" ;;
            older)   tag="[Drive copy is newer - pull first]"; col="$C_YELLOW" ;;
            diverged) tag="[continued on both computers]";      col="$C_YELLOW" ;;
        esac
        printf '%s  %2d) %s  %8s  %s  %s%s\n' "$col" "$n" "$(fmt_time "$time")" \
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
    local lf f id ld title drive_chats dd pd label what st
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
    st=$(sync_state "$lf" "$dd/$f") || exit 1
    case "$st" in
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
        st=$(sync_state "$dd/$f" "$LOCAL_DIR/$f") || exit 1
        title=$(chat_title "$dd/$f")
        what=$(printf '%-16s %s' "$name" "$title")
        case "$st" in
            missing)
                if deleted_here "$id"; then PULL_LEFT="$PULL_LEFT${PULL_LEFT:+, }$title"
                else copy_chat "$id" "$dd" "$LOCAL_DIR"; PULL_GOT[${#PULL_GOT[@]}]="  New:      $what"; fi ;;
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
    if [ -n "$PULL_LEFT" ]; then echo "${C_DIM}  Left on Drive, because you deleted them from this computer: $PULL_LEFT. (To pull one again, remove its id from $DELETED_FILE)${C_OFF}"; fi
}

load_local_projects() {  # drive chats folder -> every project on this computer: LP_DIRS, LP_PATHS (the path it belongs to),
    # LP_FOREIGN (1 = that path is another computer's), LP_NAMES and LP_LOW_DIRS (path and folder names, lower case)
    local name d in_drive=" "
    for d in "$1"/*/; do in_drive="$in_drive$(lower "$(encode "$(abs_path "$d")")") "; done
    LP_DIRS=(); LP_PATHS=(); LP_FOREIGN=(); LP_NAMES=(); LP_LOW_DIRS=(); LP_N=0
    for name in $(ls -1 "$CLAUDE_PROJECTS" 2>/dev/null); do
        d="$CLAUDE_PROJECTS/$name"
        if [ ! -d "$d" ]; then continue; fi
        # Not the chats made by opening Claude Code inside the Drive chat folder itself: that is no place to pull to.
        LP_LOW_DIRS[$LP_N]=$(lower "$name")
        case "$in_drive" in *" ${LP_LOW_DIRS[$LP_N]} "*) continue ;; esac
        project_path_for_dir "$d"
        LP_DIRS[$LP_N]="$d"; LP_PATHS[$LP_N]="$PP_PATH"; LP_NAMES[$LP_N]=$(lower "$(leaf "$PP_PATH")")
        LP_FOREIGN[$LP_N]="$PP_FOREIGN"; if [ -z "$PP_PATH" ]; then LP_FOREIGN[$LP_N]=1; fi
        LP_N=$((LP_N + 1))
    done
}

drive_project_origin() {  # the folder a Drive project has on the other computer: a chat's path that ends in the
    # project's name, else the first chat's (a chat can be stored under a project it didn't start in).
    # Not a chat started inside the Drive chat folder itself: that is no place to pull to.
    local name f c first=""
    name=$(lower "$(basename "$1")")
    for f in $(list_chats "$1"); do
        c=$(chat_cwd "$1/$f")
        if [ -z "$c" ] || printf '%s' "$c" | grep -qE '[\\/]claude-chats[\\/][^\\/]+[\\/]?$'; then continue; fi
        if [ "$(lower "$(leaf "$c")")" = "$name" ]; then printf '%s' "$c"; return; fi
        if [ -z "$first" ]; then first="$c"; fi
    done
    printf '%s' "$first"
}

find_local_for_drive_project() {  # sets LOCAL_DIR / LOCAL_PATH / LOCAL_LABEL; fails if the project is new here
    # A chat can be stored under two Drive projects, so one that is already here doesn't settle it alone:
    # count the chats each folder here has, and how many of those are in no other Drive project.
    local dp="$1" name low_name name_end f pd i total=0 shared named from
    local names=0 a_named=-1 best_named=-1 best_named_n=0 named_own=-1 named_own_n=0 best_own=-1 best_own_n=0 has_all=-1
    local -a here own
    name=$(basename "$dp"); low_name=$(lower "$name"); name_end="-$(lower "$(encode "$name")")"
    for f in $(list_chats "$dp"); do
        total=$((total + 1)); shared=0
        for pd in "${dp%/*}"/*/; do
            if [ "${pd%/}" != "$dp" ] && [ -f "$pd$f" ]; then shared=1; fi
        done
        i=0; while [ "$i" -lt "$LP_N" ]; do
            if [ -f "${LP_DIRS[$i]}/$f" ]; then
                here[$i]=$((${here[$i]:-0} + 1))
                if [ "$shared" -eq 0 ]; then own[$i]=$((${own[$i]:-0} + 1)); fi
            fi
            i=$((i + 1))
        done
    done
    i=0; while [ "$i" -lt "$LP_N" ]; do
        named=0
        if [ "${LP_NAMES[$i]}" = "$low_name" ]; then named=1; fi
        # With only chats from another computer, the path is that computer's: the folder here must have the name too.
        if [ "${LP_FOREIGN[$i]}" -eq 1 ]; then
            case "${LP_LOW_DIRS[$i]}" in *"$name_end") ;; *) named=0 ;; esac
        fi
        if [ "$named" -eq 1 ]; then
            names=$((names + 1)); a_named=$i
            if [ "${own[$i]:-0}" -gt "$named_own_n" ]; then named_own=$i; named_own_n=${own[$i]}; fi
            if [ "${here[$i]:-0}" -gt "$best_named_n" ]; then best_named=$i; best_named_n=${here[$i]}; fi
        fi
        if [ "${own[$i]:-0}" -gt "$best_own_n" ]; then best_own=$i; best_own_n=${own[$i]}; fi
        if [ "$has_all" -lt 0 ] && [ "${here[$i]:-0}" -eq "$total" ]; then has_all=$i; fi
        i=$((i + 1))
    done
    # 1. The folder with most of the chats that are only in this Drive project; one with the project's name comes first.
    i=$named_own
    if [ "$i" -lt 0 ]; then i=$best_own; fi
    # 2. The folder with the project's name that has most of its other chats.
    if [ "$i" -lt 0 ]; then i=$best_named; fi
    # 3. Exactly one project here has the same name.
    if [ "$i" -lt 0 ] && [ "$names" -eq 1 ]; then i=$a_named; fi
    if [ "$i" -lt 0 ]; then
        # 4. The folder it came from on the other computer exists here too.
        from=$(drive_project_origin "$dp")
        case "$from" in /*)
            if [ "$(lower "$(leaf "$from")")" = "$low_name" ] && [ -d "$from" ]; then set_local_project "$from"; LOCAL_LABEL="$name"; return 0; fi ;;
        esac
        # 5. One folder already has every chat: nothing new to place, so no need to ask.
        i=$has_all
    fi
    if [ "$i" -lt 0 ]; then return 1; fi
    LOCAL_DIR="${LP_DIRS[$i]}"; LOCAL_PATH="${LP_PATHS[$i]:-$LOCAL_DIR}"; LOCAL_LABEL="$name"
}

list_new_chats() {  # drive project folder: with the question where it goes, which chats it has, newest message first
    local f i time note lines="" n=0
    for f in $(list_chats "$1"); do
        note=""; i=0; n=$((n + 1))
        while [ "$i" -lt "$LP_N" ]; do
            if [ -f "${LP_DIRS[$i]}/$f" ]; then note="   (already on this computer)"; break; fi
            i=$((i + 1))
        done
        if [ -z "$note" ] && deleted_here "${f%.jsonl}"; then note="   (you deleted it from this computer)"; fi
        time=$(chat_time "$1/$f")
        lines="$lines$time:$(printf '    %s  %8s  %s%s%s%s' "$(fmt_time "$time")" "$(fmt_size "$(fsize "$1/$f")")" "$(chat_title "$1/$f")" "$C_DIM" "$note" "$C_OFF")"$'\n'
    done
    printf '%s' "$lines" | LC_ALL=C sort -t: -k1,1rn | head -n 15 | LC_ALL=C cut -d: -f2-
    if [ "$n" -gt 15 ]; then echo "${C_DIM}    ... and $((n - 15)) older${C_OFF}"; fi
}

do_pull() {
    # With a project (given, or run from inside one): that project only. Otherwise: everything on Drive.
    if [ -n "$PROJECT" ] || inside_project; then do_pull_project; return; fi

    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats" dp name n from ans found=0 not_now=""
    PULL_GOT=(); PULL_NEWER=(); PULL_SAME=0; PULL_LEFT=""
    load_local_projects "$drive_chats"
    for dp in "$drive_chats"/*/; do
        dp="${dp%/}"; name=$(basename "$dp")
        if [ "$name" = "_sync-tool" ] || [ ! -d "$dp" ]; then continue; fi
        n=$(list_chats "$dp" | wc -l | tr -d ' ')
        if [ "$n" -eq 0 ]; then continue; fi
        found=1
        if ! find_local_for_drive_project "$dp"; then
            if [ -f "$SKIP_FILE" ] && grep -qxF "$name" "$SKIP_FILE"; then continue; fi
            from=$(drive_project_origin "$dp")
            echo
            echo "${C_CYAN}New on Drive: $name  ($n chat(s), from $from on the other computer)${C_OFF}"
            list_new_chats "$dp"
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

    PULL_GOT=(); PULL_NEWER=(); PULL_SAME=0; PULL_LEFT=""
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
    printf '    Drive:          %8s, %s\n' "$(fmt_size "$(fsize "$df")")" "$(fmt_last_message "$df")"
    printf '    This computer:  %8s, %s\n' "$(fmt_size "$(fsize "$lf")")" "$(fmt_last_message "$lf")"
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

status_row() {  # state, file: counts one chat and adds its line to ST_LINES, after the time of its last message
    local st="$1" file="$2" sym col word t id tag time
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
    time=$(chat_time "$file")
    ST_LINES="$ST_LINES$time:$(printf '    %s%s%s  %-44s %8s  %s  %s%-27s%s %s%s%s' "$col" "$sym" "$C_OFF" "$t" "$(fmt_size "$(fsize "$file")")" \
        "$(fmt_time "$time")" "$col" "$word" "$C_OFF" "$C_DIM" "$tag" "$C_OFF")"$'\n'
}

status_flush() {  # prints one project's lines, newest message first
    printf '%s' "$ST_LINES" | LC_ALL=C sort -t: -k1,1rn | LC_ALL=C cut -d: -f2-   # C: a cut-off name can stop macOS's sort
    ST_LINES=""
}

do_status() {  # every shared chat and how it compares with this computer, plus this project's chats not shared yet
    resolve_drive_root
    local drive_chats="$DRIVE_ROOT/claude-chats" pd df id lf st project here_dir="" here_label="" f any=0 line
    ST_LINES=""; ST_SAME=0; ST_NEWER=0; ST_OLDER=0; ST_BOTH=0; ST_DRIVE=0; ST_NEW=0
    echo
    echo "  ${C_CYAN}claude-chat-sync $TOOL_VERSION${C_OFF}   ${C_DIM}status at $(date '+%d %b %H:%M')   Drive: $drive_chats${C_OFF}"
    if [ -n "$(auto_version)" ]; then
        line=$(grep '  Sent to Drive: ' "$AUTO_STATE/log.txt" 2>/dev/null | tail -n 1 | head -c 16)
        echo "${C_DIM}  Automatic sync is on${line:+, last sent $line}${C_OFF}"
    fi
    for pd in "$drive_chats"/*/; do
        project=$(basename "$pd")
        if [ "$project" = "_sync-tool" ] || [ ! -d "$pd" ]; then continue; fi
        if [ -z "$(list_chats "$pd")" ]; then continue; fi
        echo; echo "  ${C_BOLD}$project${C_OFF}"
        for df in $(list_chats "$pd"); do
            any=1; id="${df%.jsonl}"
            lf=$(local_chat_file "$id")
            if [ -n "$lf" ]; then st=$(sync_state "$lf" "$pd$df") || exit 1; status_row "$st" "$lf"
            else status_row drive-only "$pd$df"; fi
        done
        status_flush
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
        status_flush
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

# ---------- automatic sync ----------
# "auto on" makes a small Claude Code plugin in ~/.claude/skills/chat-sync-auto. Its hooks run this script ("hook") when
# a chat is opened, after each reply, and when it is closed. It sends chats you already share, and never does more than that:
# no new chats, no pull, and no replacing a Drive copy that has messages this computer doesn't.
# settings.json isn't touched: "auto off" deletes the folder.

auto_read()   { cat "$AUTO_STATE/$1/$2.txt" 2>/dev/null; }                                       # kind, chat id
auto_write()  { mkdir -p "$AUTO_STATE/$1" && printf '%s' "$3" > "$AUTO_STATE/$1/$2.txt"; }       # kind, chat id, text
auto_remove() { rm -f "$AUTO_STATE/$1/$2.txt"; }                                                 # kind, chat id

auto_log() {
    local log="$AUTO_STATE/log.txt"
    mkdir -p "$AUTO_STATE" || return
    if [ -f "$log" ] && [ "$(fsize "$log")" -gt 204800 ]; then tail -n 500 "$log" > "$log.new" && mv "$log.new" "$log"; fi
    printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M')" "$1" >> "$log"
}

auto_version() {  # the version of the tool automatic sync runs, or nothing when it is off
    if [ -f "$AUTO_DIR/.claude-plugin/plugin.json" ]; then tool_version "$AUTO_DIR"; fi
}

drive_copies() {  # a chat's files on Drive, one per line. It can be stored under more than one project
    local f
    for f in "$DRIVE_ROOT/claude-chats"/*/"$1.jsonl"; do
        case "$f" in */_sync-tool/*) continue ;; esac
        if [ -f "$f" ]; then printf '%s\n' "$f"; fi
    done
}

drive_sign() {  # changes when a Drive copy of this chat does
    local f
    drive_copies "$1" | while IFS= read -r f; do printf '%s:%s ' "$(fsize "$f")" "$(mtime "$f")"; done
}

send_chat_rest() {  # id, local folder, drive folder: brings a Drive copy up to date, after compare_chat
    # When it is the start of the chat here, only the rest is written: quick, and if Claude Code is closed halfway
    # the copy on Drive is still a good one.
    local id="$1" ld="$2" dd="$3" f to
    if [ "$CC_STARTS" -eq 0 ]; then copy_chat "$id" "$ld" "$dd"; return; fi
    if [ "$(fsize "$dd/$id.jsonl")" != "$CC_SIZE" ]; then die "Drive's copy of $id changed just now. The next reply sends it."; fi
    tail -c "+$((CC_SIZE + 1))" "$ld/$id.jsonl" >> "$dd/$id.jsonl" || die "Could not write $dd/$id.jsonl"
    # The chat's folder (sub-agent chats, large tool outputs): only what is new or changed.
    if [ ! -d "$ld/$id" ]; then return; fi
    (cd "$ld/$id" && find . -type f) | while IFS= read -r f; do
        to="$dd/$id/${f#./}"
        if [ -e "$to" ] && [ ! "$ld/$id/$f" -nt "$to" ]; then continue; fi
        mkdir -p "$(dirname "$to")" && { cp -p "$ld/$id/$f" "$to" 2>/dev/null || cp "$ld/$id/$f" "$to"; }
    done
}

sync_auto_chat() {  # id, chat file, 1 to send: sends a shared chat to Drive, and notices when Drive has messages it doesn't have:
    # that leaves a warning for the next message, once for each new copy on Drive. Sets AUTO_TEXT to the warning.
    local id="$1" lf="$2" send="$3" copies c ahead="" both=0 sign
    AUTO_TEXT=""
    copies=$(drive_copies "$id")
    if [ -z "$copies" ]; then return; fi   # not shared: nothing to do
    if [ "$send" -eq 0 ] && [ "$(auto_read known "$id")" = "$(drive_sign "$id")" ]; then return; fi   # nothing new on Drive
    while IFS= read -r c; do
        compare_chat "$lf" "$c"
        case "$CC_STATE" in
            older)    ahead="$c"; both=0 ;;
            diverged) ahead="$c"; both=1 ;;
            newer)
                if [ "$send" -eq 1 ]; then
                    send_chat_rest "$id" "$(dirname "$lf")" "$(dirname "$c")"
                    auto_log "Sent to Drive: $(basename "$(dirname "$c")")  $(chat_title "$lf")"
                fi ;;
        esac
    done <<EOT
$copies
EOT
    sign=$(drive_sign "$id")
    if [ -z "$ahead" ]; then auto_write known "$id" "$sign"; auto_remove warn "$id"; return; fi
    if [ "$(auto_read known "$id")" = "$sign" ]; then return; fi   # you were told about this copy before
    AUTO_TEXT="this chat has newer messages on Google Drive, from another computer"
    if [ "$both" -eq 1 ]; then AUTO_TEXT="this chat was also continued on another computer, and Google Drive has those messages"; fi
    AUTO_TEXT="$AUTO_TEXT ($(fmt_last_message "$ahead") there, $(fmt_last_message "$lf") here)."
    auto_write warn "$id" "$AUTO_TEXT"
    auto_log "Not sent, Drive has messages this computer doesn't: $(basename "$(dirname "$ahead")")  $(chat_title "$lf")"
}

is_run() {  # process id: whether that is a run of this tool that is still going (an old id can be another program's by now)
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    case "$(ps -p "$1" -o args= 2>/dev/null || echo claude-chats-sync)" in *claude-chats-sync*) return 0 ;; esac
    return 1
}

is_waiting() {  # whether another run is still waiting to send this chat (closing Claude Code stops them)
    is_run "$(auto_read wait "$1")"
}

wait_for_pause() {  # id, chat file
    # Drive uploads the whole file every time, so a big chat waits until you pause: 1 minute for every 10 MB, 15 at most.
    # Fails when this isn't the time: another run is already waiting for this chat.
    local id="$1" f="$2" n need left
    n=$(($(fsize "$f") / 10485760)); if [ "$n" -gt 15 ]; then n=15; fi
    need=$((n * ${CHAT_SYNC_PAUSE:-60}))   # seconds; the variable is for testing
    if [ "$need" -le 0 ]; then return 0; fi
    if is_waiting "$id"; then return 1; fi
    auto_write wait "$id" "$$"
    while [ -f "$f" ]; do
        left=$((need - ($(date +%s) - $(mtime "$f"))))
        if [ "$left" -le 0 ]; then return 0; fi
        sleep "$left"
    done
    return 1
}

auto_lock() {  # one run at a time, so two never write the same Drive file. Gives the lock back when this script ends
    local i=0 owner
    mkdir -p "$AUTO_STATE"
    while ! mkdir "$AUTO_STATE/lock" 2>/dev/null; do
        i=$((i + 1)); if [ "$i" -gt 60 ]; then return 1; fi
        sleep 1
        owner=$(cat "$AUTO_STATE/lock/pid" 2>/dev/null)
        if ! is_run "$owner" && [ "$(cat "$AUTO_STATE/lock/pid" 2>/dev/null)" = "$owner" ]; then rm -rf "$AUTO_STATE/lock"; fi   # left by a run that was stopped
    done
    echo "$$" > "$AUTO_STATE/lock/pid"
    trap 'rm -rf "$AUTO_STATE/lock"' EXIT
}

json_text() { printf '%s' "$1" | tr '\t\r\n' '   ' | sed 's/[\\"]/\\&/g'; }   # for inside a JSON string

do_hook() {  # called by Claude Code, which passes what happened as JSON. Nothing here may get in the way of the chat
    local json id what path text
    if [ "$MODE" = "closed" ]; then if find_drive_root; then auto_catch_up ""; fi; return; fi   # started by SessionEnd below
    json=$(cat)
    id=$(printf '%s' "$json" | LC_ALL=C sed -nE 's/.*"session_id" *: *"([A-Za-z0-9-]+)".*/\1/p' | head -n 1)
    what=$(printf '%s' "$json" | LC_ALL=C sed -nE 's/.*"hook_event_name" *: *"([A-Za-z]+)".*/\1/p' | head -n 1)
    if ! find_drive_root; then return; fi   # Drive isn't there (yet): what waits to be sent keeps waiting
    if [ "$MODE" = "catch-up" ]; then auto_catch_up "$id"; return; fi
    if [ -z "$id" ]; then return; fi
    if [ "$what" = "UserPromptSubmit" ]; then
        text=$(auto_read warn "$id")
        if [ -z "$text" ]; then return; fi
        auto_remove warn "$id"
        auto_write known "$id" "$(drive_sign "$id")"
        printf '{"decision":"block","reason":"claude-chat-sync: %s"}' "$(json_text "Your message was not sent yet: $text To get them, close this chat, run Pull, and open it again. To go on without them, send your message again.")"
        return
    fi
    # Windows paths come as C:\\Users\\...: forward slashes work in Git Bash, and no other system has backslashes here.
    path=$(printf '%s' "$json" | LC_ALL=C sed -nE 's/.*"transcript_path" *: *"(([^"\\]|\\.)+)".*/\1/p' | head -n 1 | sed 's#\\\\#/#g')
    if [ ! -f "$path" ] || [ -z "$(drive_copies "$id")" ]; then return; fi
    case "$what" in
        SessionStart)
            sync_auto_chat "$id" "$path" 0
            if [ -n "$AUTO_TEXT" ]; then printf '{"systemMessage":"claude-chat-sync: %s"}' "$(json_text "$AUTO_TEXT To get them, close this chat, run Pull, and open it again.")"; fi ;;
        Stop)
            sleep 1   # let Claude Code finish writing the reply
            if ! wait_for_pause "$id" "$path" || [ -z "$(auto_version)" ]; then return; fi   # (turned off while it waited)
            if auto_lock; then sync_auto_chat "$id" "$path" 1; fi
            auto_remove wait "$id" ;;
        SessionEnd)
            # Claude Code only waits a second or so for this. So a separate process sends the chat, and it goes on after
            # Claude Code is closed. If even that is stopped, the next start of Claude Code sends it.
            auto_remove warn "$id"
            auto_write wait "$id" closed
            (nohup bash "$SCRIPT_DIR/claude-chats-sync.sh" hook closed < /dev/null > /dev/null 2>&1 &) ;;
    esac
}

auto_catch_up() {  # sends the chats that were closed, or still waiting for a pause when Claude Code was stopped. Clears old warnings
    local f id lf
    for f in "$AUTO_STATE"/warn/*.txt; do
        id=$(basename "$f" .txt)
        if [ -f "$f" ] && [ "$id" != "$1" ] && [ $(($(date +%s) - $(mtime "$f"))) -gt 86400 ]; then rm -f "$f"; fi
    done
    for f in "$AUTO_STATE"/wait/*.txt; do
        id=$(basename "$f" .txt)
        if [ ! -f "$f" ] || is_waiting "$id"; then continue; fi
        lf=$(local_chat_file "$id")
        if [ -n "$lf" ] && { [ -n "${LOCKED:-}" ] || auto_lock; }; then LOCKED=1; sync_auto_chat "$id" "$lf" 1; fi
        auto_remove wait "$id"
    done
}

install_auto_sync() {  # the plugin: this tool, and the hooks that run it
    local f run gate
    mkdir -p "$AUTO_DIR/.claude-plugin" "$AUTO_DIR/hooks" || die "Could not create $AUTO_DIR"
    for f in claude-chats-sync.sh claude-chats-sync.ps1; do
        if [ -f "$SCRIPT_DIR/$f" ] && [ ! "$SCRIPT_DIR/$f" -ef "$AUTO_DIR/$f" ]; then cp "$SCRIPT_DIR/$f" "$AUTO_DIR/"; fi
    done
    run='"type": "command", "command": "bash \"${CLAUDE_PLUGIN_ROOT}/claude-chats-sync.sh\" hook'
    # Before a message: runs the script only when there is a warning to show.
    gate='"type": "command", "command": "if ls \"${CLAUDE_CONFIG_DIR:-$HOME/.claude}/chat-sync-auto/warn/\"*.txt >/dev/null 2>&1; then bash \"${CLAUDE_PLUGIN_ROOT}/claude-chats-sync.sh\" hook; fi"'
    cat > "$AUTO_DIR/hooks/hooks.json" <<EOT
{
  "hooks": {
    "SessionStart": [
      { "matcher": "resume", "hooks": [ { $run", "timeout": 20 } ] },
      { "matcher": "startup|resume", "hooks": [ { $run catch-up", "async": true } ] }
    ],
    "UserPromptSubmit": [ { "hooks": [ { $gate, "timeout": 20 } ] } ],
    "Stop": [ { "hooks": [ { $run", "async": true, "timeout": 7200 } ] } ],
    "SessionEnd": [ { "hooks": [ { $run", "timeout": 20 } ] } ]
  }
}
EOT
    # Last: Claude Code only sees a plugin when this file is there.
    printf '{ "name": "chat-sync-auto", "version": "%s.0", "description": "Automatic sync of claude-chat-sync: sends shared chats to Drive after each reply. Turn it off with: claude-chats-sync auto off" }' \
        "$TOOL_VERSION" > "$AUTO_DIR/.claude-plugin/plugin.json"
}

update_auto_sync() {  # after push or pull: automatic sync has its own copy of the tool, so bring that up to date too
    local v; v=$(auto_version)
    if [ -z "$v" ] || [ "$(printf '%s\n' "$v" "$TOOL_VERSION" | highest_version)" = "$v" ]; then return; fi
    install_auto_sync
    echo "${C_DIM}  Automatic sync now uses version $TOOL_VERSION too.${C_OFF}"
}

do_auto() {
    local v ans mode="$MODE"
    v=$(auto_version)
    case "$mode" in
        on|off) ;;
        ''|status)
            echo
            if [ -n "$v" ]; then
                echo "${C_GREEN}  Automatic sync is ON on this computer (version $v).${C_OFF}"
                if [ -f "$AUTO_STATE/log.txt" ]; then echo "${C_DIM}  Last entries of its log:"; tail -n 5 "$AUTO_STATE/log.txt" | sed 's/^/    /'; printf '%s' "$C_OFF"
                else echo "${C_DIM}  It has not sent anything yet.${C_OFF}"; fi
                ans=off
            else
                echo "  Automatic sync is OFF on this computer."
                echo "${C_DIM}  When it is on, every chat you share goes to Drive by itself after each reply. It never shares a new chat,"
                echo "  never pulls, and tells you when you open a chat that has newer messages on Drive.${C_OFF}"
                ans=on
            fi
            if [ "$mode" = "status" ]; then return; fi
            echo
            mode="$ans"
            read -r -p "  Turn it $mode? (y/N) " ans || ans=""
            case "$ans" in y|Y|yes|YES|Yes) ;; *) return ;; esac ;;
        *) die "Unknown: auto $mode. Use auto on, auto off or auto status." ;;
    esac
    echo
    if [ "$mode" = "on" ]; then
        resolve_drive_root
        mkdir -p "$CLAUDE_HOME" && printf '%s\n' "$DRIVE_ROOT" > "$CONFIG_FILE"   # the hooks run without --drive
        install_auto_sync
        echo "${C_GREEN}  Automatic sync is now ON on this computer.${C_OFF}"
        echo "  It starts with the chats you open from now on: reload VS Code, or start claude again."
        echo "  Turn it on once on your other computers too."
        return
    fi
    rm -rf "$AUTO_DIR" "$AUTO_STATE"
    echo "  Automatic sync is now OFF on this computer. Push still works as before."
}

# ---------- delete ----------

chat_size() {  # a chat file: its size with its folder (sub-agent chats, large tool outputs), in bytes
    local n; n=$(fsize "$1")
    if [ -d "${1%.jsonl}" ]; then n=$((n + $(find "${1%.jsonl}" -type f -exec ls -ln {} + | awk '{ s += $5 } END { printf "%.0f", s }'))); fi
    printf '%s' "$n"
}

chats_by_size() {  # "biggest size:id:size on Drive:size here" for every chat on Drive and on this computer, biggest first
    local f
    {
        for f in "$1"/*/*.jsonl; do
            case "$f" in */_sync-tool/*) continue ;; esac
            if [ -f "$f" ]; then printf 'd %s %s\n' "$(basename "$f" .jsonl)" "$(chat_size "$f")"; fi
        done
        for f in "$CLAUDE_PROJECTS"/*/*.jsonl; do
            if [ -f "$f" ]; then printf 'l %s %s\n' "$(basename "$f" .jsonl)" "$(chat_size "$f")"; fi
        done
    } | awk '{ ids[$2] = 1; if ($1 == "d") d[$2] += $3; else l[$2] += $3 }
             END { for (i in ids) printf "%.0f:%s:%.0f:%.0f\n", (d[i] > l[i] ? d[i] : l[i]), i, d[i], l[i] }' | sort -t: -k1,1rn -k2,2
}

chat_places() {  # drive chats folder, id: sets CP_DRIVE and CP_HERE (its files, one per line), CP_TITLE, CP_PROJECT and CP_FILE
    local f n best=-1 nl=$'\n' cwd
    CP_DRIVE=""; CP_HERE=""; CP_PROJECT=""; CP_FILE=""
    for f in "$CLAUDE_PROJECTS"/*/"$2.jsonl" "$1"/*/"$2.jsonl"; do
        case "$f" in */_sync-tool/*) continue ;; esac
        if [ ! -f "$f" ]; then continue; fi
        case "$f" in
            "$CLAUDE_PROJECTS"/*) CP_HERE="$CP_HERE$f$nl" ;;
            *) CP_DRIVE="$CP_DRIVE$f$nl"; CP_PROJECT="$CP_PROJECT${CP_PROJECT:+, }$(basename "$(dirname "$f")")" ;;
        esac
        n=$(fsize "$f"); if [ "$n" -gt "$best" ]; then best=$n; CP_FILE="$f"; fi
    done
    CP_TITLE=$(chat_title "$CP_FILE")
    if [ -z "$CP_PROJECT" ]; then
        cwd=$(chat_cwd "$CP_FILE")
        if [ -n "$cwd" ]; then CP_PROJECT=$(leaf "$cwd"); else CP_PROJECT=$(basename "$(dirname "$CP_FILE")"); fi
    fi
}

lost_messages() {  # 1 if it goes from Drive, 1 if it goes from here: what would be gone for good from both, or nothing when a
    # full copy stays. After chat_places.
    local gone="" keep="" g k covered
    if [ "$1" -eq 1 ]; then gone="$CP_DRIVE"; else keep="$CP_DRIVE"; fi
    if [ "$2" -eq 1 ]; then gone="$gone$CP_HERE"; else keep="$keep$CP_HERE"; fi
    if [ -z "$keep" ]; then
        if [ "$2" -eq 0 ]; then echo "not on this computer: this may be the only copy"
        elif [ "$1" -eq 0 ]; then echo "not on Drive: this may be the only copy"
        else echo "no copy stays on Drive or this computer"; fi
        return
    fi
    while IFS= read -r g; do
        if [ -z "$g" ]; then continue; fi
        covered=0
        while IFS= read -r k; do
            if [ -z "$k" ]; then continue; fi
            compare_chat "$g" "$k"
            case "$CC_STATE" in same|older) covered=1; break ;; esac
        done <<EOT
$keep
EOT
        if [ "$covered" -eq 0 ]; then echo "has messages that the copy you keep does not have"; return; fi
    done <<EOT
$gone
EOT
}

remove_chat_files() {  # chat files, one per line: deletes each with its folder, and the project's folder if that was its last one
    local f
    while IFS= read -r f; do
        if [ -z "$f" ]; then continue; fi
        rm -f "$f" || die "Could not delete $f"
        if [ -d "${f%.jsonl}" ]; then rm -rf "${f%.jsonl}"; fi
        rmdir "$(dirname "$f")" 2>/dev/null
    done <<EOT
$1
EOT
}

do_delete() {  # pick chats and delete them from Drive, from this computer, or from both. Says so when the last copy would go
    local drive_chats rows n=0 row id d l shown=0 next ans more i where from_drive=0 from_here=0 picked="" nl=$'\n'
    local tag lost risky=0 total=0 count=0 name size places ids_d="" ids_l="" f any_drive=0 any_here=0 mins
    local -a r_id r_d r_l
    resolve_drive_root
    drive_chats="$DRIVE_ROOT/claude-chats"
    rows=$(chats_by_size "$drive_chats")
    if [ -z "$rows" ]; then echo "No chats on Drive or on this computer."; return; fi
    for row in $rows; do
        n=$((n + 1)); row="${row#*:}"; r_id[$n]="${row%%:*}"; row="${row#*:}"; r_d[$n]="${row%%:*}"; r_l[$n]="${row#*:}"
    done

    if [ -n "$CHAT" ]; then
        for ans in $(printf '%s' "$CHAT" | tr ',' ' '); do
            i=1; shown=0
            while [ "$i" -le "$n" ]; do
                case "${r_id[$i]}" in "$ans"*) shown=$((shown + 1)); id=$i ;; esac
                i=$((i + 1))
            done
            if [ "$shown" -eq 0 ]; then die "No chat has an id starting with '$ans'."; fi
            if [ "$shown" -gt 1 ]; then die "'$ans' is the start of $shown chat ids. Give more of the id."; fi
            case " $picked" in *" $id "*) ;; *) picked="$picked$id " ;; esac
        done
    else
        echo
        echo "${C_CYAN}  Your chats, biggest first${C_OFF}"
        printf '%s' "$C_DIM"
        printf '%s\n' "$rows" | awk -F: '{ if ($3 > 0) { nd++; d += $3 } if ($4 > 0) { nl++; l += $4 } }
            function mb(b) { return b >= 1048576 ? sprintf("%.1f MB", b / 1048576) : sprintf("%d KB", b / 1024 + 0.5) }
            END { printf "  Google Drive: %d chats, %s     This computer: %d chats, %s\n", nd, mb(d), nl, mb(l) }'
        echo; echo "           Drive       Here  last message${C_OFF}"
        while :; do
            next=$((shown + 20)); if [ "$next" -gt "$n" ]; then next=$n; fi
            while [ "$shown" -lt "$next" ]; do
                shown=$((shown + 1)); id="${r_id[$shown]}"
                chat_places "$drive_chats" "$id"
                d="-"; if [ -n "$CP_DRIVE" ]; then d=$(fmt_size "${r_d[$shown]}"); fi
                l="-"; if [ -n "$CP_HERE" ]; then l=$(fmt_size "${r_l[$shown]}"); fi
                tag="${id:0:8}"; if [ "$id" = "${CLAUDE_CODE_SESSION_ID:-}" ]; then tag="$tag  < this chat"; fi
                printf '  %3d) %9s  %9s  %s  %s  %s(%s)  %s%s\n' "$shown" "$d" "$l" "$(fmt_time "$(chat_time "$CP_FILE")")" "$CP_TITLE" "$C_DIM" "$CP_PROJECT" "$tag" "$C_OFF"
            done
            echo
            more=""; if [ "$shown" -lt "$n" ]; then more=", m for more"; fi
            read -r -p "Numbers of the chats to DELETE (e.g. 1,3 or 2-4)$more, or press Enter to cancel: " ans || ans=""
            if [ "$ans" != "m" ] || [ -z "$more" ]; then break; fi
        done
        if [ -z "$ans" ]; then echo "Nothing deleted."; return; fi
        parse_pick "$ans" "$shown"; picked="$PICKED"
    fi

    where="$FROM"
    if [ -z "$where" ]; then
        if [ "$YES" -eq 1 ]; then die "Say where to delete from: --from drive, here or both."; fi
        echo
        echo "Delete from:   1) Google Drive   2) this computer   3) both"
        read -r -p "Number, or press Enter to cancel: " ans || ans=""
        case "$ans" in 1) where=drive ;; 2) where=here ;; 3) where=both ;; *) echo "Nothing deleted."; return ;; esac
    fi
    case "$where" in
        drive) from_drive=1 ;;
        here|laptop) from_here=1 ;;
        both) from_drive=1; from_here=1 ;;
        *) die "Unknown place '$where'. Use drive, here or both." ;;
    esac

    echo
    for i in $picked; do
        id="${r_id[$i]}"; chat_places "$drive_chats" "$id"
        name="$CP_TITLE  ($CP_PROJECT)"
        d=0; if [ "$from_drive" -eq 1 ] && [ -n "$CP_DRIVE" ]; then d=1; fi
        l=0; if [ "$from_here" -eq 1 ] && [ -n "$CP_HERE" ]; then l=1; fi
        if [ "$l" -eq 1 ]; then
            # Claude Code would write an open chat's file again, with only the new part in it.
            mins=999
            while IFS= read -r f; do
                if [ -n "$f" ] && [ $((($(date +%s) - $(mtime "$f")) / 60)) -lt "$mins" ]; then mins=$((($(date +%s) - $(mtime "$f")) / 60)); fi
            done <<EOT
$CP_HERE
EOT
            if [ "$id" = "${CLAUDE_CODE_SESSION_ID:-}" ] || [ "$mins" -lt 10 ]; then
                echo "${C_YELLOW}  Skipped: $name - it looks open in Claude Code. Close it, wait 10 minutes, and try again.${C_OFF}"
                continue
            fi
        fi
        if [ "$d$l" = "00" ]; then echo "${C_YELLOW}  Skipped: $name - it isn't there.${C_OFF}"; continue; fi
        size=0; places=""
        if [ "$d" -eq 1 ]; then size=$((size + r_d[i])); places="Google Drive"; ids_d="$ids_d$id "; any_drive=1; fi
        if [ "$l" -eq 1 ]; then size=$((size + r_l[i])); places="$places${places:+ and }this computer"; ids_l="$ids_l$id "; any_here=1; fi
        lost=$(lost_messages "$d" "$l") || exit 1
        if [ -n "$lost" ]; then
            risky=$((risky + 1))
            printf '%s  %s: %9s from %s\n      CAREFUL: %s%s\n' "$C_RED" "$name" "$(fmt_size "$size")" "$places" "$lost" "$C_OFF"
        else printf '  %s: %9s from %s\n' "$name" "$(fmt_size "$size")" "$places"; fi
        total=$((total + size)); count=$((count + 1))
    done
    echo
    if [ "$count" -eq 0 ]; then echo "Nothing deleted."; return; fi

    if [ "$YES" -eq 1 ]; then
        if [ "$risky" -gt 0 ]; then echo "${C_YELLOW}Nothing deleted: $risky of these would lose messages. To do that, run delete yourself and confirm it there.${C_OFF}"; return; fi
    elif [ "$risky" -gt 0 ]; then
        read -r -p "Messages would be lost (see CAREFUL). To delete anyway, type DELETE ($(fmt_size "$total")): " ans || ans=""
        if [ "$ans" != "DELETE" ]; then echo "Nothing deleted."; return; fi
    else
        read -r -p "Delete $count chat(s), $(fmt_size "$total")? (y/N) " ans || ans=""
        case "$ans" in y|Y|yes|YES|Yes) ;; *) echo "Nothing deleted."; return ;; esac
    fi

    echo
    for i in $picked; do
        id="${r_id[$i]}"; d=0; l=0
        case " $ids_d" in *" $id "*) d=1 ;; esac
        case " $ids_l" in *" $id "*) l=1 ;; esac
        if [ "$d$l" = "00" ]; then continue; fi
        chat_places "$drive_chats" "$id"
        if [ "$d" -eq 1 ]; then remove_chat_files "$CP_DRIVE"; fi
        if [ "$l" -eq 1 ]; then
            remove_chat_files "$CP_HERE"
            # Still on Drive: remember, or the next pull brings it straight back.
            if [ "$d" -eq 0 ] && [ -n "$CP_DRIVE" ] && ! deleted_here "$id"; then echo "$id" >> "$DELETED_FILE"; fi
        fi
        echo "${C_GREEN}  Deleted: $CP_TITLE${C_OFF}"
    done
    echo
    if [ "$any_drive" -eq 1 ]; then
        echo "  Google Drive keeps deleted files in its Trash for 30 days, and they use your storage until then."
        echo "  To free the space now, or to get a chat back: https://drive.google.com/drive/trash"
        echo "  Your other computers keep their own copies of these chats."
    fi
    if [ "$any_here" -eq 1 ]; then echo "  This computer's copies are gone for good."; fi
}

deleted_here() {  # whether a chat was deleted from this computer but kept on Drive: pull leaves it there
    [ -f "$DELETED_FILE" ] && tr -d '\r' < "$DELETED_FILE" | grep -qxF "$1"
}

# ---------- main ----------

USE_DRIVE=0
while [ $# -gt 0 ]; do
    if [ "$ACTION" = "auto" ] && [ "$1" = "status" ]; then MODE=status; shift; continue; fi
    case "$1" in
        push|pull|status|auto|delete|hook) ACTION="$1" ;;
        on|off|catch-up|closed) MODE="$1" ;;
        --from)       FROM="$2"; shift ;;
        --yes|-y)     YES=1 ;;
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
if [ "$ACTION" = "hook" ]; then do_hook 2>/dev/null; exit 0; fi   # called by Claude Code, see "automatic sync"
case "$ACTION" in push|pull|auto|delete) echo "${C_DIM}claude-chat-sync $TOOL_VERSION${C_OFF}" ;; esac   # status shows it in its heading
case "$ACTION" in
    push)   do_push ;;
    pull)   do_pull ;;
    status) do_status ;;
    auto)   do_auto ;;
    delete) do_delete ;;
    *)      die "Unknown action '$ACTION'. Use push, pull, status, auto or delete." ;;
esac
case "$ACTION" in push|pull) update_auto_sync ;; esac
