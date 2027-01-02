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

  Usage:  claude-chats-sync.ps1 push|pull|status [-Project <project folder>] [-DriveRoot <My Drive folder>]
          claude-chats-sync.ps1 push -Chat current|<chat id>     (one chat, no questions)
          claude-chats-sync.ps1 push -All                        (every shared chat, no questions)
#>
param(
    [Parameter(Position = 0)][string]$Action,
    [string]$Project,      # the code folder, e.g. C:\code\my-app
    [string]$DriveRoot,    # the Google Drive "My Drive" folder (any synced folder works: OneDrive, Dropbox...)
    [string]$Pick,         # push only: chat numbers to add, e.g. "1,3" or "2-4"; "none" to add nothing
    [switch]$UseDrive,     # pull only: when a chat was continued on both computers, take the Drive copy without asking
    [string]$Chat,         # push only: one chat: "current" (the Claude Code session this runs in) or an id, or its start
    [switch]$All,          # push only: update every shared chat and stop
    [switch]$UseLaptop     # push only: when a chat was continued on both computers, replace the Drive copy without asking
)

$ErrorActionPreference = 'Stop'
$ClaudeHome     = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
$ClaudeProjects = Join-Path $ClaudeHome 'projects'
$ConfigFile     = Join-Path $ClaudeHome 'chat-sync-drive.txt'
$SkipFile       = Join-Path $ClaudeHome 'chat-sync-skip.txt'   # Drive projects pull should never ask about
$NoQuestions    = [bool]($Chat -or $All)                        # for scripts and Claude Code: never wait for an answer
$ToolVersion    = '1.7'   # the release. Raise it with every change, here and in the .sh: push won't put an older tool over a newer one

# ---------- helpers ----------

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
    $ans = ([string](Read-Host 'Number')).Trim()
    if ($ans -eq '0') {
        $p = ([string](Read-Host 'Project folder path')).Trim().Trim('"')
        return New-LocalProject $p
    }
    $row = $rows | Where-Object { [string]$_.N -eq $ans } | Select-Object -First 1
    if (-not $row) { throw "No project number $ans." }
    # Use the folder that was listed, not one rebuilt from the path (the path may come from another computer).
    return [pscustomobject]@{ Dir = $row.Dir; Label = (Get-PathLeaf $row.Path); Path = $row.Path }
}

function Resolve-DriveRoot {
    if ($DriveRoot) {
        if (-not (Test-Path -LiteralPath $DriveRoot)) { throw "Folder not found: $DriveRoot" }
        return $DriveRoot
    }
    if (Test-Path -LiteralPath $ConfigFile) {
        $saved = (Get-Content -LiteralPath $ConfigFile -Raw).Trim()
        if ($saved -and (Test-Path -LiteralPath $saved)) { return $saved }
    }
    $cands = @()
    foreach ($d in (Get-PSDrive -PSProvider FileSystem)) { $cands += (Join-Path $d.Root 'My Drive') }
    $cands += (Join-Path $env:USERPROFILE 'My Drive')
    $cands += (Join-Path $env:USERPROFILE 'Google Drive\My Drive')
    $cands += (Join-Path $env:USERPROFILE 'Google Drive')
    $found = $cands | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $found) {
        Write-Host ''
        Write-Host 'Google Drive folder not found. Install "Google Drive for desktop" and sign in,' -ForegroundColor Yellow
        Write-Host 'or paste the path of your Drive folder (the one called "My Drive").' -ForegroundColor Yellow
        $found = ([string](Read-Host 'My Drive folder')).Trim().Trim('"')
        if (-not $found -or -not (Test-Path -LiteralPath $found)) { throw "Folder not found: $found" }
    }
    Set-Content -LiteralPath $ConfigFile -Value $found
    Write-Host "Using Google Drive folder: $found" -ForegroundColor DarkGray
    return $found
}

function Read-FileStart([string]$Path, [long]$Count) {
    # The first $Count bytes. Shared read, so a chat that is open in Claude Code can still be read.
    $buf = New-Object byte[] ([int]$Count)
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $read = 0
        while ($read -lt $Count) {
            $r = $fs.Read($buf, $read, [int]$Count - $read)
            if ($r -le 0) { break }
            $read += $r
        }
    } finally { $fs.Dispose() }
    return , $buf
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

function Get-LastMessageTime([string]$Path) {
    # When the last message in a chat was sent, or $null if that can't be read. The file's own time
    # doesn't tell: just opening a chat in Claude Code changes it. Nor do the lines Claude Code adds by itself
    # when it reopens an interrupted chat (isMeta, <synthetic>).
    $size = (Get-Item -LiteralPath $Path).Length
    foreach ($count in 256KB, 4MB, 64MB) {   # from the end of the file; further back only when needed
        $lines = (Read-FileEnd $Path $count).Split([char]10)
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            if ($lines[$i] -cnotmatch '"type":"(user|assistant)"' -or
                $lines[$i].Contains('"isMeta":true') -or $lines[$i].Contains('"model":"<synthetic>"')) { continue }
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

function Get-SyncState([string]$From, [string]$To) {
    # Compares what is inside the two copies, not file times (an open chat keeps getting a new time).
    # A chat file only grows, so when one copy is the start of the other, the longer one is ahead.
    #   missing  = not at destination        same  = identical
    #   newer    = From is ahead             older = To is ahead
    #   diverged = continued on both computers since they last matched
    if (-not (Test-Path -LiteralPath $To)) { return 'missing' }
    $a = (Get-Item -LiteralPath $From).Length; $b = (Get-Item -LiteralPath $To).Length
    $n = [Math]::Min($a, $b)
    $sa = Read-FileStart $From $n; $sb = Read-FileStart $To $n
    if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$sa, [byte[]]$sb)) { return 'diverged' }
    if ($a -eq $b) { return 'same' }
    if ($a -gt $b) { return 'newer' }
    return 'older'
}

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
    else { $ans = ([string](Read-Host "  Replace the Drive copy with this laptop's? Drive's copy is backed up first. (y/N)")).Trim() }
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
            $ans = ([string](Read-Host 'Share a new chat too? Type y, or press Enter to finish')).Trim()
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
            'missing' { Copy-Chat $id $DriveDir $Local.Dir; $Result.Got += "  New:      $what" }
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
                else { $ans = ([string](Read-Host "  Replace this laptop's copy with the Drive copy? Yours is backed up first. (y/N)")).Trim() }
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
    $result = @{ Got = @(); NewerHere = @(); Same = 0 }
    $notNow = @()

    foreach ($dp in $driveProjects) {
        $local = Find-LocalForDriveProject $dp $driveProjects $localProjects
        if (-not $local) {
            if ($never -contains $dp.Name) { continue }
            $chats = @(Get-ChildItem -LiteralPath $dp.FullName -Filter *.jsonl -File)
            $from = Get-DriveProjectOrigin $dp
            Write-Host ''
            Write-Host ("New on Drive: {0}  ({1} chat(s), from {2} on the other computer)" -f $dp.Name, $chats.Count, $from) -ForegroundColor Cyan
            $ans = ([string](Read-Host '  Folder for it on this computer (Enter = not now, n = never ask again)')).Trim().Trim('"')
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

    $result = @{ Got = @(); NewerHere = @(); Same = 0 }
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

# ---------- main ----------

if (-not $Action) { $Action = ([string](Read-Host 'Type push (send chats to Drive) or pull (get chats from Drive)')).Trim() }
if ($Action -in 'push', 'pull') { Write-Host "claude-chat-sync $ToolVersion" -ForegroundColor DarkGray }   # status shows it in its heading
switch ($Action.ToLower()) {
    'push'   { Invoke-Push }
    'pull'   { Invoke-Pull }
    'status' { Invoke-Status }
    default  { throw "Unknown action '$Action'. Use push, pull or status." }
}
