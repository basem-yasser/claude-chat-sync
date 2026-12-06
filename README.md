<p align="center">
  <img src="assets/banner.svg" alt="claude-chat-sync: move your Claude Code chats between Windows PCs with Google Drive" width="100%">
</p>

<p align="center">
  <img alt="Windows 10 and 11" src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?style=flat-square">
  <img alt="PowerShell 5.1 or later" src="https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?style=flat-square">
  <img alt="No install" src="https://img.shields.io/badge/install-none-2dd4bf?style=flat-square">
  <img alt="MIT licence" src="https://img.shields.io/badge/license-MIT-a78bfa?style=flat-square">
</p>

<p align="center"><b>Started a Claude Code chat on your desktop? Carry on with it on your laptop.</b></p>

---

Claude Code keeps every chat on the computer where it happened, in `%USERPROFILE%\.claude\projects`. On your other PC those conversations simply aren't there.

**claude-chat-sync** copies the chats you pick into your Google Drive, then brings them into Claude Code on your other PC. They show up in **Past Conversations** and you can resume them like any other chat.

- 🎯 **You choose** which chats to share. Nothing else leaves your PC.
- 🖱️ **Double-click** to push or pull. No install, no admin rights.
- 🔄 **Keeps chats current.** Continue a shared chat, and the next push updates it.
- 🛡️ **Never overwrites newer work.** The newer copy of a chat always wins.
- ☁️ **Any synced folder.** Google Drive by default; OneDrive or Dropbox with one option.

## How it works

```mermaid
flowchart LR
    A["💻 PC A<br/>Claude Code chats"] -- "push<br/>(the chats you pick)" --> D[("☁️ Google Drive<br/>My Drive\claude-chats")]
    D -- "pull<br/>(new and newer chats)" --> B["💻 PC B<br/>Claude Code chats"]
```

Every Claude Code chat is one `.jsonl` file. **Push** copies the ones you pick to `My Drive\claude-chats\<project>\`, and Google Drive uploads them. **Pull** copies them into the same project on the other PC.

Each push also puts a copy of the tool in `My Drive\claude-chats\_sync-tool`, so your other PC can run it straight from Drive.

<p align="center">
  <img src="assets/demo.svg" alt="A push: pick the project, see its chats, type 1,4; two chats are added and one already on Drive is updated" width="820">
</p>

## Quick start

### What you need

- **Windows 10 or 11** on both PCs. PowerShell 5.1 is built in; PowerShell 7 is used if you have it.
- **Claude Code**, in the terminal or in VS Code.
- **[Google Drive for desktop](https://www.google.com/drive/download/)**, signed in to the same Google account on both PCs. During its setup, skip the step that offers to sync folders from your computer: this tool doesn't need any.

### 1. Get the tool on PC A

Click **Code → Download ZIP** above and extract it, or:

```powershell
git clone https://github.com/basem-yasser/claude-chat-sync.git
```

### 2. Push chats from PC A

1. Double-click **`Push chats to Drive.cmd`**.
2. Pick the project.
3. Type the numbers of the chats to share, like `1,3` or `2-4`.
4. Wait until the Google Drive icon in the taskbar says everything is synced.

### 3. Pull them on PC B

1. In File Explorer, open **`My Drive\claude-chats\_sync-tool`** (usually `G:\My Drive\...`).
2. Double-click **`Pull chats from Drive.cmd`**.
3. Pick the project. If PC B has no Claude Code chats for it yet, choose `0` and type the folder where the project lives on PC B.
4. In VS Code, press `Ctrl+Shift+P` and run **Developer: Reload Window**. The chats are now in **Past Conversations**. In a terminal, `claude --resume` lists them.

That's it. Both PCs can push and pull, so chats can travel both ways.

## Everyday use

| You want to | Do this |
|---|---|
| Share another chat | Push and type its number |
| Get the latest of a shared chat | Pull on the PC you're moving to |
| Send back what you did on PC B | Push on PC B: shared chats it changed are updated automatically |

> [!IMPORTANT]
> **Don't continue the same chat on both PCs at the same time.** Finish on one, push, let Drive sync, then pull on the other. Two copies that both grew can't be merged, so the tool keeps each PC's newer copy and tells you.

### What gets copied

| Chat is… | Push | Pull |
|---|---|---|
| Only on this side | Added if you pick it | Added |
| The same on both sides | Skipped | Skipped |
| Newer on this PC | Drive copy updated | Kept; you're told to push it |
| Newer on Drive | Skipped; you're told to pull first | Updated |

A chat file only ever grows, so "newer" means a different size and a later change time.

## Command line

Double-clicking runs the same script with menus. You can also call it yourself:

```powershell
.\claude-chats-sync.ps1 push                                # menus, like double-clicking
.\claude-chats-sync.ps1 pull -Project C:\code\my-app        # skip the project menu
.\claude-chats-sync.ps1 push -Project . -Pick "1,3"         # no questions at all
.\claude-chats-sync.ps1 push -DriveRoot "$env:USERPROFILE\OneDrive"   # use OneDrive instead
```

| Option | What it does |
|---|---|
| `push` / `pull` | Send chats to Drive, or bring them from Drive. Asked for if left out. |
| `-Project` | The project's code folder. If left out, the current folder is used when Claude Code has chats for it; otherwise you get a menu. |
| `-DriveRoot` | The synced folder to use. Google Drive is found on its own, and the choice is saved in `%USERPROFILE%\.claude\chat-sync-drive.txt`. |
| `-Pick` | Push only: chat numbers to add, like `1,3` or `2-4`, or `none`. |

If PowerShell says running scripts is disabled, use the `.cmd` files, or run `powershell -ExecutionPolicy Bypass -File .\claude-chats-sync.ps1 push`. Either way the bypass applies to this one run only.

## Where things live

| What | Where |
|---|---|
| Claude Code's chats | `%USERPROFILE%\.claude\projects\<project path, with \ and : turned into ->\<chat id>.jsonl` |
| Shared chats | `My Drive\claude-chats\<project folder name>\` |
| The tool, for your other PC | `My Drive\claude-chats\_sync-tool\` |
| Which Drive folder to use | `%USERPROFILE%\.claude\chat-sync-drive.txt` |

Projects are matched by **folder name**, so `C:\code\my-app` on one PC and `D:\work\my-app` on the other share their chats. The other side of that: two different projects with the same folder name would share too.

## Privacy and safety

- **Chats hold everything from a session:** your messages, Claude's replies, the contents of files it read, command output, and sometimes passwords or API keys. The tool puts them only in **your own** Google Drive, as private files.
- **Never commit chat files to a git repository** or share your `claude-chats` folder. This repo's `.gitignore` blocks `*.jsonl` as a safety net.
- The tool **only copies files**. It never deletes a chat and never touches your Claude login or settings.
- It's one PowerShell script with no dependencies. Read it before you run it: [`claude-chats-sync.ps1`](claude-chats-sync.ps1).

## Troubleshooting

<details>
<summary><b>"Google Drive folder not found"</b></summary>

Install Google Drive for desktop and sign in, or paste the path of your **My Drive** folder when asked. The path is remembered; to change it later, delete `%USERPROFILE%\.claude\chat-sync-drive.txt`.
</details>

<details>
<summary><b>The chats don't show up in VS Code</b></summary>

Reload the window (`Ctrl+Shift+P` → **Developer: Reload Window**) and check that VS Code has the same project folder open that you picked in the menu.
</details>

<details>
<summary><b>"Drive copy is newer - pull first"</b></summary>

That chat was continued on your other PC. Pull first to get that version, then push.
</details>

<details>
<summary><b>Windows warns about the files when I open them</b></summary>

Files downloaded from the internet are marked by Windows. Right-click each `.cmd` file → **Properties** → tick **Unblock** → **OK**.
</details>

<details>
<summary><b>I pulled chats into the wrong project</b></summary>

They're plain files. Delete them from `%USERPROFILE%\.claude\projects\<that project's folder>`.
</details>

## Limits

- **Windows only** for now. Pull requests for macOS and Linux are welcome.
- It copies whole chats; it doesn't merge two copies that were continued separately.
- It moves the conversation, not your setup: skills, plugins and settings stay on each PC.

## Disclaimer

This is an unofficial community tool. It is not made, endorsed or supported by Anthropic. Claude and Claude Code are trademarks of Anthropic, PBC. Google Drive is a trademark of Google LLC.

## License

[MIT](LICENSE)
