<#
.SYNOPSIS
    Remove the LogiBatteryAlert scheduled task (leaves logs/state in place).
#>
[CmdletBinding()]
param()

$TaskName = 'LogiBatteryAlert'
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "Removed scheduled task '$TaskName'."
Write-Host "Script and logs remain under: $(Join-Path $env:LOCALAPPDATA 'LogiBatteryAlert')"
