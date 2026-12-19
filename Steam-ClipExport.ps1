<#
.SYNOPSIS
    Exports Steam Game Recording clips to MP4 (lossless remux, no re-encode).

.DESCRIPTION
    Finds Steam's clip folders, rebuilds each new clip from its DASH (.m4s) segments,
    names it after the game, and writes it to a destination folder (local or SMB).
    Each clip is exported once; progress is tracked in a state file.

    Settings come from config.json next to this script. Any parameter passed on the
    command line overrides the config file.

.EXAMPLE
    .\Steam-ClipExport.ps1
    .\Steam-ClipExport.ps1 -Destination "D:\Clips" -ClipsRoot "E:\SteamRecordings"
    .\Steam-ClipExport.ps1 -RenameExisting -RenamePath "D:\Clips"
#>

[CmdletBinding()]
param(
    [string]  $ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string[]]$ClipsRoot,
    [string]  $Destination,
    [int]     $SettleMinutes = -1,
    [string]  $NameFormat,
    [string]  $DateFormat,
    [switch]  $RenameExisting,
    [string]  $RenamePath
)

$ErrorActionPreference = 'Stop'

# --- Config ----------------------------------------------------------------
$config = [ordered]@{
    Destination   = ''
    ClipsRoot     = @()
    SettleMinutes = 2
    NameFormat    = '{game} {date}'          # tokens: {game} {appid} {date}
    DateFormat    = 'yyyy-MM-dd HH-mm-ss'
    GameSubfolder = $false                   # put each game's clips in its own folder
    StateDir      = '%LOCALAPPDATA%\SteamClipExport'
}
if (Test-Path -LiteralPath $ConfigPath) {
    $json = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    foreach ($p in $json.PSObject.Properties) { if ($config.Contains($p.Name)) { $config[$p.Name] = $p.Value } }
}
if ($PSBoundParameters.ContainsKey('ClipsRoot'))   { $config.ClipsRoot     = $ClipsRoot }
if ($PSBoundParameters.ContainsKey('Destination')) { $config.Destination   = $Destination }
if ($SettleMinutes -ge 0)                          { $config.SettleMinutes = $SettleMinutes }
if ($NameFormat)                                   { $config.NameFormat    = $NameFormat }
if ($DateFormat)                                   { $config.DateFormat    = $DateFormat }

$workDir   = [Environment]::ExpandEnvironmentVariables($config.StateDir)
$stateFile = Join-Path $workDir 'exported.txt'
$logFile   = Join-Path $workDir 'export.log'
$tempRoot  = Join-Path $workDir 'temp'
$nameCache = Join-Path $workDir 'appnames.json'
New-Item -ItemType Directory -Path $workDir, $tempRoot -Force | Out-Null

# --- Helpers ---------------------------------------------------------------
function Write-Log([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    Add-Content -LiteralPath $logFile -Value $line
    Write-Verbose $line
}

# Keep the log from growing forever (~1 MB)
if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 1MB) {
    Move-Item -LiteralPath $logFile "$logFile.old" -Force
}

function Join-BinaryFiles([string[]]$Files, [string]$OutFile) {
    $out = [IO.File]::Create($OutFile)
    try {
        foreach ($f in $Files) {
            $in = [IO.File]::OpenRead($f)
            try { $in.CopyTo($out) } finally { $in.Dispose() }
        }
    } finally { $out.Dispose() }
}

function Repair-Name([string]$Name) {
    if (-not $Name) { return $Name }
    # Undo UTF-8-read-as-Windows-1252 mojibake (garbled trademark symbols etc.)
    if ($Name -match '[\u00C3\u00C2\u00E2]') {
        try {
            $fixed = [Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(1252).GetBytes($Name))
            if ($fixed -notmatch '\uFFFD') { $Name = $fixed }
        } catch {}
    }
    # Drop trademark/copyright symbols and tidy spacing
    $Name = $Name -replace '[\u2122\u00AE\u00A9\u2120]', ''
    ($Name -replace '\s{2,}', ' ').Trim()
}

function Get-SafeName([string]$Name) {
    $invalid = [IO.Path]::GetInvalidFileNameChars() -join ''
    ($Name -replace "[$([regex]::Escape($invalid))]", '').Trim().TrimEnd('.')
}

# --- Steam install ---------------------------------------------------------
$steamPath = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
if (-not $steamPath) {
    $steamPath = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath
}
if ($steamPath) { $steamPath = $steamPath -replace '/', '\' }

# --- Game names: local manifests -> non-Steam shortcuts -> store API (cached) ---
$gameNames = @{}
if ($steamPath) {
    $libraries = @($steamPath)
    $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $libraries += [regex]::Matches((Get-Content -LiteralPath $vdf -Raw -Encoding UTF8), '"path"\s+"(.+?)"') |
                      ForEach-Object { $_.Groups[1].Value -replace '\\\\', '\' }
    }
    foreach ($lib in ($libraries | Select-Object -Unique)) {
        Get-ChildItem (Join-Path $lib 'steamapps') -Filter 'appmanifest_*.acf' -ErrorAction SilentlyContinue | ForEach-Object {
            $acf  = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8
            $id   = [regex]::Match($acf, '"appid"\s+"(\d+)"').Groups[1].Value
            $name = [regex]::Match($acf, '"name"\s+"(.+?)"').Groups[1].Value
            if ($id -and $name) { $gameNames[$id] = $name }
        }
    }

    # Non-Steam games added as shortcuts: clips use the 64-bit game ID ((appid << 32) | 0x02000000)
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    Get-ChildItem (Join-Path $steamPath 'userdata\*\config\shortcuts.vdf') -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $raw = $latin1.GetString([IO.File]::ReadAllBytes($_.FullName))
            foreach ($m in [regex]::Matches($raw, '(?is)\x02appid\x00(.{4}).*?\x01appname\x00([^\x00]*)\x00')) {
                $short  = [BitConverter]::ToUInt32($latin1.GetBytes($m.Groups[1].Value), 0)
                $gameId = ([uint64]$short -shl 32) -bor [uint64]0x02000000
                $name   = [Text.Encoding]::UTF8.GetString($latin1.GetBytes($m.Groups[2].Value))
                if ($name) { $gameNames["$gameId"] = $name; $gameNames["$short"] = $name }
            }
        } catch { Write-Log "Could not read $($_.FullName): $($_.Exception.Message)" }
    }
}

$cache = @{}
if (Test-Path -LiteralPath $nameCache) {
    try {
        (Get-Content -LiteralPath $nameCache -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties |
            ForEach-Object { $cache[$_.Name] = $_.Value }
    } catch {}
}

function Resolve-GameName([string]$AppId) {
    if ($gameNames.ContainsKey($AppId)) { return Repair-Name $gameNames[$AppId] }
    if ($cache.ContainsKey($AppId))     { return Repair-Name $cache[$AppId] }
    if ([decimal]$AppId -le [uint32]::MaxValue) {
        try {
            # Decode raw bytes as UTF-8; Windows PowerShell otherwise garbles symbols
            $resp = Invoke-WebRequest "https://store.steampowered.com/api/appdetails?appids=$AppId&filters=basic" -TimeoutSec 10 -UseBasicParsing
            $ms   = New-Object IO.MemoryStream
            $resp.RawContentStream.Position = 0
            $resp.RawContentStream.CopyTo($ms)
            $r     = [Text.Encoding]::UTF8.GetString($ms.ToArray()) | ConvertFrom-Json
            $entry = $r.PSObject.Properties[$AppId].Value
            if ($entry.success -and $entry.data.name) {
                $clean = Repair-Name $entry.data.name
                $cache[$AppId] = $clean
                $cache | ConvertTo-Json | Set-Content -LiteralPath $nameCache -Encoding UTF8
                return $clean
            }
        } catch { Write-Log "Store lookup failed for $AppId : $($_.Exception.Message)" }
    }
    return $null   # not cached, so it is retried next run
}

function Format-ClipName([string]$AppId, [datetime]$Stamp) {
    $game = Resolve-GameName $AppId
    if (-not $game) { $game = "App $AppId" }
    $name = $config.NameFormat.Replace('{game}', $game).Replace('{appid}', $AppId).Replace('{date}', $Stamp.ToString($config.DateFormat))
    [pscustomobject]@{ Game = (Get-SafeName $game); Base = (Get-SafeName $name) }
}

# --- One-off: rename already-exported files ---------------------------------
if ($RenameExisting) {
    if (-not $RenamePath) { $RenamePath = $config.Destination }
    if (-not $RenamePath) { throw 'Give -RenamePath or set Destination in config.json.' }
    $renamed = 0
    foreach ($f in Get-ChildItem -LiteralPath $RenamePath -Filter '*.mp4' -File) {
        $m = [regex]::Match($f.Name, '^App (\d+) (.+)$')
        if ($m.Success) {
            $name = Resolve-GameName $m.Groups[1].Value
            if (-not $name) { Write-Log "Rename: no name for $($m.Groups[1].Value), left $($f.Name)"; continue }
            $newName = Get-SafeName "$name $($m.Groups[2].Value)"
        } else {
            $newName = Get-SafeName (Repair-Name $f.Name)
        }
        if (-not $newName -or $newName -ceq $f.Name) { continue }
        if (Test-Path -LiteralPath (Join-Path $RenamePath $newName)) { Write-Log "Rename: $newName exists, skipped"; continue }
        Rename-Item -LiteralPath $f.FullName -NewName $newName
        Write-Log "Renamed $($f.Name) -> $newName"
        $renamed++
    }
    Write-Log "Rename complete in $RenamePath | renamed: $renamed"
    exit 0
}

# --- Clip folder discovery -------------------------------------------------
function Find-ClipsRoots {
    $found = New-Object System.Collections.Generic.List[string]
    $add = {
        param($p)
        if (-not $p) { return }
        $p = $p.TrimEnd('\')
        $clips = if ((Split-Path $p -Leaf) -eq 'clips') { $p } else { Join-Path $p 'clips' }
        if ((Test-Path -LiteralPath $clips -PathType Container) -and -not $found.Contains($clips)) { $found.Add($clips) }
    }

    if ($steamPath) {
        # Default location
        Get-ChildItem (Join-Path $steamPath 'userdata\*\gamerecordings') -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { & $add $_.FullName }

        # Custom recording folder: check every absolute path in Steam's config files for a clips folder
        $cfgFiles = @(Get-ChildItem (Join-Path $steamPath 'userdata\*\config\localconfig.vdf') -ErrorAction SilentlyContinue) +
                    @(Get-Item (Join-Path $steamPath 'config\config.vdf') -ErrorAction SilentlyContinue)
        foreach ($cf in $cfgFiles | Where-Object { $_ }) {
            $text = Get-Content -LiteralPath $cf.FullName -Raw -Encoding UTF8
            foreach ($m in [regex]::Matches($text, '"([A-Za-z]:(?:\\\\|/)[^"]*)"')) {
                $path = $m.Groups[1].Value -replace '\\\\', '\' -replace '/', '\'
                if (Test-Path -LiteralPath $path -PathType Container) { & $add $path }
            }
        }
    }
    # Only keep folders that actually hold clips
    $found | Where-Object { Get-ChildItem -LiteralPath $_ -Directory -Filter 'clip_*' -ErrorAction SilentlyContinue | Select-Object -First 1 }
}

$roots = @()
if ($config.ClipsRoot -and @($config.ClipsRoot).Count -gt 0) {
    $roots = @($config.ClipsRoot | ForEach-Object {
        $p   = [Environment]::ExpandEnvironmentVariables($_)
        $sub = Join-Path $p 'clips'
        if (Test-Path -LiteralPath $sub -PathType Container) { $sub } else { $p }
    })
} else {
    $roots = @(Find-ClipsRoots)
}
if ($roots.Count -eq 0) { Write-Log 'No Steam clips folder found. Set ClipsRoot in config.json.'; exit 0 }

# --- Prereqs ---------------------------------------------------------------
if (-not $config.Destination) { Write-Log 'ERROR: Destination not set (config.json or -Destination).'; exit 1 }
$dest = [Environment]::ExpandEnvironmentVariables($config.Destination)

$ffmpeg = (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue).Source
if (-not $ffmpeg) { Write-Log 'ERROR: ffmpeg not found on PATH (winget install Gyan.FFmpeg).'; exit 1 }

if (-not (Test-Path -LiteralPath $dest)) {
    try { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
    catch { Write-Log "Destination unreachable ($dest) - will retry next run."; exit 0 }
}

Write-Log "Loaded $($gameNames.Count) local game names, $($cache.Count) cached store names."

# --- Process clips ---------------------------------------------------------
$done = @{}
if (Test-Path -LiteralPath $stateFile) { Get-Content -LiteralPath $stateFile | ForEach-Object { $done[$_] = $true } }
$cutoff = (Get-Date).AddMinutes(-[int]$config.SettleMinutes)
$exported = 0; $failed = 0; $skipped = 0

foreach ($root in $roots) {
    foreach ($clip in Get-ChildItem -LiteralPath $root -Directory -Filter 'clip_*') {
        if ($done.ContainsKey($clip.Name)) { continue }

        $newest = Get-ChildItem -LiteralPath $clip.FullName -Recurse -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $newest -or $newest.LastWriteTime -gt $cutoff) { $skipped++; continue }

        # Folder format: clip_<appid>_<yyyyMMdd>_<HHmmss>
        $m = [regex]::Match($clip.Name, '^clip_(\d+)_(\d{8})_(\d{6})')
        if (-not $m.Success) { Write-Log "Skipping unrecognized folder $($clip.Name)"; continue }
        $appId = $m.Groups[1].Value
        $stamp = [datetime]::ParseExact($m.Groups[2].Value + $m.Groups[3].Value, 'yyyyMMddHHmmss', $null)
        $names = Format-ClipName $appId $stamp

        $outDir = if ($config.GameSubfolder) { Join-Path $dest $names.Game } else { $dest }
        if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

        $segments = @(Get-ChildItem -LiteralPath $clip.FullName -Recurse -Filter 'session.mpd' | ForEach-Object { $_.Directory })
        if ($segments.Count -eq 0) { Write-Log "No session.mpd in $($clip.Name) - skipping"; continue }

        $ok = $true
        for ($s = 0; $s -lt $segments.Count; $s++) {
            $segDir  = $segments[$s].FullName
            $suffix  = if ($segments.Count -gt 1) { " part$($s + 1)" } else { '' }
            $outName = "$($names.Base)$suffix.mp4"
            $tmpDir  = Join-Path $tempRoot ([guid]::NewGuid())
            New-Item -ItemType Directory -Path $tmpDir | Out-Null

            try {
                # Rebuild each stream: init segment + ordered chunks -> one fragmented MP4 per stream
                $inputs = @()
                foreach ($init in Get-ChildItem -LiteralPath $segDir -Filter 'init-stream*.m4s' | Sort-Object Name) {
                    $idx    = [regex]::Match($init.Name, 'init-stream(\d+)').Groups[1].Value
                    $chunks = Get-ChildItem -LiteralPath $segDir -Filter "chunk-stream$idx-*.m4s" |
                              Sort-Object { [int]([regex]::Match($_.Name, '-(\d+)\.m4s$').Groups[1].Value) }
                    $joined = Join-Path $tmpDir "stream$idx.mp4"
                    Join-BinaryFiles -Files (@($init.FullName) + @($chunks.FullName)) -OutFile $joined
                    $inputs += $joined
                }
                if ($inputs.Count -eq 0) { throw 'no streams found' }

                # Mux streams together, copy codecs (lossless), faststart for web playback
                $localOut = Join-Path $tmpDir 'out.mp4'
                $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y')
                foreach ($i in $inputs) { $ffArgs += @('-i', "`"$i`"") }
                for ($i = 0; $i -lt $inputs.Count; $i++) { $ffArgs += @('-map', "$i") }
                $ffArgs += @('-c', 'copy', '-movflags', '+faststart', "`"$localOut`"")

                $errFile = Join-Path $tmpDir 'ffmpeg.err'
                $p = Start-Process -FilePath $ffmpeg -ArgumentList $ffArgs -NoNewWindow -Wait -PassThru -RedirectStandardError $errFile
                if ($p.ExitCode -ne 0) { throw "ffmpeg exit $($p.ExitCode): $(Get-Content -LiteralPath $errFile -Raw)" }

                # Copy under a temp extension, then rename, so watchers never see a half-written file
                $final = Join-Path $outDir $outName
                if (Test-Path -LiteralPath $final) { $final = Join-Path $outDir "$($names.Base)$suffix $($clip.Name).mp4" }
                $partial = "$final.partial"
                Copy-Item -LiteralPath $localOut -Destination $partial -Force
                Rename-Item -LiteralPath $partial -NewName (Split-Path $final -Leaf) -Force
                Write-Log "Exported $($clip.Name) -> $final"
                $exported++
            }
            catch {
                $ok = $false
                $failed++
                Write-Log "FAILED $($clip.Name): $($_.Exception.Message)"
            }
            finally {
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        if ($ok) {
            Add-Content -LiteralPath $stateFile -Value $clip.Name
            $done[$clip.Name] = $true
        }
    }
}

Write-Log "Run complete. Roots: $($roots -join '; ') | exported: $exported | failed: $failed | still settling: $skipped"
