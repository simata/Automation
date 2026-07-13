<#
.SYNOPSIS
    Alerts when a Logitech (or any Bluetooth LE) mouse battery is low — no
    Logitech Options/Options+ required.

.DESCRIPTION
    Reads the Bluetooth-LE battery level that Windows surfaces as a PnP device
    property, and shows a toast notification when it is at/below the threshold.

    Works for devices paired over Bluetooth. Devices on the Unifying USB
    receiver do NOT expose a battery level to Windows this way (that needs
    Logitech's HID++ protocol) — for those, keep Options+ running.

.EXAMPLE
    .\Logi-BatteryAlert.ps1 -Status      # print current battery
    .\Logi-BatteryAlert.ps1 -Test        # fire a test toast
    .\Logi-BatteryAlert.ps1 -Threshold 20
#>
[CmdletBinding()]
param(
    [int]    $Threshold    = 15,
    [string] $DeviceMatch  = 'MX Master|MX Anywhere|MX Ergo|MX Vertical|Logitech',
    [int]    $RealertDrop  = 5,
    [int]    $RealertHours = 6,
    [switch] $Status,
    [switch] $Test
)

$ErrorActionPreference = 'SilentlyContinue'

$StateDir  = Join-Path $env:LOCALAPPDATA 'LogiBatteryAlert'
$StateFile = Join-Path $StateDir 'state.txt'
$LogFile   = Join-Path $StateDir 'alert.log'
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

function Write-Log([string]$m) {
    "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m | Add-Content -Path $LogFile
}

function Get-MouseBattery {
    param([string]$Match)
    # Standard DEVPKEY for a device's battery level (GATT Battery Service, %).
    $batteryKey = '{104EA319-6EE2-4701-BD47-8DDBF425BBE5} 2'
    foreach ($d in (Get-PnpDevice -PresentOnly)) {
        if ($d.FriendlyName -and $d.FriendlyName -match $Match) {
            $p = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName $batteryKey -ErrorAction SilentlyContinue
            if ($p -and $null -ne $p.Data -and "$($p.Data)" -ne '') {
                return [pscustomobject]@{ Name = $d.FriendlyName; Percent = [int]$p.Data }
            }
        }
    }
    return $null
}

function Show-Toast {
    param([string]$Title, [string]$Message)

    # 1) BurntToast module, if the user has it.
    if (Get-Module -ListAvailable -Name BurntToast) {
        Import-Module BurntToast -ErrorAction SilentlyContinue
        New-BurntToastNotification -Text $Title, $Message -ErrorAction SilentlyContinue
        if ($?) { return }
    }

    # 2) Native WinRT toast (no dependencies on Win10/11).
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $xml = @"
<toast>
  <visual>
    <binding template="ToastGeneric">
      <text>$([System.Security.SecurityElement]::Escape($Title))</text>
      <text>$([System.Security.SecurityElement]::Escape($Message))</text>
    </binding>
  </visual>
  <audio src="ms-winsoundevent:Notification.Default"/>
</toast>
"@
        $doc = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]::new()
        $doc.LoadXml($xml)
        $toast  = [Windows.UI.Notifications.ToastNotification]::new($doc)
        $appId  = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        return
    } catch { }

    # 3) Tray balloon tip fallback.
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $ni = New-Object System.Windows.Forms.NotifyIcon
        $ni.Icon    = [System.Drawing.SystemIcons]::Warning
        $ni.Visible = $true
        $ni.ShowBalloonTip(10000, $Title, $Message, [System.Windows.Forms.ToolTipIcon]::Warning)
        Start-Sleep -Seconds 6
        $ni.Dispose()
    } catch { }
}

if ($Test) {
    Show-Toast 'Logitech mouse battery' 'Test alert — notifications are working.'
    return
}

$b = Get-MouseBattery -Match $DeviceMatch

if ($Status) {
    if ($b) {
        "{0}: {1}%" -f $b.Name, $b.Percent
    } else {
        "No matching Bluetooth device with a battery level found."
        "(Mouse asleep/off, or connected via the Unifying receiver — which Windows can't read this way.)"
    }
    return
}

if (-not $b) { Write-Log 'No matching device found.'; return }
Write-Log ("Read {0} = {1}%" -f $b.Name, $b.Percent)

# Above threshold: clear state so the next real drop alerts fresh.
if ($b.Percent -gt $Threshold) {
    Remove-Item $StateFile -ErrorAction SilentlyContinue
    return
}

$lastPct = 999; $lastTs = 0
if (Test-Path $StateFile) {
    $parts = (Get-Content $StateFile -TotalCount 1) -split '\s+'
    if ($parts.Count -ge 2) { $lastPct = [int]$parts[0]; $lastTs = [long]$parts[1] }
}
$now = [long][double]::Parse((Get-Date -UFormat %s))

$should = $false
if     ($lastPct -eq 999)                       { $should = $true }
elseif (($lastPct - $b.Percent) -ge $RealertDrop) { $should = $true }
elseif ((($now - $lastTs) / 3600) -ge $RealertHours) { $should = $true }

if ($should) {
    Show-Toast ("{0} battery low" -f $b.Name) ("Battery at {0}% — charge soon." -f $b.Percent)
    "{0} {1}" -f $b.Percent, $now | Set-Content $StateFile
    Write-Log ("Alerted at {0}%" -f $b.Percent)
}
