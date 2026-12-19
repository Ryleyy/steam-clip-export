<#
.SYNOPSIS
    Removes the scheduled task. -RemoveState also deletes the state, name cache and log.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Steam Clip Export',
    [switch]$RemoveState
)
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed task '$TaskName'."
} else {
    Write-Host "Task '$TaskName' not found."
}
if ($RemoveState) {
    $state = Join-Path $env:LOCALAPPDATA 'SteamClipExport'
    Remove-Item -LiteralPath $state -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "Removed $state (clips already exported will be exported again if you reinstall)."
}
