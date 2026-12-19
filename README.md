# steam-clip-export

Automatically exports **Steam Game Recording** clips to normal MP4 files.

Steam stores clips as fragmented MPEG-DASH segments (`.m4s`) that only Steam can play.
This script rebuilds each clip into a single MP4 with ffmpeg (stream copy, no re-encode),
names it after the game, and drops it into a folder of your choice: a local folder,
a folder watched by an uploader, or an SMB share (e.g. a Fireshare `videos` folder).

## Features

- **Lossless and fast** - remux only, so quality is identical and CPU use is minimal.
- **Auto-detects clip folders** - Steam's default `userdata\<id>\gamerecordings`, and custom
  recording folders found in Steam's config. Override with `ClipsRoot` if needed.
- **Real game names** - from local Steam manifests, non-Steam shortcuts (`shortcuts.vdf`),
  then the Steam store API (cached). Trademark symbols and garbled characters are cleaned.
- **Exports each clip once** - tracked in a state file, so deleting an exported MP4
  (e.g. after an uploader picks it up) won't cause it to be recreated.
- **Safe for watchers** - files are written as `.partial` and renamed when complete.
- **Silent** - the scheduled task runs via `conhost --headless`, so no window flashes over games.

## Requirements

- Windows 10/11, Windows PowerShell 5.1 (built in) or PowerShell 7
- ffmpeg on PATH: `winget install --id Gyan.FFmpeg -e`

## Setup

```powershell
git clone https://github.com/<you>/steam-clip-export.git C:\Scripts\steam-clip-export
cd C:\Scripts\steam-clip-export
.\Install-Task.ps1          # first run creates config.json from the example
notepad config.json         # set Destination
.\Install-Task.ps1          # registers the scheduled task
```

If Windows blocks the scripts, run `Unblock-File *.ps1` in the folder.

Test a run manually and check the log:

```powershell
.\Steam-ClipExport.ps1 -Verbose
Get-Content "$env:LOCALAPPDATA\SteamClipExport\export.log" -Tail 20
```

The first run exports **every** existing clip. After that, only new ones.

## Configuration (`config.json`)

| Key | Default | Description |
|---|---|---|
| `Destination` | *(required)* | Output folder. Local path or UNC (`\\server\share\clips`). Env vars allowed. |
| `ClipsRoot` | `[]` (auto) | Steam recording folder(s), or their `clips` subfolder. Leave empty to auto-detect. |
| `SettleMinutes` | `2` | Skip clips modified in the last N minutes (still being written). |
| `NameFormat` | `{game} {date}` | Output name. Tokens: `{game}`, `{appid}`, `{date}`. |
| `DateFormat` | `yyyy-MM-dd HH-mm-ss` | .NET date format for `{date}`. |
| `GameSubfolder` | `false` | Put each game's clips in its own subfolder. |
| `StateDir` | `%LOCALAPPDATA%\SteamClipExport` | Where state, name cache and log are kept. |

Any setting can be overridden on the command line, e.g. `-Destination D:\Clips`.

## Renaming older exports

Fix files named `App <id> ...mp4` and clean garbled characters / trademark symbols in existing names:

```powershell
.\Steam-ClipExport.ps1 -RenameExisting -RenamePath "D:\Clips"
```

> If the folder is watched by a media server (Fireshare, Plex, ...), renamed files may be
> treated as new items and old share links can break.

## Files

| Path | Purpose |
|---|---|
| `%LOCALAPPDATA%\SteamClipExport\exported.txt` | Clip folders already exported. Delete a line to re-export that clip. |
| `%LOCALAPPDATA%\SteamClipExport\appnames.json` | Cached store names. |
| `%LOCALAPPDATA%\SteamClipExport\export.log` | Run log (rotates at 1 MB). |

## Uninstall

```powershell
.\Uninstall-Task.ps1              # remove the scheduled task
.\Uninstall-Task.ps1 -RemoveState # also delete state, cache and log
```

## Notes

- Codec is whatever Steam recorded (Settings > Game Recording). H.264 has the widest playback
  support, e.g. for inline Discord embeds; HEVC/AV1 clips may not play everywhere.
- A clip that spans two recording sessions is exported as `part1` / `part2`.
- Run the task as the user who is signed in, so it can use their saved SMB credentials.
