---
name: chat-sync
description: Push, check or delete Claude Code chats with the claude-chat-sync tool, which copies chats between the user's computers through their Google Drive. Use when the user says "push this chat", "push my chats", "sync my chats", "is this chat synced / updated / on Drive", "check my chats", "chat sync status", or asks to pull chats from Drive, to turn automatic sync on or off, or to delete chats to free up space.
---

# Chat sync

The user moves Claude Code chats between their own computers with **claude-chat-sync**
(https://github.com/basem-yasser/claude-chat-sync). Each chat is one `.jsonl` file; the tool
copies it to `<My Drive>/claude-chats/<project>/` and back. Chats hold everything from a
session, sometimes passwords or keys: they only ever go to the user's own Drive folder.
Never commit them to git, upload them anywhere else, or copy or delete chat files yourself.
Always go through the tool.

## 1. Find the tool

The Drive folder is the first line of `~/.claude/chat-sync-drive.txt`
(Windows: `%USERPROFILE%\.claude\chat-sync-drive.txt`). Call it ROOT. The tool is the first
of these that exists (`.ps1` on Windows, `.sh` on macOS and Linux):

1. `ROOT/claude-chat-sync/claude-chats-sync.ps1` (where the zip is usually extracted)
2. `ROOT/claude-chats/_sync-tool/claude-chats-sync.ps1` (the copy every push keeps)

If the config file or the tool is missing, tell the user to set up claude-chat-sync first
(link above) and stop.

Run it from the session's project folder (the shell's normal working folder):

- Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File "<tool>.ps1" <action> <flags>`
- macOS / Linux: `bash "<tool>.sh" <action> <flags>`

## 2. Pick the command

| The user asks | Windows | macOS / Linux |
|---|---|---|
| Check, "is it synced?" | `status` | `status` |
| Push this chat | `push -Chat current` | `push --chat current` |
| Push all my chats | `push -All` | `push --all` |
| Push one named chat | `status`, read its 8-character id, then `push -Chat <id>` | same, with `--chat <id>` |
| "Is automatic sync on?" | `auto status` | `auto status` |
| Turn automatic sync on or off | `auto on` / `auto off` | `auto on` / `auto off` |
| Delete chats, free up space | see section 4 | see section 4 |

These never stop to ask a question. Do not run plain `push`, `pull`, `auto` or `delete` without
these flags: they wait for answers you can't give.

**Pull** brings chats from Drive into the chat files Claude Code is using. Don't run it
yourself: an open chat keeps writing to its old copy. Tell the user to close the chats they
want updated and double-click **Pull Claude chats** (or run `pull` in a terminal).

## 3. Do it

1. Run `status`. Show the result as a short Markdown table: project, chat name, state.
2. Run the push.
3. Run `status` again and say what changed in one or two lines. Remind the user to wait
   until the Google Drive icon says it is up to date before pulling on the other computer.

**Automatic sync** sends every chat the user already shares after each reply. Turn it on or off
only when the user asks. It starts with the chats opened after that (reload VS Code, or start
`claude` again), and has to be turned on once on each computer.

## 4. Delete chats

Only when the user asks to delete chats, and only the ones they name. Never suggest it on your own.

1. List them: `delete </dev/null` in bash, or `$null | <the command> delete` in PowerShell. Without
   an answer it shows the 20 biggest chats, with their size on Drive and here, and deletes nothing.
2. Ask the user which chats to delete, and from where: Google Drive, this computer or both. Then
   repeat it back, naming each chat, its size and the place, and wait for a clear yes.
3. Run `delete -Chat <id>,<id> -From drive|here|both -Yes`
   (`delete --chat <id>,<id> --from drive|here|both --yes`).
4. Show what it said. Files deleted from Drive stay in its Trash for 30 days and use storage until
   then: https://drive.google.com/drive/trash. Only the user empties it.

If it answers that messages would be lost, nothing was deleted. Don't look for a way around that, and
don't delete the files yourself: tell the user what it said, and that they can run
**Delete chats.cmd** (or `delete` in a terminal) and type DELETE there.

## What the states mean

| Status says | Meaning | What to do |
|---|---|---|
| up to date | Same on this computer and on Drive | Nothing |
| newer here: push | Continued on this computer since the last push | Push it |
| newer on Drive: pull | Continued on the other computer | Don't push. The user pulls, with the chat closed |
| continued on both computers | Both copies have messages the other lacks | Ask first, see below |
| only on Drive | Shared from the other computer, never pulled here | Nothing, unless the user wants it here (pull) |
| not shared yet | A chat of this project that was never pushed | Push it if the user asks |

**Continued on both computers:** only one copy can be kept. Never pass `-UseLaptop` /
`--use-laptop` on your own. Tell the user what each copy has (sizes and last-message times
are in the push output), say the copy that isn't kept is backed up in
`~/.claude/chat-sync-backups`, and ask: "Replace the Drive copy of <name> with this
computer's copy?" Only after a clear yes, run `push -Chat <id> -UseLaptop`
(`push --chat <id> --use-laptop`).

**This chat:** status marks it `< this chat`. It is always a little ahead while the session
runs: a push sends everything up to now, and later messages need another push.
