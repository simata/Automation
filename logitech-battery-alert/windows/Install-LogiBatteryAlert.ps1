<#
.SYNOPSIS
    Install the Logitech battery alert as a Scheduled Task that runs in your
    interactive session every N minutes (so toast notifications can appear).

.EXAMPLE
    .\Install-LogiBatteryAlert.ps1
    .\Install-LogiBatteryAlert.ps1 -Threshold 20 -IntervalMinutes 15
#>
[CmdletBinding()]
param(
    [int] $Threshold       = 15,
    [int] $IntervalMinutes = 30
)

$ErrorActionPreference = 'Stop'
$TaskName = 'LogiBatteryAlert'

$AppDir = Join-Path $env:LOCALAPPDATA 'LogiBatteryAlert'
New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
$Script = Join-Path $AppDir 'Logi-BatteryAlert.ps1'
Copy-Item -Path (Join-Path $PSScriptRoot 'Logi-BatteryAlert.ps1') -Destination $Script -Force

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ("-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`" -Threshold {1}" -f $Script, $Threshold)

# Fire at logon, and repeat forever every N minutes thereafter.
$triggerLogon = New-ScheduledTaskTrigger -AtLogOn
$triggerRepeat = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
    -RepetitionDuration ([TimeSpan]::MaxValue)

$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

# Run in the current user's interactive session so toasts are visible.
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action `
    -Trigger $triggerLogon, $triggerRepeat -Settings $settings -Principal $principal -Force | Out-Null

Write-Host "Installed scheduled task '$TaskName'."
Write-Host "  Script:    $Script"
Write-Host "  Threshold: ${Threshold}%   Interval: every ${IntervalMinutes} min"
Write-Host ""
Write-Host "Test it now:   powershell -ExecutionPolicy Bypass -File `"$Script`" -Test"
Write-Host "Check battery: powershell -ExecutionPolicy Bypass -File `"$Script`" -Status"
Write-Host ""
Write-Host "Make sure notifications are on: Settings > System > Notifications."
