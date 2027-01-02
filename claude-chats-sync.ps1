<#
  claude-chat-sync: move Claude Code chats between Windows PCs through Google Drive.
  https://github.com/basem-yasser/claude-chat-sync  (MIT licence; unofficial, not made by Anthropic)

  push : pick chats on this PC and copy them to Google Drive.
         Chats already on Drive are updated automatically if you continued them here.
  pull : copy the chats on Google Drive onto this laptop (new ones, and newer copies).

  Drive layout:  <My Drive>\claude-chats\<project name>\<chat id>.jsonl
  The sync tool itself is also copied to  <My Drive>\claude-chats\_sync-tool  on every push,
  so the other laptop can run "pull" straight from Google Drive.

  status : show every shared chat and whether it is up to date. Changes nothing.
  auto   : turn automatic sync on or off: Claude Code sends each shared chat to Drive after every reply.
  delete : pick chats to delete from Drive, this laptop or both, biggest first.

  Usage:  claude-chats-sync.ps1 push|pull|status|delete [-Project <project folder>] [-DriveRoot <My Drive folder>]
          claude-chats-sync.ps1 push -Chat current|<chat id>     (one chat, no questions)
          claude-chats-sync.ps1 push -All                        (every shared chat, no questions)
          claude-chats-sync.ps1 auto on|off|status
          claude-chats-sync.ps1 delete -Chat <chat id> -From drive|here|both [-Yes]
#>
param(
    [Parameter(Position = 0)][string]$Action,
    [Parameter(Position = 1)][string]$Mode,   # auto: on, off or status
    [string]$Project,      # the code folder, e.g. C:\code\my-app
    [string]$DriveRoot,    # the Google Drive "My Drive" folder (any synced folder works: OneDrive, Dropbox...)
    [string]$Pick,         # push only: chat numbers to add, e.g. "1,3" or "2-4"; "none" to add nothing
    [switch]$UseDrive,     # pull only: when a chat was continued on both computers, take the Drive copy without asking
    [string]$Chat,         # push: one chat: "current" (the Claude Code session this runs in) or an id, or its start. delete: ids
    [switch]$All,          # push only: update every shared chat and stop
    [switch]$UseLaptop,    # push only: when a chat was continued on both computers, replace the Drive copy without asking
    [string]$From,         # delete only: drive, here or both
    [switch]$Yes           # delete only: don't ask. Chats whose messages would be lost are still not deleted
)

$ErrorActionPreference = 'Stop'
$ClaudeHome     = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
$ClaudeProjects = Join-Path $ClaudeHome 'projects'
$ConfigFile     = Join-Path $ClaudeHome 'chat-sync-drive.txt'
$SkipFile       = Join-Path $ClaudeHome 'chat-sync-skip.txt'   # Drive projects pull should never ask about
$DeletedFile    = Join-Path $ClaudeHome 'chat-sync-deleted.txt'   # chats deleted from this laptop but kept on Drive: pull leaves them there
$AutoDir        = Join-Path $ClaudeHome 'skills\chat-sync-auto'   # automatic sync: the plugin, with its own copy of this tool
$AutoState      = Join-Path $ClaudeHome 'chat-sync-auto'          # automatic sync: its log, and what it remembers about each chat
$NoQuestions    = [bool]($Chat -or $All)                        # for scripts and Claude Code: never wait for an answer
$ToolVersion    = '1.9'   # the release. Raise it with every change, here and in the .sh: push won't put an older tool over a newer one

# ---------- helpers ----------

function Read-Answer([string]$Question) {
    return "$(Read-Host $Question)".Trim()   # text, also when there is no one to answer
}

function ConvertTo-ClaudeFolderName([string]$Path) {
    # Claude Code names a project's chat folder after its path: every non letter/digit becomes '-'
    return ($Path.TrimEnd('\', '/')) -replace '[^A-Za-z0-9]', '-'
}

function ConvertFrom-JsonText([string]$Value) {
    # The text inside a JSON string, with its escapes (\" \n \u00e9 ...) undone.
    try { return [string](('{"t":"' + $Value + '"}') | ConvertFrom-Json).t } catch { return $Value }
}

function Get-ChatInfo([string]$Path) {
    # Title: the chat's name as Claude Code shows it (yours if you renamed it, else the one it made),
    # or the first message for a chat that has no name yet.
    $cwd = $null; $text = $null; $custom = $null; $ai = $null
    foreach ($line in (Get-Content -LiteralPath $Path -TotalCount 300 -Encoding UTF8)) {
        if (-not $line) { continue }
        if ($line.Contains('"type":"custom-title"') -or $line.Contains('"type":"ai-title"')) {
            try { $o = $line | ConvertFrom-Json } catch { continue }
            if ($o.customTitle) { $custom = [string]$o.customTitle }
            if ($o.aiTitle) { $ai = [string]$o.aiTitle }
            continue
        }
        if ($cwd -and $text) { if ($ai) { break } else { continue } }
        try { $o = $line | ConvertFrom-Json } catch { continue }
        if (-not $cwd -and $o.cwd) { $cwd = [string]$o.cwd }
        if (-not $text -and $o.type -eq 'user' -and $o.message -and -not $o.isMeta) {
            $c = $o.message.content
            if ($c -is [string]) { $t = $c }
            else { $t = ($c | Where-Object { $_.type -eq 'text' -and $_.text -notmatch '^\s*<' } | Select-Object -First 1).text }
            if ($t -and $t -notmatch '^\s*<') { $text = $t }
        }
    }
    # Claude Code writes the name again every few messages, so the end of the file has the latest one.
    $tail = Read-FileEnd $Path 65536
    foreach ($m in [regex]::Matches($tail, '"customTitle":"((?:[^"\\]|\\.)+)"')) { $custom = ConvertFrom-JsonText $m.Groups[1].Value }
    foreach ($m in [regex]::Matches($tail, '"aiTitle":"((?:[^"\\]|\\.)+)"')) { $ai = ConvertFrom-JsonText $m.Groups[1].Value }
    if ($custom) { $text = $custom } elseif ($ai) { $text = $ai }
    if ($text) { $text = ($text -replace '\s+', ' ').Trim() } else { $text = '(no message)' }
    if ($text.Length -gt 60) { $text = $text.Substring(0, 57) + '...' }
    return [pscustomobject]@{ Cwd = $cwd; Title = $text }
}

function Get-ProjectPathFromChats([string]$Dir) {
    # The project path a chat folder belongs to, read from its chats. Foreign = only chats from another computer.
    $first = $null
    $want = Split-Path -Leaf $Dir
    $files = Get-ChildItem -LiteralPath $Dir -Filter *.jsonl -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 10
    foreach ($f in $files) {
        $c = (Get-ChatInfo $f.FullName).Cwd
        if (-not $c) { continue }
        if (-not $first) { $first = $c }
        # Chats pulled from another computer carry that computer's path: prefer one made here.
        if ((ConvertTo-ClaudeFolderName $c) -ieq $want) { return [pscustomobject]@{ Path = $c; Foreign = $false } }
    }
    return [pscustomobject]@{ Path = $first; Foreign = [bool]$first }
}

function Get-PathLeaf([string]$Path) {
    # Works for Windows and Linux/macOS paths alike.
    return @($Path -split '[\\/]' | Where-Object { $_ })[-1]
}

function New-LocalProject([string]$ProjectPath) {
    # Resolve against PowerShell's current folder (not .NET's), so "-Project ." works.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProjectPath)
    $name = ConvertTo-ClaudeFolderName $full
    $existing = Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ieq $name } | Select-Object -First 1
    if ($existing) { $dir = $existing.FullName }
    else {
        $dir = Join-Path $ClaudeProjects $name
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return [pscustomobject]@{ Dir = $dir; Label = (Get-PathLeaf $full); Path = $full }
}

function Resolve-LocalProject {
    if ($Project) { return New-LocalProject $Project }

    # Run from inside the project folder? Use it.
    $hereName = ConvertTo-ClaudeFolderName (Get-Location).Path
    if (Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $hereName }) {
        return New-LocalProject (Get-Location).Path
    }

    # Otherwise ask.
    $dirs = @(Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    Write-Host ''
    Write-Host 'Which project?' -ForegroundColor Cyan
    $rows = @()
    $n = 0
    foreach ($d in $dirs) {
        $count = @(Get-ChildItem -LiteralPath $d.FullName -Filter *.jsonl -File -ErrorAction SilentlyContinue).Count
        if ($count -eq 0) { continue }
        $n++
        $pp = Get-ProjectPathFromChats $d.FullName
        $p = $pp.Path
        if (-not $p) { $p = $d.Name }
        $note = ''; if ($pp.Foreign) { $note = ', from another computer' }
        $rows += [pscustomobject]@{ N = $n; Path = $p; Dir = $d.FullName }
        Write-Host ('  {0,2}) {1}   ({2} chats{3})' -f $n, $p, $count, $note)
    }
    Write-Host '   0) Type a project folder path (e.g. a project that has no chats on this laptop yet)'
    $ans = Read-Answer 'Number'
    if ($ans -eq '0') {
        $p = (Read-Answer 'Project folder path').Trim('"')
        return New-LocalProject $p
    }
    $row = $rows | Where-Object { [string]$_.N -eq $ans } | Select-Object -First 1
    if (-not $row) { throw "No project number $ans." }
    # Use the folder that was listed, not one rebuilt from the path (the path may come from another computer).
    return [pscustomobject]@{ Dir = $row.Dir; Label = (Get-PathLeaf $row.Path); Path = $row.Path }
}

function Find-DriveRoot {
    # The Drive folder: given, remembered, or in one of the usual places. $null if none of those is there. Never asks.
    if ($DriveRoot) { if (Test-Path -LiteralPath $DriveRoot) { return $DriveRoot } else { return $null } }
    if (Test-Path -LiteralPath $ConfigFile) {
        $saved = (Get-Content -LiteralPath $ConfigFile -Raw).Trim()
        if ($saved -and (Test-Path -LiteralPath $saved)) { return $saved }
    }
    $cands = @()
    foreach ($d in (Get-PSDrive -PSProvider FileSystem)) { $cands += (Join-Path $d.Root 'My Drive') }
    $cands += (Join-Path $env:USERPROFILE 'My Drive')
    $cands += (Join-Path $env:USERPROFILE 'Google Drive\My Drive')
    $cands += (Join-Path $env:USERPROFILE 'Google Drive')
    return ($cands | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}

function Resolve-DriveRoot {
    # The same, but asks when it isn't found, and remembers the answer.
    $found = Find-DriveRoot
    if ($DriveRoot) { if ($found) { return $found } else { throw "Folder not found: $DriveRoot" } }
    if ($found -and (Test-Path -LiteralPath $ConfigFile) -and (Get-Content -LiteralPath $ConfigFile -Raw).Trim() -eq $found) { return $found }
    if (-not $found) {
        Write-Host ''
        Write-Host 'Google Drive folder not found. Install "Google Drive for desktop" and sign in,' -ForegroundColor Yellow
        Write-Host 'or paste the path of your Drive folder (the one called "My Drive").' -ForegroundColor Yellow
        $found = (Read-Answer 'My Drive folder').Trim('"')
        if (-not $found -or -not (Test-Path -LiteralPath $found)) { throw "Folder not found: $found" }
    }
    Set-Content -LiteralPath $ConfigFile -Value $found
    Write-Host "Using Google Drive folder: $found" -ForegroundColor DarkGray
    return $found
}

function Read-FileEnd([string]$Path, [int]$Count) {
    # The last $Count bytes as text. Shared read, so a chat that is open in Claude Code can still be read.
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $n = [int][Math]::Min([long]$Count, $fs.Length)
        [void]$fs.Seek(-$n, [IO.SeekOrigin]::End)
        $buf = New-Object byte[] $n
        $read = 0
        while ($read -lt $n) {
            $r = $fs.Read($buf, $read, $n - $read)
            if ($r -le 0) { break }
            $read += $r
        }
        return [Text.Encoding]::UTF8.GetString($buf, 0, $read)
    } finally { $fs.Dispose() }
}

function Test-IsMessage([string]$Line) {
    # A message from you or Claude; not the ones Claude Code adds by itself when it reopens an interrupted chat.
    return $Line -cmatch '"type":"(user|assistant)"' -and -not $Line.Contains('"isMeta":true') -and -not $Line.Contains('"model":"<synthetic>"')
}

function Get-LastMessageTime([string]$Path) {
    # When the last message in a chat was sent, or $null if that can't be read. The file's own time
    # doesn't tell: just opening a chat in Claude Code changes it.
    $size = (Get-Item -LiteralPath $Path).Length
    foreach ($count in 256KB, 4MB, 64MB) {   # from the end of the file; further back only when needed
        $lines = (Read-FileEnd $Path $count).Split([char]10)
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            if (-not (Test-IsMessage $lines[$i])) { continue }
            $times = [regex]::Matches($lines[$i], '"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)[.\d]*Z"')
            if ($times.Count -eq 0) { continue }
            # What a tool was given comes before the message's own time, and what it returned comes after.
            $n = if ($lines[$i].Contains('"type":"assistant"')) { $times.Count - 1 } else { 0 }
            return [DateTimeOffset]::Parse($times[$n].Groups[1].Value + 'Z', [Globalization.CultureInfo]::InvariantCulture).LocalDateTime
        }
        if ($count -ge $size) { break }
    }
    return $null
}

function Get-ChatTime([System.IO.FileInfo]$File) {
    # For lists: when the last message was sent, or the file's own time if that can't be read.
    $t = Get-LastMessageTime $File.FullName
    if ($t) { return $t }
    return $File.LastWriteTime
}

function Format-LastMessage([System.IO.FileInfo]$File) {
    $t = Get-LastMessageTime $File.FullName
    if ($t) { return 'last message {0:dd MMM HH:mm}' -f $t }
    return 'last changed {0:dd MMM HH:mm}' -f $File.LastWriteTime
}

# What Claude Code writes in a chat for itself (user and assistant too, when Test-IsMessage says it isn't a real message).
# Any other kind of line counts as part of the conversation.
$OwnLines = '"type":"(session-owner|api-request|api-request-route|api-request-shape|api-request-blob|call-started|tools-used|derived-from|data-flow-records|atis-latch|cost-state|last-prompt|ai-title|custom-title|agent-name|mode|permission-mode|queue-operation|attachment|system|file-history-snapshot|file-history-delta|frame-link|pr-link|bridge-session|artifact-comment-monitor|artifact-autoreact-ledger|user|assistant)"'

function Open-Shared([string]$Path) {
    # Shared read, so a chat that is open in Claude Code can still be read.
    return [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
}

function Read-Block([IO.FileStream]$Stream, [byte[]]$Buffer, [int]$Count) {
    # Fills the buffer up to $Count bytes; returns how many there were.
    $read = 0
    while ($read -lt $Count) {
        $r = $Stream.Read($Buffer, $read, $Count - $read)
        if ($r -le 0) { break }
        $read += $r
    }
    return $read
}

function Get-CommonLength([string]$A, [string]$B) {
    # How many bytes two files have in common from the start. In blocks, so a big chat doesn't fill the memory,
    # and as text with one character per byte, which .NET compares far faster than byte arrays.
    $latin = [Text.Encoding]::GetEncoding(28591)
    $fa = Open-Shared $A
    try {
        $fb = Open-Shared $B
        try {
            $ba = New-Object byte[] 1MB; $bb = New-Object byte[] 1MB
            [long]$pos = 0
            while ($true) {
                $n = [Math]::Min((Read-Block $fa $ba 1MB), (Read-Block $fb $bb 1MB))
                if ($n -eq 0) { return $pos }
                $ta = $latin.GetString($ba, 0, $n); $tb = $latin.GetString($bb, 0, $n)
                if (-not [string]::Equals($ta, $tb)) {
                    $lo = 0; $hi = $n
                    while ($lo -lt $hi) {
                        $mid = ($lo + $hi) -shr 1
                        if ([string]::CompareOrdinal($ta, $lo, $tb, $lo, $mid - $lo + 1) -eq 0) { $lo = $mid + 1 } else { $hi = $mid }
                    }
                    return $pos + $lo
                }
                $pos += $n
                if ($n -lt 1MB) { return $pos }
            }
        } finally { $fb.Dispose() }
    } finally { $fa.Dispose() }
}

function Test-HasMessages([string]$Path, [long]$From) {
    # Whether the chat has part of the conversation after byte $From (from the start of the line that byte is in).
    $fs = Open-Shared $Path
    try {
        $buf = New-Object byte[] 64KB
        $start = $From
        while ($start -gt 0) {
            $n = [int][Math]::Min(64KB, $start)
            [void]$fs.Seek($start - $n, [IO.SeekOrigin]::Begin)
            $n = Read-Block $fs $buf $n
            $nl = [Array]::LastIndexOf($buf, [byte]10, $n - 1, $n)
            if ($nl -ge 0) { $start = $start - $n + $nl + 1; break }
            $start -= $n
        }
        [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
        $reader = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        while ($null -ne ($line = $reader.ReadLine())) {
            if (-not $line.Trim()) { continue }
            if ((Test-IsMessage $line) -or $line -cnotmatch $OwnLines) { return $true }
        }
        return $false
    } finally { $fs.Dispose() }
}

function Compare-Chat([string]$From, [string]$To) {
    # Compares what is inside the two copies, not file times (an open chat keeps getting a new time).
    # A chat file only grows, so the copy with more conversation after the part they share is ahead.
    #   missing  = not at destination        same  = the same conversation
    #   newer    = From is ahead             older = To is ahead
    #   diverged = continued on both computers since they last matched
    # Claude Code also adds lines of its own, like costs, just by opening or closing a chat: those alone don't count.
    # Starts = To is exactly the start of From, and was Size bytes long.
    if (-not (Test-Path -LiteralPath $To)) { return [pscustomobject]@{ State = 'missing'; Starts = $false; Size = 0 } }
    $a = (Get-Item -LiteralPath $From).Length; $b = (Get-Item -LiteralPath $To).Length
    $common = Get-CommonLength $From $To
    $moreA = $common -lt $a -and (Test-HasMessages $From $common)
    $moreB = $common -lt $b -and (Test-HasMessages $To $common)
    if ($moreA -and $moreB) { $state = 'diverged' }
    elseif ($moreA) { $state = 'newer' }
    elseif ($moreB) { $state = 'older' }
    elseif ($a -eq $common -and $b -eq $common) { $state = 'same' }
    elseif ((Get-ChatInfo $From).Title -ceq (Get-ChatInfo $To).Title) { $state = 'same' }
    elseif ($a -ge $b) { $state = 'newer' } else { $state = 'older' }   # only the chat's name changed
    return [pscustomobject]@{ State = $state; Starts = ($common -ge $b); Size = $b }
}

function Get-SyncState([string]$From, [string]$To) { return (Compare-Chat $From $To).State }

function Save-ChatBackup([string]$Id, [string]$Dir, [string]$Label) {
    # Keeps a copy outside the projects folder, so it doesn't show up as a second chat.
    $dest = Join-Path $ClaudeHome ('chat-sync-backups\{0}\{1}' -f (Get-Date -Format 'yyyy-MM-dd_HHmmss'), $Label)
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Chat $Id $Dir $dest
    return $dest
}

function Copy-Chat([string]$Id, [string]$FromDir, [string]$ToDir) {
    Copy-Item -LiteralPath (Join-Path $FromDir "$Id.jsonl") -Destination $ToDir -Force
    # A chat can have a folder with the same id (sub-agent chats, large tool outputs).
    $sub = Join-Path $FromDir $Id
    if (Test-Path -LiteralPath $sub -PathType Container) {
        $dest = Join-Path $ToDir $Id
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        Copy-Item -Path (Join-Path $sub '*') -Destination $dest -Recurse -Force
    }
}

function ConvertFrom-Pick([string]$Text, [int]$Max) {
    $nums = @()
    foreach ($part in ($Text -split '[,\s]+')) {
        if (-not $part) { continue }
        if ($part -match '^(\d+)-(\d+)$') { $nums += [int]$Matches[1]..[int]$Matches[2] }
        elseif ($part -match '^\d+$') { $nums += [int]$part }
        else { throw "Not a number: $part" }
    }
    $bad = $nums | Where-Object { $_ -lt 1 -or $_ -gt $Max }
    if ($bad) { throw "No chat number $($bad -join ', ')." }
    return ($nums | Select-Object -Unique)
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ($Bytes / 1KB)
}

# ---------- push ----------

function Test-InsideProject {
    # True when run from a project folder that has Claude Code chats.
    $hereName = ConvertTo-ClaudeFolderName (Get-Location).Path
    return [bool](Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $hereName })
}

function Get-LocalChatIndex {
    # chat id -> chat file, across every project on this computer. If a chat is in two places: the copy with the
    # newest message (not the newest file: just opening a chat changes that), then the longer one.
    $index = @{}
    foreach ($d in (Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue)) {
        foreach ($f in (Get-ChildItem -LiteralPath $d.FullName -Filter *.jsonl -File -ErrorAction SilentlyContinue)) {
            $old = $index[$f.BaseName]
            if ($old) {
                $t = Get-ChatTime $f; $oldTime = Get-ChatTime $old
                if ($t -lt $oldTime -or ($t -eq $oldTime -and $f.Length -le $old.Length)) { continue }
            }
            $index[$f.BaseName] = $f
        }
    }
    return $index
}

function Send-DivergedChat([string]$Id, [string]$LocalDir, [string]$DriveDir, [string]$Title) {
    # The chat was continued on both computers: offer to replace Drive's copy with this laptop's.
    # Returns where Drive's copy was backed up, or $null when the answer is no.
    $name = Split-Path -Leaf $DriveDir
    $df = Get-Item -LiteralPath (Join-Path $DriveDir "$Id.jsonl")
    $lf = Get-Item -LiteralPath (Join-Path $LocalDir "$Id.jsonl")
    Write-Host ''
    Write-Host "'$Title' ($name) was continued on both computers. Only one copy can be kept:" -ForegroundColor Yellow
    Write-Host ('    Drive:        {0,8}, {1}' -f (Format-Size $df.Length), (Format-LastMessage $df))
    Write-Host ('    This laptop:  {0,8}, {1}' -f (Format-Size $lf.Length), (Format-LastMessage $lf))
    if ($UseLaptop) { $ans = 'y' }
    elseif ($NoQuestions) {
        Write-Host '  Not sent. To replace the Drive copy with this one (Drive''s copy is backed up first),' -ForegroundColor Yellow
        Write-Host '  push again with -UseLaptop.' -ForegroundColor Yellow
        $ans = ''
    }
    else { $ans = Read-Answer "  Replace the Drive copy with this laptop's? Drive's copy is backed up first. (y/N)" }
    if ($ans -notmatch '^(y|yes)$') { return $null }
    $bk = Save-ChatBackup $Id $DriveDir "$name-drive-copy"
    Copy-Chat $Id $LocalDir $DriveDir
    return $bk
}

function Update-SharedChats([string]$DriveChats) {
    # Sends every chat already on Drive that was continued on this computer. Returns $false if nothing is shared yet.
    $driveFiles = @(Get-ChildItem -LiteralPath $DriveChats -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '_sync-tool' } | Sort-Object Name |
        ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter *.jsonl -File | Sort-Object LastWriteTime -Descending })
    if ($driveFiles.Count -eq 0) { return $false }

    # Show only what changed: chats updated now, and chats to pull first. Up-to-date ones stay quiet.
    $index = Get-LocalChatIndex
    $updated = @(); $pullFirst = @()
    foreach ($df in $driveFiles) {
        $lf = $index[$df.BaseName]
        if (-not $lf) { continue }   # only on the other computer
        $state = Get-SyncState $lf.FullName $df.FullName
        $title = (Get-ChatInfo $lf.FullName).Title
        $line = '  {0,-16} {1}' -f (Split-Path -Leaf $df.DirectoryName), $title
        if ($state -eq 'newer') { Copy-Chat $df.BaseName $lf.DirectoryName $df.DirectoryName; $updated += $line }
        elseif ($state -eq 'older') { $pullFirst += $line }
        elseif ($state -eq 'diverged') {
            $bk = Send-DivergedChat $df.BaseName $lf.DirectoryName $df.DirectoryName $title
            if ($bk) { $updated += ($line + "   (Drive's old copy saved in $bk)") }
            else { $pullFirst += ($line + '   (continued on both computers)') }
        }
    }
    Write-Host ''
    if ($updated) {
        Write-Host 'Updated on Drive:' -ForegroundColor Green
        $updated | ForEach-Object { Write-Host $_ -ForegroundColor Green }
    } else {
        Write-Host 'Nothing changed since your last push.'
    }
    if ($pullFirst) {
        Write-Host ''
        Write-Host 'Newer on Drive - pull these first:' -ForegroundColor Yellow
        $pullFirst | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    }
    return $true
}

function Get-ToolVersion([string]$Dir) {
    # The version of the tool in a folder (the higher of its two scripts). 0.0 if none, or from before v1.7, which had no number.
    $best = [version]'0.0'
    foreach ($name in 'claude-chats-sync.ps1', 'claude-chats-sync.sh') {
        $f = Join-Path $Dir $name
        if (-not (Test-Path -LiteralPath $f)) { continue }
        foreach ($line in (Get-Content -LiteralPath $f -TotalCount 100)) {
            if ($line -match '^\$?TOOL_?VERSION\s*=\s*[''"](\d+(\.\d+)+)[''"]' -and [version]$Matches[1] -gt $best) { $best = [version]$Matches[1] }
        }
    }
    return $best
}

function Copy-ToolToDrive([string]$DriveChats) {
    # Keep a copy of this tool on Drive so the other computer can run it from there.
    # Not needed when it already runs from inside the Drive (e.g. My Drive\claude-chat-sync).
    if (-not $PSScriptRoot) { return }
    $here = (Resolve-Path $PSScriptRoot).Path.TrimEnd('\') + '\'
    $driveRoot = (Split-Path $DriveChats -Parent).TrimEnd('\') + '\'
    if ($here.StartsWith($driveRoot, [StringComparison]::OrdinalIgnoreCase)) { return }
    $toolDir = Join-Path $DriveChats '_sync-tool'
    $onDrive = Get-ToolVersion $toolDir
    if ($onDrive -gt [version]$ToolVersion) {
        Write-Host ''
        Write-Host "This tool is out of date: it is version $ToolVersion, and Drive has $onDrive. Drive's copy was not replaced." -ForegroundColor Yellow
        Write-Host "To update, copy everything in $toolDir into $PSScriptRoot" -ForegroundColor Yellow
        return
    }
    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null
    Get-ChildItem -LiteralPath $PSScriptRoot -File | Where-Object { $_.Extension -in '.ps1', '.cmd', '.sh', '.txt' } |
        Copy-Item -Destination $toolDir -Force
    $skill = Join-Path $PSScriptRoot 'skill\chat-sync\SKILL.md'   # the Claude Code skill, for the other computer too
    if (Test-Path -LiteralPath $skill) {
        New-Item -ItemType Directory -Force -Path (Join-Path $toolDir 'skill\chat-sync') | Out-Null
        Copy-Item -LiteralPath $skill -Destination (Join-Path $toolDir 'skill\chat-sync') -Force
    }
}

function Write-PushDone {
    Write-Host ''
    Write-Host 'Wait for the Google Drive icon to say it is up to date before you pull on the other computer.'
}

function Invoke-Push {
    if ($Chat) { Invoke-PushChat; return }
    if ($All) {
        $driveChats = Join-Path (Resolve-DriveRoot) 'claude-chats'
        if (-not (Update-SharedChats $driveChats)) { Write-Host 'No shared chats yet: nothing to update.' }
        Copy-ToolToDrive $driveChats
        Write-PushDone
        return
    }
    # Plain push (double-click): update every shared chat, then offer to share new ones.
    if (-not $Project -and -not $Pick -and -not (Test-InsideProject)) {
        $driveChats = Join-Path (Resolve-DriveRoot) 'claude-chats'
        $anyShared = Update-SharedChats $driveChats
        Copy-ToolToDrive $driveChats
        Write-Host ''
        if ($anyShared) {
            $ans = Read-Answer 'Share a new chat too? Type y, or press Enter to finish'
            if ($ans -notmatch '^(y|yes)$') { Write-PushDone; return }
        } else {
            Write-Host 'No shared chats yet. Pick a project to share chats from.' -ForegroundColor Cyan
        }
    }
    Invoke-PushProject
}

function Invoke-PushProject {
    $local = Resolve-LocalProject
    $root = Resolve-DriveRoot
    $driveChats = Join-Path $root 'claude-chats'
    $driveDir = Join-Path $driveChats $local.Label
    New-Item -ItemType Directory -Force -Path $driveDir | Out-Null

    $chats = @(Get-ChildItem -LiteralPath $local.Dir -Filter *.jsonl -File |
        ForEach-Object { [pscustomobject]@{ File = $_; Time = (Get-ChatTime $_) } } | Sort-Object Time -Descending)
    if ($chats.Count -eq 0) { Write-Host "No chats for $($local.Path) on this laptop."; return }

    Write-Host ''
    Write-Host "Chats for $($local.Path) on this laptop:" -ForegroundColor Cyan
    $rows = @()
    $i = 0
    foreach ($chatRow in $chats) {
        $i++
        $c = $chatRow.File
        $id = [IO.Path]::GetFileNameWithoutExtension($c.Name)
        $state = Get-SyncState $c.FullName (Join-Path $driveDir $c.Name)
        $info = Get-ChatInfo $c.FullName
        switch ($state) {
            'missing' { $tag = '';                                   $color = 'Gray' }
            'same'    { $tag = '[on Drive]';                         $color = 'DarkGray' }
            'newer'   { $tag = '[on Drive - will update]';           $color = 'Green' }
            'older'   { $tag = '[Drive copy is newer - pull first]'; $color = 'Yellow' }
            'diverged' { $tag = '[continued on both computers]';      $color = 'Yellow' }
        }
        Write-Host ('  {0,2}) {1:dd MMM HH:mm}  {2,8}  {3}  {4}' -f $i, $chatRow.Time, (Format-Size $c.Length), $info.Title, $tag) -ForegroundColor $color
        $rows += [pscustomobject]@{ N = $i; Id = $id; State = $state; Title = $info.Title }
    }

    # Chats already on Drive that you continued here: update them.
    $updated = @()
    foreach ($r in ($rows | Where-Object { $_.State -eq 'newer' })) {
        Copy-Chat $r.Id $local.Dir $driveDir
        $updated += $r.Title
    }
    foreach ($r in ($rows | Where-Object { $_.State -eq 'diverged' })) {
        $bk = Send-DivergedChat $r.Id $local.Dir $driveDir $r.Title
        if ($bk) { $updated += "$($r.Title)   (Drive's old copy saved in $bk)" }
    }

    Write-Host ''
    if (-not $Pick) {
        $Pick = Read-Host 'Numbers of the chats to ADD to Drive (e.g. 1,3 or 2-4), or press Enter for none'
    }
    $added = @()
    if ($Pick -and $Pick.Trim() -ne 'none') {
        foreach ($n in (ConvertFrom-Pick $Pick $rows.Count)) {
            $r = $rows[$n - 1]
            if ($r.State -eq 'older') {
                Write-Host "  Skipped $n) $($r.Title): Drive has a newer copy. Run pull first." -ForegroundColor Yellow
                continue
            }
            if ($r.State -eq 'missing') { Copy-Chat $r.Id $local.Dir $driveDir; $added += $r }
        }
    }

    Copy-ToolToDrive $driveChats

    Write-Host ''
    foreach ($r in $added)   { Write-Host "  Added:   $($r.Title)" -ForegroundColor Green }
    foreach ($t in $updated) { Write-Host "  Updated: $t" -ForegroundColor Green }
    if (-not $added -and -not $updated) { Write-Host '  Nothing new to send.' }
    Write-Host ''
    Write-Host "Drive folder: $driveDir"
    Write-PushDone
}

function Find-LocalChat([hashtable]$Index, [string]$Want) {
    # One chat on this computer: "current" (the Claude Code session this runs in), an id, or the start of one.
    if ($Want -eq 'current') {
        if ($env:CLAUDE_CODE_SESSION_ID -and $Index[$env:CLAUDE_CODE_SESSION_ID]) { return $Index[$env:CLAUDE_CODE_SESSION_ID] }
        # Not run by Claude Code: the newest chat of the project this runs in.
        $hereName = ConvertTo-ClaudeFolderName (Get-Location).Path
        $dir = Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $hereName } | Select-Object -First 1
        if (-not $dir) { throw "No Claude Code chats for $((Get-Location).Path). Run this from the project folder, or give a chat id." }
        $f = Get-ChildItem -LiteralPath $dir.FullName -Filter *.jsonl -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $f) { throw "No Claude Code chats for $((Get-Location).Path)." }
        return $f
    }
    $hits = @($Index.Keys | Where-Object { $_ -like "$Want*" })
    if ($hits.Count -eq 0) { throw "No chat on this computer has an id starting with '$Want'." }
    if ($hits.Count -gt 1) { throw "'$Want' is the start of $($hits.Count) chat ids. Give more of the id." }
    return $Index[$hits[0]]
}

function Invoke-PushChat {
    # Push one chat without any question: add it if Drive doesn't have it, update it if it is newer here.
    $index = Get-LocalChatIndex
    $lf = Find-LocalChat $index $Chat
    $id = $lf.BaseName
    $title = (Get-ChatInfo $lf.FullName).Title
    $driveChats = Join-Path (Resolve-DriveRoot) 'claude-chats'
    # Where on Drive: the project folder that already has it, else one named after its project.
    $driveDir = (Get-ChildItem -LiteralPath $driveChats -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '_sync-tool' -and (Test-Path -LiteralPath (Join-Path $_.FullName $lf.Name)) } |
        Select-Object -First 1).FullName
    if (-not $driveDir) {
        $p = (Get-ProjectPathFromChats $lf.DirectoryName).Path
        $label = if ($p) { Get-PathLeaf $p } else { $lf.Directory.Name }
        $driveDir = Join-Path $driveChats $label
        New-Item -ItemType Directory -Force -Path $driveDir | Out-Null
    }
    $what = '{0}  {1}' -f (Split-Path -Leaf $driveDir), $title
    Write-Host ''
    switch (Get-SyncState $lf.FullName (Join-Path $driveDir $lf.Name)) {
        'missing' { Copy-Chat $id $lf.DirectoryName $driveDir; Write-Host "  Added to Drive:  $what" -ForegroundColor Green }
        'newer'   { Copy-Chat $id $lf.DirectoryName $driveDir; Write-Host "  Updated on Drive:  $what" -ForegroundColor Green }
        'same'    { Write-Host "  Already up to date on Drive:  $what" }
        'older'   { Write-Host "  Not sent: Drive has a newer copy of  $what  (continued on the other computer). Pull first." -ForegroundColor Yellow }
        'diverged' {
            $bk = Send-DivergedChat $id $lf.DirectoryName $driveDir $title
            if ($bk) { Write-Host "  Updated on Drive:  $what   (Drive's old copy saved in $bk)" -ForegroundColor Green }
        }
    }
    Copy-ToolToDrive $driveChats
    Write-PushDone
}

# ---------- pull ----------

function Sync-ProjectFromDrive([string]$DriveDir, $Local, [hashtable]$Result) {
    # Brings one Drive project's chats into $Local.Dir; adds to $Result.Got / .NewerHere and counts .Same.
    $name = Split-Path -Leaf $DriveDir
    foreach ($c in (Get-ChildItem -LiteralPath $DriveDir -Filter *.jsonl -File)) {
        $id = [IO.Path]::GetFileNameWithoutExtension($c.Name)
        $state = Get-SyncState $c.FullName (Join-Path $Local.Dir $c.Name)
        $title = (Get-ChatInfo $c.FullName).Title
        $what = '{0,-16} {1}' -f $name, $title
        switch ($state) {
            'missing' {
                if ((Get-DeletedHere) -contains $id) { $Result.Left += $title }
                else { Copy-Chat $id $DriveDir $Local.Dir; $Result.Got += "  New:      $what" }
            }
            'newer'   { Copy-Chat $id $DriveDir $Local.Dir; $Result.Got += "  Updated:  $what" }
            'older'   { $Result.NewerHere += "  Kept this laptop's newer copy: $what (push it to update Drive)" }
            'same'    { $Result.Same++ }
            'diverged' {
                $lf = Get-Item -LiteralPath (Join-Path $Local.Dir $c.Name)
                Write-Host ''
                Write-Host "'$title' ($name) was continued on both computers. Only one copy can be kept:" -ForegroundColor Yellow
                Write-Host ('    Drive:        {0,8}, {1}' -f (Format-Size $c.Length), (Format-LastMessage $c))
                Write-Host ('    This laptop:  {0,8}, {1}' -f (Format-Size $lf.Length), (Format-LastMessage $lf))
                $openMins = ((Get-Date) - $lf.LastWriteTime).TotalMinutes
                if ($openMins -lt 10) {
                    Write-Host ('    This chat changed {0:N0} min ago here: if it is open in Claude Code, close it first,' -f $openMins) -ForegroundColor Yellow
                    Write-Host '    or it keeps writing to the old copy.' -ForegroundColor Yellow
                }
                if ($UseDrive) { $ans = 'y' }
                else { $ans = Read-Answer "  Replace this laptop's copy with the Drive copy? Yours is backed up first. (y/N)" }
                if ($ans -match '^(y|yes)$') {
                    $bk = Save-ChatBackup $id $Local.Dir $Local.Label
                    Copy-Chat $id $DriveDir $Local.Dir
                    $Result.Got += "  Replaced: $what (this laptop's copy saved in $bk)"
                } else {
                    $Result.NewerHere += "  Kept this laptop's copy: $what (continued on both computers; push to send it to Drive instead)"
                }
            }
        }
    }
}

function Write-PullResult([hashtable]$Result) {
    Write-Host ''
    $Result.Got       | ForEach-Object { Write-Host $_ -ForegroundColor Green }
    $Result.NewerHere | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    if (-not $Result.Got) { Write-Host '  Nothing new on Drive.' }
    if ($Result.Same) { Write-Host "  $($Result.Same) chat(s) already up to date." -ForegroundColor DarkGray }
    if ($Result.Left) { Write-Host "  Left on Drive, because you deleted them from this laptop: $($Result.Left -join ', '). (To pull one again, remove its id from $DeletedFile)" -ForegroundColor DarkGray }
}

function Get-DriveProjectOrigin([System.IO.DirectoryInfo]$DriveProject) {
    # The folder a Drive project has on the other computer: a chat's path that ends in the project's name,
    # else the first chat's (a chat can be stored under a project it didn't start in).
    # Not a chat started inside the Drive chat folder itself: that is no place to pull to.
    $first = $null
    foreach ($c in (Get-ChildItem -LiteralPath $DriveProject.FullName -Filter *.jsonl -File)) {
        $cwd = (Get-ChatInfo $c.FullName).Cwd
        if (-not $cwd -or $cwd -match '[\\/]claude-chats[\\/][^\\/]+[\\/]?$') { continue }
        if ((Get-PathLeaf $cwd) -ieq $DriveProject.Name) { return $cwd }
        if (-not $first) { $first = $cwd }
    }
    return $first
}

function Find-LocalForDriveProject([System.IO.DirectoryInfo]$DriveProject, [object[]]$DriveProjects, [object[]]$LocalProjects) {
    # Where a Drive project's chats belong on this computer, or $null if it is new here.
    # A chat can be stored under two Drive projects, so one that is already here doesn't settle it alone:
    # count the chats each folder here has, and how many of those are in no other Drive project.
    $chats = @(Get-ChildItem -LiteralPath $DriveProject.FullName -Filter *.jsonl -File)
    $others = @($DriveProjects | Where-Object { $_.FullName -ne $DriveProject.FullName })
    $nameEnd = '-' + (ConvertTo-ClaudeFolderName $DriveProject.Name)
    $rows = @(foreach ($lp in $LocalProjects) {
        [pscustomobject]@{ Dir = $lp.Dir; Label = $DriveProject.Name; Path = $(if ($lp.Path) { $lp.Path } else { $lp.Dir })
                           Foreign = $lp.Foreign -or -not $lp.Path; Named = $false; Here = 0; Own = 0 }
    })
    foreach ($c in $chats) {
        $shared = [bool]($others | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName $c.Name) })
        foreach ($r in $rows) {
            if (Test-Path -LiteralPath (Join-Path $r.Dir $c.Name)) { $r.Here++; if (-not $shared) { $r.Own++ } }
        }
    }
    foreach ($r in $rows) {
        $r.Named = (Get-PathLeaf $r.Path) -ieq $DriveProject.Name
        # With only chats from another computer, the path is that computer's: the folder here must have the name too.
        if ($r.Foreign) { $r.Named = $r.Named -and (Split-Path -Leaf $r.Dir).EndsWith($nameEnd, [StringComparison]::OrdinalIgnoreCase) }
    }
    # 1. The folder with most of the chats that are only in this Drive project; one with the project's name comes first.
    $named = @($rows | Where-Object { $_.Named })
    $hit = $named | Where-Object { $_.Own } | Sort-Object Own -Descending | Select-Object -First 1
    if (-not $hit) { $hit = $rows | Where-Object { $_.Own } | Sort-Object Own -Descending | Select-Object -First 1 }
    # 2. The folder with the project's name that has most of its other chats.
    if (-not $hit) { $hit = $named | Where-Object { $_.Here } | Sort-Object Here -Descending | Select-Object -First 1 }
    # 3. Exactly one project here has the same name.
    if (-not $hit -and $named.Count -eq 1) { $hit = $named[0] }
    if ($hit) { return $hit }
    # 4. The folder it came from on the other computer exists here too.
    $from = Get-DriveProjectOrigin $DriveProject
    if ($from -match '^[A-Za-z]:\\' -and (Get-PathLeaf $from) -ieq $DriveProject.Name -and (Test-Path -LiteralPath $from -PathType Container)) { return New-LocalProject $from }
    # 5. One folder already has every chat: nothing new to place, so no need to ask.
    return ($rows | Where-Object { $_.Here -eq $chats.Count } | Select-Object -First 1)
}

function Write-NewChats([object[]]$Chats, [object[]]$LocalProjects) {
    # With the question where a new project goes: which chats it has, newest message first.
    $rows = @($Chats | ForEach-Object { [pscustomobject]@{ File = $_; Time = (Get-ChatTime $_) } } | Sort-Object Time -Descending)
    foreach ($r in ($rows | Select-Object -First 15)) {
        $note = ''
        if ($LocalProjects | Where-Object { Test-Path -LiteralPath (Join-Path $_.Dir $r.File.Name) }) { $note = '   (already on this computer)' }
        elseif ((Get-DeletedHere) -contains $r.File.BaseName) { $note = '   (you deleted it from this computer)' }
        Write-Host ('    {0:dd MMM HH:mm}  {1,8}  {2}' -f $r.Time, (Format-Size $r.File.Length), (Get-ChatInfo $r.File.FullName).Title) -NoNewline
        Write-Host $note -ForegroundColor DarkGray
    }
    if ($rows.Count -gt 15) { Write-Host "    ... and $($rows.Count - 15) older" -ForegroundColor DarkGray }
}

function Invoke-Pull {
    # With a project (given, or run from inside one): that project only. Otherwise: everything on Drive.
    if ($Project -or (Test-InsideProject)) { Invoke-PullProject; return }

    $driveChats = Join-Path (Resolve-DriveRoot) 'claude-chats'
    $driveProjects = @(Get-ChildItem -LiteralPath $driveChats -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '_sync-tool' -and @(Get-ChildItem -LiteralPath $_.FullName -Filter *.jsonl -File).Count -gt 0 } |
        Sort-Object Name)
    if ($driveProjects.Count -eq 0) { throw "No chats on Drive yet ($driveChats). Push from the other computer first." }

    $never = @()
    if (Test-Path -LiteralPath $SkipFile) { $never = @(Get-Content -LiteralPath $SkipFile | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    # Not the chats made by opening Claude Code inside the Drive chat folder itself: that is no place to pull to.
    $inDrive = @($driveProjects | ForEach-Object { ConvertTo-ClaudeFolderName $_.FullName })
    $localProjects = @(Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue |
        Where-Object { $inDrive -notcontains $_.Name } | ForEach-Object {
            $pp = Get-ProjectPathFromChats $_.FullName
            [pscustomobject]@{ Dir = $_.FullName; Path = $pp.Path; Foreign = $pp.Foreign } })
    $result = @{ Got = @(); NewerHere = @(); Same = 0; Left = @() }
    $notNow = @()

    foreach ($dp in $driveProjects) {
        $local = Find-LocalForDriveProject $dp $driveProjects $localProjects
        if (-not $local) {
            if ($never -contains $dp.Name) { continue }
            $chats = @(Get-ChildItem -LiteralPath $dp.FullName -Filter *.jsonl -File)
            $from = Get-DriveProjectOrigin $dp
            Write-Host ''
            Write-Host ("New on Drive: {0}  ({1} chat(s), from {2} on the other computer)" -f $dp.Name, $chats.Count, $from) -ForegroundColor Cyan
            Write-NewChats $chats $localProjects
            $ans = (Read-Answer '  Folder for it on this computer (Enter = not now, n = never ask again)').Trim('"')
            if (-not $ans) { $notNow += $dp.Name; continue }
            if ($ans -match '^(n|no|never)$') {
                Add-Content -LiteralPath $SkipFile -Value $dp.Name
                Write-Host "  OK, won't ask about $($dp.Name) again. (To undo, delete $SkipFile)" -ForegroundColor DarkGray
                continue
            }
            New-Item -ItemType Directory -Force -Path $ans | Out-Null   # so VS Code can open it
            $local = New-LocalProject $ans
        }
        Sync-ProjectFromDrive $dp.FullName $local $result
    }

    Write-PullResult $result
    if ($notNow) { Write-Host "  Not pulled this time: $($notNow -join ', ')" -ForegroundColor DarkGray }
    if ($result.Got) {
        Write-Host ''
        Write-Host 'Reload VS Code (Ctrl+Shift+P > Developer: Reload Window) to see them in Past Conversations.'
    }
}

function Invoke-PullProject {
    $local = Resolve-LocalProject
    $root = Resolve-DriveRoot
    $driveChats = Join-Path $root 'claude-chats'
    $driveDir = Join-Path $driveChats $local.Label

    if (-not (Test-Path -LiteralPath $driveDir)) {
        $choices = @(Get-ChildItem -LiteralPath $driveChats -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '_sync-tool' })
        if ($choices.Count -eq 0) { throw "No chats on Drive yet ($driveChats). Push from the other computer first." }
        Write-Host ''
        Write-Host "No Drive chats named '$($local.Label)'. Which Drive project should go into $($local.Path)?" -ForegroundColor Cyan
        for ($k = 0; $k -lt $choices.Count; $k++) { Write-Host ('  {0,2}) {1}' -f ($k + 1), $choices[$k].Name) }
        $ans = [int](Read-Host 'Number')
        if ($ans -lt 1 -or $ans -gt $choices.Count) { throw "No project number $ans." }
        $driveDir = $choices[$ans - 1].FullName
    }

    $result = @{ Got = @(); NewerHere = @(); Same = 0; Left = @() }
    Sync-ProjectFromDrive $driveDir $local $result
    Write-PullResult $result
    Write-Host ''
    Write-Host "Chats are in: $($local.Dir)"
    if ($result.Got) { Write-Host 'Reload VS Code (Ctrl+Shift+P > Developer: Reload Window) to see them in Past Conversations.' }
}

# ---------- status ----------

function Invoke-Status {
    # Every shared chat and how it compares with this computer, plus this project's chats not shared yet.
    $root = Resolve-DriveRoot
    $driveChats = Join-Path $root 'claude-chats'
    $index = Get-LocalChatIndex
    $rows = @()
    $onDrive = @{}
    foreach ($dp in @(Get-ChildItem -LiteralPath $driveChats -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '_sync-tool' } | Sort-Object Name)) {
        $rows += @(foreach ($df in @(Get-ChildItem -LiteralPath $dp.FullName -Filter *.jsonl -File)) {
            $onDrive[$df.BaseName] = $true
            $lf = $index[$df.BaseName]
            if ($lf) { $state = Get-SyncState $lf.FullName $df.FullName; $f = $lf } else { $state = 'drive-only'; $f = $df }
            [pscustomobject]@{ Project = $dp.Name; File = $f; State = $state; Time = (Get-ChatTime $f) }
        }) | Sort-Object Time -Descending
    }
    # This project's chats that aren't on Drive yet (when run from a project folder, or with -Project).
    $here = $null
    if ($Project) { $here = New-LocalProject $Project }
    elseif (Test-InsideProject) { $here = New-LocalProject (Get-Location).Path }
    if ($here) {
        $rows += @(foreach ($lf in @(Get-ChildItem -LiteralPath $here.Dir -Filter *.jsonl -File)) {
            if (-not $onDrive[$lf.BaseName]) { [pscustomobject]@{ Project = "$($here.Label) (not shared)"; File = $lf; State = 'not-shared'; Time = (Get-ChatTime $lf) } }
        }) | Sort-Object Time -Descending
    }

    # Symbols as char codes: Windows PowerShell 5.1 reads a script without a BOM as ANSI, not UTF-8.
    $look = @{
        'same'       = @([string][char]0x25CF, 'Green',    'up to date')                    # filled circle
        'newer'      = @([string][char]0x25B2, 'Cyan',     'newer here: push')              # up triangle
        'older'      = @([string][char]0x25BC, 'Yellow',   'newer on Drive: pull')          # down triangle
        'diverged'   = @([string][char]0x00D7, 'Red',      'continued on both computers')   # multiplication sign
        'drive-only' = @([string][char]0x25CB, 'DarkGray', 'only on Drive')                 # empty circle
        'not-shared' = @('+',                  'Gray',     'not shared yet')
    }
    Write-Host ''
    Write-Host "  claude-chat-sync $ToolVersion" -ForegroundColor Cyan -NoNewline
    Write-Host ('   status at {0:dd MMM HH:mm}   Drive: {1}' -f (Get-Date), $driveChats) -ForegroundColor DarkGray
    if (Get-AutoVersion) {
        $sent = Get-LastAutoSync; if ($sent) { $sent = ", last sent $($sent.Substring(0, 16))" }
        Write-Host "  Automatic sync is on$sent" -ForegroundColor DarkGray
    }
    if (-not $rows) { Write-Host ''; Write-Host '  No shared chats yet. Push some first.'; return }
    $last = $null
    foreach ($r in $rows) {
        if ($r.Project -ne $last) { Write-Host ''; Write-Host "  $($r.Project)" -ForegroundColor White; $last = $r.Project }
        $l = $look[$r.State]
        $t = (Get-ChatInfo $r.File.FullName).Title
        if ($t.Length -gt 44) { $t = $t.Substring(0, 42) + '..' }
        Write-Host ('    {0}  ' -f $l[0]) -ForegroundColor $l[1] -NoNewline
        Write-Host ('{0,-44} {1,8}  {2:dd MMM HH:mm}  ' -f $t, (Format-Size $r.File.Length), $r.Time) -NoNewline
        Write-Host ('{0,-27}' -f $l[2]) -ForegroundColor $l[1] -NoNewline
        $tag = $r.File.BaseName.Substring(0, [Math]::Min(8, $r.File.BaseName.Length))
        if ($r.File.BaseName -eq $env:CLAUDE_CODE_SESSION_ID) { $tag += '  < this chat' }
        Write-Host (' ' + $tag) -ForegroundColor DarkGray
    }
    Write-Host ''
    Write-Host '  ' -NoNewline
    foreach ($s in 'same', 'newer', 'older', 'diverged', 'drive-only', 'not-shared') {
        $n = @($rows | Where-Object { $_.State -eq $s }).Count
        if ($n -eq 0) { continue }
        Write-Host ('{0} {1} {2}    ' -f $look[$s][0], $n, $look[$s][2]) -ForegroundColor $look[$s][1] -NoNewline
    }
    Write-Host ''
}

# ---------- automatic sync ----------
# "auto on" makes a small Claude Code plugin in ~/.claude/skills/chat-sync-auto. Its hooks run this script ("hook") when
# a chat is opened, after each reply, and when it is closed. It sends chats you already share, and never does more than that:
# no new chats, no pull, and no replacing a Drive copy that has messages this computer doesn't.
# settings.json isn't touched: "auto off" deletes the folder.

function Get-AutoFile([string]$Kind, [string]$Id) { return Join-Path $AutoState "$Kind\$Id.txt" }

function Read-AutoFile([string]$Kind, [string]$Id) {
    $f = Get-AutoFile $Kind $Id
    if (Test-Path -LiteralPath $f) { return [IO.File]::ReadAllText($f).Trim() }
    return ''
}

function Write-AutoFile([string]$Kind, [string]$Id, [string]$Text) {
    $f = Get-AutoFile $Kind $Id
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f) | Out-Null
    [IO.File]::WriteAllText($f, $Text)
}

function Remove-AutoFile([string]$Kind, [string]$Id) {
    $f = Get-AutoFile $Kind $Id
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

function Write-AutoLog([string]$Text) {
    try {
        New-Item -ItemType Directory -Force -Path $AutoState | Out-Null
        $log = Join-Path $AutoState 'log.txt'
        if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 200KB) {
            [IO.File]::WriteAllLines($log, [string[]]@([IO.File]::ReadAllLines($log) | Select-Object -Last 500))
        }
        $time = (Get-Date).ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
        [IO.File]::AppendAllText($log, "$time  $Text`r`n")
    } catch { }   # a log that can't be written must not get in the way
}

function Get-AutoVersion {
    # The version of the tool automatic sync runs, or $null when it is off.
    if (-not (Test-Path -LiteralPath (Join-Path $AutoDir '.claude-plugin\plugin.json'))) { return $null }
    return Get-ToolVersion $AutoDir
}

function Get-DriveCopies([string]$Id) {
    # A chat's files on Drive. It can be stored under more than one project.
    $root = Find-DriveRoot
    if (-not $root) { return }
    foreach ($d in (Get-ChildItem -LiteralPath (Join-Path $root 'claude-chats') -Directory -ErrorAction SilentlyContinue)) {
        $f = Join-Path $d.FullName "$Id.jsonl"
        if ($d.Name -ne '_sync-tool' -and (Test-Path -LiteralPath $f)) { Get-Item -LiteralPath $f }
    }
}

function Get-DriveSign([string]$Id) {
    # Changes when a Drive copy of this chat does.
    return (@(Get-DriveCopies $Id) | ForEach-Object { '{0}:{1}' -f $_.Length, $_.LastWriteTimeUtc.Ticks }) -join ' '
}

function Send-ChatRest([string]$Id, [string]$LocalDir, [string]$DriveDir, $Compared) {
    # Brings a Drive copy up to date, after Compare-Chat. When it is the start of the chat here, only the rest is written:
    # quick, and if Claude Code is closed halfway the copy on Drive is still a good one.
    if (-not $Compared.Starts) { Copy-Chat $Id $LocalDir $DriveDir; return }
    $in = Open-Shared (Join-Path $LocalDir "$Id.jsonl")
    try {
        $out = [IO.File]::Open((Join-Path $DriveDir "$Id.jsonl"), [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
        try {
            if ($out.Length -ne $Compared.Size) { throw "Drive's copy of $Id changed just now. The next reply sends it." }
            [void]$in.Seek($out.Length, [IO.SeekOrigin]::Begin); [void]$out.Seek(0, [IO.SeekOrigin]::End)
            $in.CopyTo($out)
        } finally { $out.Dispose() }
    } finally { $in.Dispose() }
    # The chat's folder (sub-agent chats, large tool outputs): only what is new or changed.
    $sub = Join-Path $LocalDir $Id
    if (-not (Test-Path -LiteralPath $sub -PathType Container)) { return }
    foreach ($f in (Get-ChildItem -LiteralPath $sub -Recurse -File)) {
        $to = Join-Path $DriveDir ($Id + $f.FullName.Substring($sub.Length))
        $old = Get-Item -LiteralPath $to -ErrorAction SilentlyContinue
        if ($old -and $old.Length -eq $f.Length -and $old.LastWriteTimeUtc -ge $f.LastWriteTimeUtc.AddSeconds(-2)) { continue }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $to -Force
    }
}

function Sync-AutoChat([string]$Id, [System.IO.FileInfo]$Local, [bool]$Send) {
    # Sends a shared chat to Drive ($Send), and notices when Drive has messages it doesn't have: that leaves a warning
    # for the next message, once for each new copy on Drive. Returns the warning.
    $copies = @(Get-DriveCopies $Id)
    if ($copies.Count -eq 0) { return }   # not shared: nothing to do
    if (-not $Send -and (Read-AutoFile 'known' $Id) -eq (Get-DriveSign $Id)) { return }   # nothing new on Drive
    $ahead = $null
    foreach ($c in $copies) {
        $r = Compare-Chat $Local.FullName $c.FullName
        if ($r.State -eq 'older' -or $r.State -eq 'diverged') { $ahead = $c; $both = $r.State -eq 'diverged' }
        elseif ($r.State -eq 'newer' -and $Send) {
            Send-ChatRest $Id $Local.DirectoryName $c.DirectoryName $r
            Write-AutoLog "Sent to Drive: $($c.Directory.Name)  $((Get-ChatInfo $Local.FullName).Title)"
        }
    }
    $sign = Get-DriveSign $Id
    if (-not $ahead) { Write-AutoFile 'known' $Id $sign; Remove-AutoFile 'warn' $Id; return }
    if ((Read-AutoFile 'known' $Id) -eq $sign) { return }   # you were told about this copy before
    $text = 'this chat has newer messages on Google Drive, from another computer'
    if ($both) { $text = 'this chat was also continued on another computer, and Google Drive has those messages' }
    $text += ' ({0} there, {1} here).' -f (Format-LastMessage $ahead), (Format-LastMessage $Local)
    Write-AutoFile 'warn' $Id $text
    Write-AutoLog "Not sent, Drive has messages this computer doesn't: $($ahead.Directory.Name)  $((Get-ChatInfo $Local.FullName).Title)"
    return $text
}

function Wait-ForPause([string]$Id, [string]$Path) {
    # Drive uploads the whole file every time, so a big chat waits until you pause: 1 minute for every 10 MB, 15 at most.
    # $false = not now: another run is already waiting for this chat.
    $step = 60; if ($env:CHAT_SYNC_PAUSE) { $step = [double]$env:CHAT_SYNC_PAUSE }   # seconds; for testing
    $need = $step * [Math]::Min(15, [Math]::Floor((Get-Item -LiteralPath $Path).Length / 10MB))
    if ($need -le 0) { return $true }
    if (Test-Waiting $Id) { return $false }
    Write-AutoFile 'wait' $Id $PID
    while (Test-Path -LiteralPath $Path) {
        $left = $need - ([DateTime]::UtcNow - (Get-Item -LiteralPath $Path).LastWriteTimeUtc).TotalSeconds
        if ($left -le 0) { return $true }
        Start-Sleep -Seconds ([int][Math]::Ceiling($left))
    }
    return $false
}

function Test-Waiting([string]$Id) {
    # Whether another run is still waiting to send this chat. (Closing Claude Code stops them.)
    $owner = Read-AutoFile 'wait' $Id
    if ($owner -notmatch '^\d+$') { return $false }
    return [bool](Get-Process -Id ([int]$owner) -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -in 'powershell', 'pwsh' })
}

function Invoke-WithAutoLock([scriptblock]$Do) {
    # One run at a time, so two never write the same Drive file. The lock goes away with the process that has it.
    New-Item -ItemType Directory -Force -Path $AutoState | Out-Null
    $lock = $null
    for ($i = 0; $i -lt 240 -and -not $lock; $i++) {
        try { $lock = [IO.File]::Open((Join-Path $AutoState 'lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] { Start-Sleep -Milliseconds 250 }
    }
    if (-not $lock) { return }
    try { & $Do } finally { $lock.Dispose() }
}

function ConvertTo-JsonText([string]$Text) {
    # For inside a JSON string, in plain ASCII (the console's encoding can't be trusted with anything else).
    return [regex]::Replace($Text, '[^\x20-\x7E]|["\\]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

function Invoke-Hook {
    # Called by Claude Code, which passes what happened as JSON. Whatever goes wrong here must not get in the way of the chat.
    try {
        if (-not (Find-DriveRoot)) { return }   # Google Drive isn't running (yet): what waits to be sent keeps waiting
        if ($Mode -eq 'closed') { Invoke-AutoCatchUp ''; return }   # started by SessionEnd below
        # Claude Code writes UTF-8, whatever the console is set to.
        $json = (New-Object IO.StreamReader([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)).ReadToEnd()
        $id = [regex]::Match($json, '"session_id"\s*:\s*"([A-Za-z0-9-]+)"').Groups[1].Value
        $what = [regex]::Match($json, '"hook_event_name"\s*:\s*"(\w+)"').Groups[1].Value
        if ($Mode -eq 'catch-up') { Invoke-AutoCatchUp $id; return }
        if (-not $id) { return }
        if ($what -eq 'UserPromptSubmit') {
            $text = Read-AutoFile 'warn' $id
            if (-not $text) { return }
            Remove-AutoFile 'warn' $id
            Write-AutoFile 'known' $id (Get-DriveSign $id)
            $text = "Your message was not sent yet: $text To get them, close this chat, run Pull, and open it again. To go on without them, send your message again."
            [Console]::Out.Write('{"decision":"block","reason":"claude-chat-sync: ' + (ConvertTo-JsonText $text) + '"}')
            return
        }
        $path = ConvertFrom-JsonText ([regex]::Match($json, '"transcript_path"\s*:\s*"((?:[^"\\]|\\.)+)"').Groups[1].Value)
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
        if (@(Get-DriveCopies $id).Count -eq 0) { return }   # not shared: nothing to do
        $local = Get-Item -LiteralPath $path
        switch ($what) {
            'SessionStart' {
                $text = Sync-AutoChat $id $local $false
                if ($text) { [Console]::Out.Write('{"systemMessage":"claude-chat-sync: ' + (ConvertTo-JsonText "$text To get them, close this chat, run Pull, and open it again.") + '"}') }
            }
            'Stop' {
                Start-Sleep -Milliseconds 700   # let Claude Code finish writing the reply
                if (-not (Wait-ForPause $id $path) -or -not (Get-AutoVersion)) { return }   # (turned off while it waited)
                Invoke-WithAutoLock { [void](Sync-AutoChat $id (Get-Item -LiteralPath $path) $true) }
                Remove-AutoFile 'wait' $id
            }
            'SessionEnd' {
                # Claude Code only waits a second or so for this. So a separate process sends the chat, and it goes on after
                # Claude Code is closed. If even that is stopped, the next start of Claude Code sends it.
                Remove-AutoFile 'warn' $id
                Write-AutoFile 'wait' $id 'closed'
                Start-Process -WindowStyle Hidden -FilePath (Get-Process -Id $PID).Path -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" hook closed"
            }
        }
    } catch { Write-AutoLog "Problem: $($_.Exception.Message)" }
}

function Invoke-AutoCatchUp([string]$Current) {
    # Sends the chats that were closed, or still waiting for a pause when Claude Code was stopped. Clears old warnings.
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $AutoState 'warn') -Filter *.txt -File -ErrorAction SilentlyContinue)) {
        if ($f.BaseName -ne $Current -and $f.LastWriteTime -lt (Get-Date).AddDays(-1)) { Remove-AutoFile 'warn' $f.BaseName }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $AutoState 'wait') -Filter *.txt -File -ErrorAction SilentlyContinue)) {
        $id = $f.BaseName
        if (Test-Waiting $id) { continue }
        $local = Get-ChildItem -LiteralPath $ClaudeProjects -Directory | ForEach-Object { Join-Path $_.FullName "$id.jsonl" } |
                 Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($local) { Invoke-WithAutoLock { [void](Sync-AutoChat $id $local $true) } }
        Remove-AutoFile 'wait' $id
    }
}

function Install-AutoSync {
    # The plugin: this tool, the hooks that run it, and prompt.cmd, which starts PowerShell before a message only when there is a warning.
    foreach ($d in '.claude-plugin', 'hooks') { New-Item -ItemType Directory -Force -Path (Join-Path $AutoDir $d) | Out-Null }
    foreach ($n in 'claude-chats-sync.ps1', 'claude-chats-sync.sh') {
        $f = Join-Path $PSScriptRoot $n
        if ($PSScriptRoot -ne $AutoDir -and (Test-Path -LiteralPath $f)) { Copy-Item -LiteralPath $f -Destination $AutoDir -Force }
    }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'   # on every Windows, and quicker to start than PowerShell 7
    $run = '"type":"command","command":"' + (ConvertTo-JsonText $ps) + '","args":["-NoProfile","-ExecutionPolicy","Bypass","-File","${CLAUDE_PLUGIN_ROOT}/claude-chats-sync.ps1","hook"'
    $cmd = '"type":"command","command":"' + (ConvertTo-JsonText (Join-Path $env:SystemRoot 'System32\cmd.exe')) + '","args":["/d","/c","${CLAUDE_PLUGIN_ROOT}\\prompt.cmd"]'
    $hooks = @"
{
  "hooks": {
    "SessionStart": [
      { "matcher": "resume", "hooks": [ { $run], "timeout": 20 } ] },
      { "matcher": "startup|resume", "hooks": [ { $run,"catch-up"], "async": true } ] }
    ],
    "UserPromptSubmit": [ { "hooks": [ { $cmd, "timeout": 20 } ] } ],
    "Stop": [ { "hooks": [ { $run], "async": true, "timeout": 7200 } ] } ],
    "SessionEnd": [ { "hooks": [ { $run], "timeout": 20 } ] } ]
  }
}
"@
    [IO.File]::WriteAllText((Join-Path $AutoDir 'hooks\hooks.json'), $hooks)
    [IO.File]::WriteAllText((Join-Path $AutoDir 'prompt.cmd'), "@if not exist `"%~dp0..\..\chat-sync-auto\warn\*.txt`" exit /b 0`r`n@`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0claude-chats-sync.ps1`" hook`r`n")
    # Last: Claude Code only sees a plugin when this file is there.
    [IO.File]::WriteAllText((Join-Path $AutoDir '.claude-plugin\plugin.json'), ('{{ "name": "chat-sync-auto", "version": "{0}.0", "description": "Automatic sync of claude-chat-sync: sends shared chats to Drive after each reply. Turn it off with: claude-chats-sync auto off" }}' -f $ToolVersion))
}

function Update-AutoSync {
    # After push or pull: automatic sync has its own copy of the tool, so bring that up to date too.
    $v = Get-AutoVersion
    if (-not $v -or $v -ge [version]$ToolVersion) { return }
    Install-AutoSync
    Write-Host "  Automatic sync now uses version $ToolVersion too." -ForegroundColor DarkGray
}

function Get-LastAutoSync {
    # The newest line of the log that says something was sent, or ''.
    $log = Join-Path $AutoState 'log.txt'
    if (-not (Test-Path -LiteralPath $log)) { return '' }
    return [string](@([IO.File]::ReadAllLines($log)) | Where-Object { $_ -match '  Sent to Drive: ' } | Select-Object -Last 1)
}

function Invoke-Auto {
    $on = [bool](Get-AutoVersion)
    if ($Mode -notin '', 'on', 'off', 'status') { throw "Unknown: auto $Mode. Use auto on, auto off or auto status." }
    if ($Mode -in '', 'status') {
        Write-Host ''
        if ($on) {
            Write-Host "  Automatic sync is ON on this computer (version $(Get-AutoVersion))." -ForegroundColor Green
            $log = Join-Path $AutoState 'log.txt'
            if (Test-Path -LiteralPath $log) {
                Write-Host '  Last entries of its log:' -ForegroundColor DarkGray
                [IO.File]::ReadAllLines($log) | Select-Object -Last 5 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            } else { Write-Host '  It has not sent anything yet.' -ForegroundColor DarkGray }
        } else {
            Write-Host '  Automatic sync is OFF on this computer.'
            Write-Host '  When it is on, every chat you share goes to Drive by itself after each reply. It never shares a new chat,' -ForegroundColor DarkGray
            Write-Host '  never pulls, and tells you when you open a chat that has newer messages on Drive.' -ForegroundColor DarkGray
        }
        if ($Mode -eq 'status') { return }
        Write-Host ''
        $ans = Read-Answer ('  Turn it {0}? (y/N)' -f $(if ($on) { 'off' } else { 'on' }))
        if ($ans -notmatch '^(y|yes)$') { return }
        $Mode = if ($on) { 'off' } else { 'on' }
    }
    Write-Host ''
    if ($Mode -eq 'on') {
        $root = Resolve-DriveRoot
        if ($DriveRoot) { Set-Content -LiteralPath $ConfigFile -Value $root }   # the hooks run without this option
        Install-AutoSync
        Write-Host '  Automatic sync is now ON on this computer.' -ForegroundColor Green
        Write-Host '  It starts with the chats you open from now on: reload VS Code, or start claude again.'
        Write-Host '  Turn it on once on your other computers too.'
        return
    }
    if (Test-Path -LiteralPath $AutoDir) { Remove-Item -LiteralPath $AutoDir -Recurse -Force }
    if (Test-Path -LiteralPath $AutoState) { Remove-Item -LiteralPath $AutoState -Recurse -Force }
    Write-Host '  Automatic sync is now OFF on this computer. Push still works as before.'
}

# ---------- delete ----------

function Get-ChatSize([System.IO.FileInfo]$File) {
    # The chat and its folder (sub-agent chats, large tool outputs).
    [long]$n = $File.Length
    $sub = Join-Path $File.DirectoryName $File.BaseName
    if (Test-Path -LiteralPath $sub -PathType Container) { $n += [long](Get-ChildItem -LiteralPath $sub -Recurse -File -Force | Measure-Object Length -Sum).Sum }
    return $n
}

function Get-AllChats([string]$DriveChats) {
    # Every chat on Drive and on this laptop, biggest first. A chat can be in more than one project: all its files count.
    $byId = @{}
    $places = @(Get-ChildItem -LiteralPath $DriveChats -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '_sync-tool' } | ForEach-Object { , @('Drive', $_) })
    $places += @(Get-ChildItem -LiteralPath $ClaudeProjects -Directory -ErrorAction SilentlyContinue | ForEach-Object { , @('Laptop', $_) })
    foreach ($p in $places) {
        foreach ($f in (Get-ChildItem -LiteralPath $p[1].FullName -Filter *.jsonl -File -ErrorAction SilentlyContinue)) {
            $c = $byId[$f.BaseName]
            if (-not $c) { $c = [pscustomobject]@{ Id = $f.BaseName; Drive = @(); Laptop = @(); DriveSize = [long]0; LaptopSize = [long]0; Title = ''; Project = ''; Time = $null }; $byId[$f.BaseName] = $c }
            if ($p[0] -eq 'Drive') { $c.Drive += $f; $c.DriveSize += Get-ChatSize $f } else { $c.Laptop += $f; $c.LaptopSize += Get-ChatSize $f }
        }
    }
    return @($byId.Values | Sort-Object { [Math]::Max($_.DriveSize, $_.LaptopSize) } -Descending)
}

function Add-ChatDetails($Row) {
    # Name, project and last message: read only for the chats that are shown.
    if ($Row.Title) { return }
    $f = @($Row.Laptop + $Row.Drive | Sort-Object Length -Descending)[0]
    $info = Get-ChatInfo $f.FullName
    $Row.Title = $info.Title
    $Row.Time = Get-ChatTime $f
    if ($Row.Drive) { $Row.Project = (@($Row.Drive | ForEach-Object { $_.Directory.Name }) -join ', ') }
    elseif ($info.Cwd) { $Row.Project = Get-PathLeaf $info.Cwd }
    else { $Row.Project = $f.Directory.Name }
}

function Get-LostMessages($Row, [bool]$FromDrive, [bool]$FromLaptop) {
    # What would be gone for good from Drive and this laptop, in words, or '' when a full copy stays.
    $keep = @(); $gone = @()
    if ($FromDrive) { $gone += $Row.Drive } else { $keep += $Row.Drive }
    if ($FromLaptop) { $gone += $Row.Laptop } else { $keep += $Row.Laptop }
    if (-not $keep) {
        if (-not $FromLaptop) { return 'not on this laptop: this may be the only copy' }
        if (-not $FromDrive) { return 'not on Drive: this may be the only copy' }
        return 'no copy stays on Drive or this laptop'
    }
    foreach ($g in $gone) {
        $covered = $false
        foreach ($k in $keep) { if ((Get-SyncState $g.FullName $k.FullName) -in 'same', 'older') { $covered = $true; break } }
        if (-not $covered) { return 'has messages that the copy you keep does not have' }
    }
    return ''
}

function Remove-ChatFiles([System.IO.FileInfo]$File, [bool]$Recycle) {
    $sub = Join-Path $File.DirectoryName $File.BaseName
    $hasSub = Test-Path -LiteralPath $sub -PathType Container
    if ($Recycle) {
        # First, whether another program has it open: Windows would show a window about that, and wait.
        [IO.File]::Open($File.FullName, 'Open', 'ReadWrite', 'None').Dispose()
        Add-Type -AssemblyName Microsoft.VisualBasic
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($File.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin')
        if ($hasSub) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($sub, 'OnlyErrorDialogs', 'SendToRecycleBin') }
        return
    }
    Remove-Item -LiteralPath $File.FullName -Force
    if ($hasSub) { Remove-Item -LiteralPath $sub -Recurse -Force }
    if (-not (Get-ChildItem -LiteralPath $File.DirectoryName -Force | Select-Object -First 1)) { Remove-Item -LiteralPath $File.DirectoryName -Force }
}

function Write-ChatTable([object[]]$Rows, [int]$From, [int]$To) {
    for ($i = $From; $i -lt $To; $i++) {
        $r = $Rows[$i]; Add-ChatDetails $r
        $d = '-'; if ($r.Drive) { $d = Format-Size $r.DriveSize }
        $l = '-'; if ($r.Laptop) { $l = Format-Size $r.LaptopSize }
        $tag = $r.Id.Substring(0, [Math]::Min(8, $r.Id.Length)); if ($r.Id -eq $env:CLAUDE_CODE_SESSION_ID) { $tag += '  < this chat' }
        Write-Host ('  {0,3}) {1,9}  {2,9}  {3:dd MMM HH:mm}  {4}  ' -f ($i + 1), $d, $l, $r.Time, $r.Title) -NoNewline
        Write-Host ('({0})  {1}' -f $r.Project, $tag) -ForegroundColor DarkGray
    }
}

function Invoke-Delete {
    # Pick chats and delete them from Drive, from this laptop, or from both. Says so when the last copy would go.
    $driveChats = Join-Path (Resolve-DriveRoot) 'claude-chats'
    $rows = @(Get-AllChats $driveChats)
    if ($rows.Count -eq 0) { Write-Host 'No chats on Drive or on this laptop.'; return }

    if ($Chat) {
        $picked = @()
        foreach ($want in ($Chat -split '[,\s]+' | Where-Object { $_ })) {
            $hits = @($rows | Where-Object { $_.Id -like "$want*" })
            if ($hits.Count -eq 0) { throw "No chat has an id starting with '$want'." }
            if ($hits.Count -gt 1) { throw "'$want' is the start of $($hits.Count) chat ids. Give more of the id." }
            if ($picked -notcontains $hits[0]) { $picked += $hits[0] }
        }
    } else {
        $onDrive = @($rows | Where-Object { $_.Drive }); $onLaptop = @($rows | Where-Object { $_.Laptop })
        Write-Host ''
        Write-Host '  Your chats, biggest first' -ForegroundColor Cyan
        Write-Host ('  Google Drive: {0} chats, {1}     This laptop: {2} chats, {3}' -f $onDrive.Count, (Format-Size ($onDrive | Measure-Object DriveSize -Sum).Sum),
            $onLaptop.Count, (Format-Size ($onLaptop | Measure-Object LaptopSize -Sum).Sum)) -ForegroundColor DarkGray
        Write-Host ''
        Write-Host '           Drive     Laptop  last message' -ForegroundColor DarkGray
        $shown = 0
        while ($true) {
            $next = [Math]::Min($rows.Count, $shown + 20)
            Write-ChatTable $rows $shown $next
            $shown = $next
            Write-Host ''
            $more = ''; if ($shown -lt $rows.Count) { $more = ', m for more' }
            $ans = Read-Answer "Numbers of the chats to DELETE (e.g. 1,3 or 2-4)$more, or press Enter to cancel"
            if ($ans -ne 'm' -or -not $more) { break }
        }
        if (-not $ans) { Write-Host 'Nothing deleted.'; return }
        $picked = @(ConvertFrom-Pick $ans $shown | ForEach-Object { $rows[$_ - 1] })
    }

    $where = $From
    if (-not $where) {
        if ($Yes) { throw 'Say where to delete from: -From drive, here or both.' }
        Write-Host ''
        Write-Host 'Delete from:   1) Google Drive   2) this laptop   3) both'
        $where = @{ '1' = 'drive'; '2' = 'laptop'; '3' = 'both' }[(Read-Answer 'Number, or press Enter to cancel')]
        if (-not $where) { Write-Host 'Nothing deleted.'; return }
    }
    if ($where -eq 'here') { $where = 'laptop' }
    if ($where -notin 'drive', 'laptop', 'both') { throw "Unknown place '$where'. Use drive, here or both." }
    $fromDrive = $where -ne 'laptop'; $fromLaptop = $where -ne 'drive'

    Write-Host ''
    $plan = @(); $risky = 0; [long]$total = 0
    foreach ($r in $picked) {
        Add-ChatDetails $r
        $d = $fromDrive -and $r.Drive.Count -gt 0; $l = $fromLaptop -and $r.Laptop.Count -gt 0
        $name = "$($r.Title)  ($($r.Project))"
        if ($l) {
            # Claude Code would write an open chat's file again, with only the new part in it.
            $mins = ((Get-Date) - ($r.Laptop | Sort-Object LastWriteTime -Descending)[0].LastWriteTime).TotalMinutes
            if ($r.Id -eq $env:CLAUDE_CODE_SESSION_ID -or $mins -lt 10) {
                Write-Host "  Skipped: $name - it looks open in Claude Code. Close it, wait 10 minutes, and try again." -ForegroundColor Yellow
                continue
            }
        }
        if (-not $d -and -not $l) { Write-Host "  Skipped: $name - it isn't there." -ForegroundColor Yellow; continue }
        $size = [long]0; $places = @()
        if ($d) { $size += $r.DriveSize; $places += 'Google Drive' }
        if ($l) { $size += $r.LaptopSize; $places += 'this laptop' }
        $lost = Get-LostMessages $r $d $l
        $line = '  {0}: {1,9} from {2}' -f $name, (Format-Size $size), ($places -join ' and ')
        if ($lost) { $risky++; Write-Host $line -ForegroundColor Red; Write-Host "      CAREFUL: $lost" -ForegroundColor Red }
        else { Write-Host $line }
        $plan += [pscustomobject]@{ Row = $r; Drive = $d; Laptop = $l; Lost = $lost }
        $total += $size
    }
    if (-not $plan) { Write-Host ''; Write-Host 'Nothing deleted.'; return }

    Write-Host ''
    if ($Yes) {
        if ($risky) { Write-Host "Nothing deleted: $risky of these would lose messages. To do that, run delete yourself and confirm it there." -ForegroundColor Yellow; return }
    } elseif ($risky) {
        $ans = Read-Answer "Messages would be lost (see CAREFUL). To delete anyway, type DELETE ($(Format-Size $total))"
        if ($ans -cne 'DELETE') { Write-Host 'Nothing deleted.'; return }
    } else {
        $ans = Read-Answer "Delete $($plan.Count) chat(s), $(Format-Size $total)? (y/N)"
        if ($ans -notmatch '^(y|yes)$') { Write-Host 'Nothing deleted.'; return }
    }

    Write-Host ''
    foreach ($p in $plan) {
        if ($p.Drive) { $p.Row.Drive | ForEach-Object { Remove-ChatFiles $_ $false } }
        if ($p.Laptop) {
            $p.Row.Laptop | ForEach-Object { Remove-ChatFiles $_ $true }
            # Still on Drive: remember, or the next pull brings it straight back.
            if (-not $p.Drive -and $p.Row.Drive -and (Get-DeletedHere) -notcontains $p.Row.Id) { Add-Content -LiteralPath $DeletedFile -Value $p.Row.Id }
        }
        Write-Host "  Deleted: $($p.Row.Title)" -ForegroundColor Green
    }
    Write-Host ''
    if ($plan | Where-Object { $_.Drive }) {
        Write-Host "  Google Drive keeps deleted files in its Trash for 30 days, and they use your storage until then."
        Write-Host '  To free the space now, or to get a chat back: https://drive.google.com/drive/trash'
        Write-Host '  Your other computers keep their own copies of these chats.'
    }
    if ($plan | Where-Object { $_.Laptop }) { Write-Host "  This laptop's copies are in the Recycle Bin: empty it to free the space." }
}

function Get-DeletedHere {
    # Ids of chats deleted from this laptop but kept on Drive: pull leaves them there.
    if (Test-Path -LiteralPath $DeletedFile) { return @(Get-Content -LiteralPath $DeletedFile | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
}

# ---------- main ----------

if (-not $Action) { $Action = Read-Answer 'Type push (send chats to Drive) or pull (get chats from Drive)' }
if ($Action -eq 'hook') { Invoke-Hook; exit 0 }   # called by Claude Code, see "automatic sync"
if ($Action -in 'push', 'pull', 'auto', 'delete') { Write-Host "claude-chat-sync $ToolVersion" -ForegroundColor DarkGray }   # status shows it in its heading
switch ($Action.ToLower()) {
    'push'   { Invoke-Push }
    'pull'   { Invoke-Pull }
    'status' { Invoke-Status }
    'auto'   { Invoke-Auto }
    'delete' { Invoke-Delete }
    default  { throw "Unknown action '$Action'. Use push, pull, status, auto or delete." }
}
if ($Action -in 'push', 'pull') { Update-AutoSync }
