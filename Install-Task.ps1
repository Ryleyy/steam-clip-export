<#
.SYNOPSIS
    Registers a scheduled task that runs Steam-ClipExport.ps1 at logon and every N minutes.
    Run in a normal (non-admin) PowerShell window, as the user who plays games.
#>
[CmdletBinding()]
param(
    [int]   $IntervalMinutes = 10,
    [string]$TaskName = 'Steam Clip Export'
)
$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'Steam-ClipExport.ps1'
$config = Join-Path $PSScriptRoot 'config.json'

if (-not (Test-Path -LiteralPath $config)) {
    Copy-Item (Join-Path $PSScriptRoot 'config.example.json') $config
    Write-Host "Created $config - set Destination (and ClipsRoot if auto-detect misses it), then run this again." -ForegroundColor Yellow
    exit 1
}
if (-not (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue)) {
    Write-Host 'ffmpeg not found on PATH. Install it with: winget install --id Gyan.FFmpeg -e' -ForegroundColor Yellow
    Write-Host 'Then open a new PowerShell window and run this again.'
    exit 1
}

# conhost --headless runs with no window, so nothing flashes over a fullscreen game
$arg = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`""
$action   = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $arg -WorkingDirectory $PSScriptRoot
$triggers = @(
    New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings `
    -Description 'Exports new Steam Game Recording clips to MP4.' | Out-Null

Write-Host "Registered '$TaskName' (at logon + every $IntervalMinutes min) running $script" -ForegroundColor Green
Write-Host "Log: $env:LOCALAPPDATA\SteamClipExport\export.log"
