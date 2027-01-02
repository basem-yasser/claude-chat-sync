<p align="center">
  <img src="assets/banner.svg" alt="claude-chat-sync: move your Claude Code chats between your computers with Google Drive" width="100%">
</p>

<p align="center">
  <img alt="Windows, macOS and Linux" src="https://img.shields.io/badge/runs%20on-Windows%20%7C%20macOS%20%7C%20Linux-0078D4?style=flat-square">
  <img alt="PowerShell 5.1 or later, bash 3.2 or later" src="https://img.shields.io/badge/needs-PowerShell%205.1%2B%20%7C%20bash%203.2%2B-5391FE?style=flat-square">
  <img alt="No install" src="https://img.shields.io/badge/install-none-2dd4bf?style=flat-square">
  <img alt="Comes with a Claude Code skill" src="https://img.shields.io/badge/Claude%20Code-skill%20included-7c6cf0?style=flat-square">
  <img alt="MIT licence" src="https://img.shields.io/badge/license-MIT-a78bfa?style=flat-square">
</p>

<p align="center"><b>Started a Claude Code chat on your desktop? Carry on with it on your laptop.</b></p>

<p align="center">
  <a href="https://github.com/basem-yasser/claude-chat-sync/releases/latest/download/claude-chat-sync.zip"><img alt="Download claude-chat-sync.zip" src="https://img.shields.io/badge/%E2%AC%87%EF%B8%8F%20%20Download-claude--chat--sync.zip-2dd4bf?style=for-the-badge"></a>
  <br>
  <sub>One download for Windows, macOS and Linux. Inside: the tool and a <code>HOW TO USE.txt</code>.</sub>
</p>

---

Claude Code keeps every chat on the computer where it happened, in `~/.claude/projects`. On your other computer those conversations simply aren't there.

**claude-chat-sync** copies the chats you pick into your Google Drive, then brings them into Claude Code on your other computer. You resume them there like any other chat.

- 🎯 **You choose** which chats to share. Nothing else leaves your computer.
- 🖱️ **One double-click on Windows**, one command on Linux and macOS. No install, no admin rights.
- 🔀 **Mix systems freely.** Windows, macOS and Linux share the same Drive folder, so a chat started on one can carry on on another.
- 🔄 **Keeps chats current.** Continue a shared chat, and the next push updates it.
- 🛡️ **Never overwrites newer work.** The newer copy of a chat always wins.
- 👀 **See everything at a glance.** `status` shows every chat by name and whether it's up to date.
- 💬 **Or just ask Claude.** With the included skill, say *"push this chat"* in any Claude Code session.
- ☁️ **Any synced folder.** Google Drive by default; Dropbox, OneDrive or Nextcloud with one option.

## How it works

```mermaid
flowchart LR
    A["💻 Computer A<br/>Claude Code chats"] -- "push<br/>(the chats you pick)" --> D[("☁️ Google Drive<br/>My Drive/claude-chats")]
    D -- "pull<br/>(new and newer chats)" --> B["💻 Computer B<br/>Claude Code chats"]
```

Every Claude Code chat is one `.jsonl` file. **Push** copies the ones you pick to `My Drive/claude-chats/<project>/`, and your Drive uploads them. **Pull** copies them into the same project on the other computer.

Keep the tool itself **in your Drive** (extract the zip into `My Drive`), and both computers run the same copy with nothing more to set up. If you keep it somewhere else, each push puts a copy in `My Drive/claude-chats/_sync-tool` for your other computer, unless the copy there is a newer version: then it tells you to update.

<p align="center">
  <img src="assets/demo.svg" alt="A push on Windows: pick the project, see its chats, type 1,4; two chats are added and one already on Drive is updated" width="820">
</p>

## Just ask Claude

The zip comes with a **Claude Code skill**. Install it once per computer, and you never have to leave your chat to sync it:

<p align="center">
  <img src="assets/skill.svg" alt="In Claude Code the user types push this chat to my Drive; Claude runs status, pushes the chat, and shows which chats are up to date and which are newer on Drive" width="820">
</p>

Say *"push this chat"*, *"push my chats"* or *"is this chat synced?"*. Claude checks where every chat stands, pushes, and shows you the result. It asks you before it replaces a copy on Drive that was continued on your other computer. It never pulls for you: an open chat would keep writing to its old copy, so close your chats and use Pull.

**Install it** by copying the `skill/chat-sync` folder into `~/.claude/skills/` (do this after the [quick start](#quick-start-windows)):

```powershell
# Windows (PowerShell)
New-Item -ItemType Directory -Force "$env:USERPROFILE\.claude\skills" | Out-Null
Copy-Item -Recurse "G:\My Drive\claude-chat-sync\skill\chat-sync" "$env:USERPROFILE\.claude\skills\"
```

```bash
# Linux and macOS (use your Drive folder in place of ~/gdrive)
mkdir -p ~/.claude/skills && cp -R ~/gdrive/claude-chat-sync/skill/chat-sync ~/.claude/skills/
```

Start a new Claude Code session, and the skill is there.

## See where every chat stands

`status` lists every shared chat by its name, with its project, size, last message time and state. The top line shows the tool's version. It also lists the chats of the current project that you haven't shared yet. It changes nothing. On Windows, double-click **`Check chats.cmd`**; on Linux and macOS, run `bash claude-chats-sync.sh status`.

<p align="center">
  <img src="assets/status.svg" alt="The status view: chats grouped by project, each marked up to date, newer here, newer on Drive, continued on both computers, only on Drive or not shared yet, with totals at the bottom" width="820">
</p>

| Mark | State | What to do |
|:-:|---|---|
| ● | Up to date | Nothing |
| ▲ | Newer here | Push |
| ▼ | Newer on Drive | Pull |
| × | Continued on both computers | Pick which copy to keep (see [Troubleshooting](#troubleshooting)) |
| ○ | Only on Drive | Pull, if you want it on this computer |
| + | Not shared yet | Push and pick it, or ask Claude to push it |

## Quick start: Windows

**You need:** Windows 10 or 11, Claude Code, and **[Google Drive for desktop](https://www.google.com/drive/download/)** signed in to the same Google account on both computers. During Drive's setup, skip the step that offers to sync folders from your computer: this tool doesn't need any.

1. **Get the tool, into your Drive.** Download **[claude-chat-sync.zip](https://github.com/basem-yasser/claude-chat-sync/releases/latest/download/claude-chat-sync.zip)**, right-click it → **Extract All…** → **Browse** → choose **`G:\My Drive`** → **Extract**. You now have `G:\My Drive\claude-chat-sync`, and Google Drive puts it on your other computer too. If Windows later says "Windows protected your PC", click **More info → Run anyway**.
2. **Push.** Open `G:\My Drive\claude-chat-sync` and double-click **`Push chats to Drive.cmd`**. The first time, pick the project and type the numbers of the chats to share, like `1,3` or `2-4`. After that, Push updates every chat you've shared and shows which ones changed; press **Enter** to finish, or type **y** to share a new chat. Wait until the Google Drive icon in the taskbar says everything is synced.
3. **Pull on the other computer.** Open **`G:\My Drive\claude-chat-sync`** there and double-click **`Pull chats from Drive.cmd`**. It brings **every** shared project, with no questions for projects that computer already has. For a project that's new there, it asks once where to put it: type the folder, press **Enter** to skip it this time, or type **n** to never be asked about it.
4. **Open them.** In VS Code, press `Ctrl+Shift+P` and run **Developer: Reload Window**; the chats are in **Past Conversations**. In a terminal, `claude --resume` lists them.

## Quick start: Linux and macOS

**You need:** bash (already there), Claude Code, and your Google Drive as a folder on disk:

| System | How to get a Drive folder | Found automatically? |
|---|---|---|
| **macOS** | Install [Google Drive for desktop](https://www.google.com/drive/download/) | Yes (`~/Library/CloudStorage/GoogleDrive-…/My Drive`) |
| **Linux** | Google has no Drive app for Linux. Use [rclone](https://rclone.org/drive/) (free): run `rclone config` once to add your Drive as `gdrive`, then mount it with the commands below | Yes, if mounted at `~/gdrive` |
| **Linux** | Or [Insync](https://www.insynchq.com/) (paid) | Yes (`~/Insync/…`) |
| **Any** | Any other folder that syncs, such as Dropbox or Nextcloud | Asked once, then remembered |

```bash
# Linux with rclone: mount your Drive at ~/gdrive (once per login)
mkdir -p ~/gdrive
rclone mount gdrive: ~/gdrive --vfs-cache-mode writes --daemon
```

Then put the tool into your Drive and run it from there. On a Mac, double-click the zip and drag the `claude-chat-sync` folder into **Google Drive → My Drive** in the Finder sidebar. On Linux:

```bash
curl -fsSLO https://github.com/basem-yasser/claude-chat-sync/releases/latest/download/claude-chat-sync.zip
unzip claude-chat-sync.zip -d ~/gdrive && cd ~/gdrive/claude-chat-sync

bash claude-chats-sync.sh push     # updates shared chats; type y to share a new one
bash claude-chats-sync.sh pull     # on the other computer
```

Then run `claude --resume` in the project folder, or reload VS Code, to see the chats.

## Everyday use

| You want to | Do this |
|---|---|
| Send what you did today | Push. Every shared chat you continued is updated, no questions asked |
| Share another chat | Push, type **y**, then pick the project and the chat |
| Get the latest on the other computer | Pull there. Every shared project comes along; new ones ask where to go |
| See what's up to date | Status (`Check chats.cmd`), or ask Claude *"is this chat synced?"* |
| Send the chat you're in | Ask Claude *"push this chat"*, with the [skill](#just-ask-claude) installed |

> [!IMPORTANT]
> **Don't continue the same chat on two computers at the same time.** Finish on one, push, let Drive sync, then pull on the other. Two copies that both grew can't be merged. If it happens anyway, Push and Pull both spot it, show both copies and ask which to keep: Pull keeps the Drive copy, Push keeps this computer's. The copy you don't keep is backed up first, so nothing is lost.

### What gets copied

| Chat is… | Push | Pull |
|---|---|---|
| Only on this side | Added if you pick it | Added |
| The same on both sides | Skipped | Skipped |
| Newer on this computer | Drive copy updated | Kept; you're told to push it |
| Newer on Drive | Skipped; you're told to pull first | Updated |
| Continued on both computers | You're asked. Yes: the Drive copy is backed up to `~/.claude/chat-sync-backups`, then replaced by this computer's copy. No: skipped | You're asked. Yes: this computer's copy is backed up to `~/.claude/chat-sync-backups`, then replaced by the Drive copy. No: kept as it is |

A chat file only ever grows. So the tool compares what's inside the two copies: if one is the start of the other, the longer one is newer; if neither is, the chat was continued on both computers.

## Command line

The double-click files and the menus run the same scripts, which you can also call yourself:

```powershell
# Windows (PowerShell)
.\claude-chats-sync.ps1 push                                # like double-clicking
.\claude-chats-sync.ps1 pull -Project C:\code\my-app        # skip the project menu
.\claude-chats-sync.ps1 push -Project . -Pick "1,3"         # no questions at all
.\claude-chats-sync.ps1 push -DriveRoot "$env:USERPROFILE\Dropbox"   # use Dropbox instead
.\claude-chats-sync.ps1 status                              # where every chat stands
.\claude-chats-sync.ps1 push -Chat 6082360f                 # just this chat, no questions
.\claude-chats-sync.ps1 push -All                           # every shared chat, no questions
```

```bash
# Linux and macOS (bash)
bash claude-chats-sync.sh push
bash claude-chats-sync.sh pull --project ~/code/my-app
bash claude-chats-sync.sh push --project . --pick "1,3"
bash claude-chats-sync.sh push --drive ~/Dropbox
bash claude-chats-sync.sh status
bash claude-chats-sync.sh push --chat 6082360f
bash claude-chats-sync.sh push --all
```

| Windows | Linux / macOS | What it does |
|---|---|---|
| `push` / `pull` | `push` / `pull` | Send chats to Drive, or bring them from Drive. Asked for if left out. |
| `status` | `status` | Show every shared chat and whether it's up to date, plus this project's chats not shared yet. Changes nothing. |
| `-Chat` | `--chat` | Push only: just one chat, with no questions. Give its id or the start of it (status shows the first 8 characters), or `current` for the Claude Code session the command runs in. |
| `-All` | `--all` | Push only: update every shared chat, with no questions. |
| `-UseLaptop` | `--use-laptop` | Push only: when a chat was continued on both computers, replace the Drive copy without asking. The Drive copy is still backed up first. |
| `-Project` | `--project` | Work on this project's chats only. If left out, the current folder is used when Claude Code has chats for it; otherwise push updates all your shared chats and pull brings every shared project. |
| `-DriveRoot` | `--drive` | The synced folder to use. Found on its own where possible, and remembered in `~/.claude/chat-sync-drive.txt`. |
| `-Pick` | `--pick` | Push only: chat numbers to add, like `1,3` or `2-4`, or `none`. |
| `-UseDrive` | `--use-drive` | Pull only: when a chat was continued on both computers, take the Drive copy without asking. This computer's copy is still backed up first. |

On Windows, if PowerShell says running scripts is disabled, use the `.cmd` files, or run `powershell -ExecutionPolicy Bypass -File .\claude-chats-sync.ps1 push`. Either way the bypass applies to this one run only.

## Where things live

| What | Where |
|---|---|
| Claude Code's chats | `~/.claude/projects/<project path with every / \ : turned into ->/<chat id>.jsonl` (on Windows `~` is `%USERPROFILE%`) |
| Shared chats | `My Drive/claude-chats/<project folder name>/` |
| The tool, for your other computer | `My Drive/claude-chats/_sync-tool/` |
| Which Drive folder to use | `~/.claude/chat-sync-drive.txt` |
| Projects Pull never asks about (you answered **n**) | `~/.claude/chat-sync-skip.txt`, one name per line; delete a line to be asked again |
| The Claude Code skill | `~/.claude/skills/chat-sync/SKILL.md` once installed. Each push also keeps a copy in `My Drive/claude-chats/_sync-tool/skill/` |
| Backups of a copy that wasn't kept | `~/.claude/chat-sync-backups/<date>/` |

Projects are matched by **folder name**, so `C:\code\my-app` on Windows and `~/work/my-app` on Linux share their chats. The other side of that: two different projects with the same folder name would share too.

If you set `CLAUDE_CONFIG_DIR` to move Claude Code's folder, the tool follows it.

## Privacy and safety

- **Chats hold everything from a session:** your messages, Claude's replies, the contents of files it read, command output, and sometimes passwords or API keys. The tool puts them only in **your own** Drive, as private files.
- **Never commit chat files to a git repository** or share your `claude-chats` folder. This repo's `.gitignore` blocks `*.jsonl` as a safety net.
- The tool **only copies files**. It never deletes a chat and never touches your Claude login or settings.
- Two small scripts with no dependencies. Read them before you run them: [`claude-chats-sync.ps1`](claude-chats-sync.ps1) for Windows, [`claude-chats-sync.sh`](claude-chats-sync.sh) for Linux and macOS.
- The skill is one text file of instructions, [`skill/chat-sync/SKILL.md`](skill/chat-sync/SKILL.md). It tells Claude to use only the tool's `status` and `push`, to ask you before replacing a copy on Drive, and never to put chats anywhere but your Drive.

## Troubleshooting

<details>
<summary><b>"Google Drive folder not found"</b></summary>

Install Google Drive for desktop (Windows, macOS) or mount your Drive with rclone (Linux), or type the path of any synced folder when asked. The path is remembered; to change it later, delete `~/.claude/chat-sync-drive.txt`.
</details>

<details>
<summary><b>The chats don't show up</b></summary>

In VS Code, reload the window (`Ctrl+Shift+P` → **Developer: Reload Window**) and check that the same project folder is open that you picked in the menu. In a terminal, run `claude --resume` from inside that project folder.
</details>

<details>
<summary><b>"Drive copy is newer - pull first"</b></summary>

That chat was continued on your other computer. Pull first to get that version, then push.
</details>

<details>
<summary><b>"Continued on both computers"</b></summary>

You kept talking in the same chat on both computers without pulling in between, so there are now two different versions, and only one can be kept. Close that chat in Claude Code, then:

- **To keep the Drive version** (the other computer's): run **Pull** and answer **y**. This computer's version is saved first in `~/.claude/chat-sync-backups/<date>/`.
- **To keep this computer's version:** run **Push** and answer **y**. The Drive version is saved first in `~/.claude/chat-sync-backups/<date>/`, and the other computer gets yours when it pulls and answers **y**.

Either way, the version you don't keep is still in the backup folder. Answer **n** to leave both as they are for now.
</details>

<details>
<summary><b>Linux: the pull doesn't see what I pushed</b></summary>

Check that rclone is still mounted (`ls ~/gdrive`), and give it a minute: an rclone mount checks Google for changes about once a minute. Remounting picks them up at once.
</details>

<details>
<summary><b>Windows warns about the files when I open them</b></summary>

Windows marks files downloaded from the internet. If you see "Windows protected your PC", click **More info → Run anyway**. To stop the warnings for good, right-click the zip **before extracting** → **Properties** → tick **Unblock** → **OK**, then extract it again.
</details>

<details>
<summary><b>I pulled chats into the wrong project</b></summary>

They're plain files. Delete them from `~/.claude/projects/<that project's folder>`.
</details>

## Limits

- It copies whole chats; it doesn't merge two copies that were continued separately. It asks which one to keep, and backs up the other.
- It moves the conversation, not your setup: skills, plugins and settings stay on each computer.
- Tested on Windows 11 and Ubuntu, including chats going between the two. The macOS path uses the same script and only standard tools, but hasn't been tried on a real Mac yet: reports are welcome.

## Disclaimer

This is an unofficial community tool. It is not made, endorsed or supported by Anthropic. Claude and Claude Code are trademarks of Anthropic, PBC. Google Drive is a trademark of Google LLC.

## License

[MIT](LICENSE)
