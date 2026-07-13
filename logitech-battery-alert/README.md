# Logitech mouse low-battery alert

A tiny, dependency-free low-battery notifier for a Logitech MX-series mouse
(built for the **MX Master 2S**) on **macOS** and **Windows** — independent of
Logitech Options / Options+.

## Why Options+ didn't alert you

Logitech Options / Options+ only raises a low-battery notification while its
**background agent** is running and permitted to notify. You get silence when:

- the Options+ login item / agent isn't running (crashed, quit, or disabled at login);
- macOS/Windows notification permission for Options+ is turned off;
- you hit one of Options+'s known battery-notification bugs; or
- the battery simply hadn't crossed Options+'s fixed, non-configurable threshold.

**So yes — Options+ has to be running to alert you.** This kit removes that
dependency: it reads the battery level straight from the OS on a schedule and
fires a native notification you control (threshold, interval, re-alert cadence).

## How it reads the battery (and the one limitation)

| OS | Source | Command under the hood |
|----|--------|------------------------|
| macOS | IORegistry `BatteryPercent` | `ioreg -w0 -r -l -k BatteryPercent` |
| Windows | Bluetooth-LE battery PnP property | `Get-PnpDeviceProperty` on DEVPKEY `{104EA319-…} 2` |

**Limitation — connection type matters.** Both methods read the battery over
**Bluetooth**. If your mouse is on the **Logitech Unifying USB receiver**,
neither OS exposes the level natively (it requires Logitech's HID++ protocol),
so this kit can't see it — keep Options+ running for that connection, or pair
the mouse over Bluetooth instead. The MX Master 2S supports both; run the
`--status` / `-Status` check below to confirm it's readable on your setup.

## macOS

```bash
cd macos
./logi-battery-alert.sh --status     # confirm the battery is readable
./install.sh                         # install: 15% threshold, check every 30 min
# ./install.sh --threshold 20 --interval 900   # customize
./logi-battery-alert.sh --test       # fire a test notification
```

Installs a launchd **LaunchAgent** (`com.simata.logibattery`) that runs in your
login session. First alert will ask macOS for notification permission — allow
it (notifications show as coming from "Script Editor"). Remove with
`./uninstall.sh`.

## Windows

```powershell
cd windows
.\Logi-BatteryAlert.ps1 -Status                       # confirm the battery is readable
.\Install-LogiBatteryAlert.ps1                        # 15% threshold, every 30 min
# .\Install-LogiBatteryAlert.ps1 -Threshold 20 -IntervalMinutes 15
.\Logi-BatteryAlert.ps1 -Test                         # fire a test toast
```

Installs a **Scheduled Task** (`LogiBatteryAlert`) that runs in your interactive
session so toasts are visible. Uses the built-in WinRT toast API (falls back to
[BurntToast](https://github.com/Windrol/BurntToast) if installed, then a tray
balloon). If a script won't run, you may need
`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`. Remove with
`.\Uninstall-LogiBatteryAlert.ps1`.

## Behavior

- Checks on a fixed interval; alerts once when battery drops **at/below** the
  threshold.
- Won't nag: re-alerts only if it drops another `REALERT_DROP` points (default
  5) or `REALERT_HOURS` (default 6 h) pass while still low.
- Resets automatically once the mouse is charged back above the threshold.
- Logs and state live under `~/Library/Application Support/LogiBatteryAlert`
  (macOS) / `%LOCALAPPDATA%\LogiBatteryAlert` (Windows).

## Tuning

| Setting | macOS (env var) | Windows (param) | Default |
|---------|-----------------|-----------------|---------|
| Alert threshold | `LOGI_THRESHOLD` | `-Threshold` | `15` |
| Device name match | `LOGI_DEVICE_MATCH` | `-DeviceMatch` | `MX Master\|MX Anywhere\|…` |
| Re-alert drop | `LOGI_REALERT_DROP` | `-RealertDrop` | `5` |
| Re-alert hours | `LOGI_REALERT_HOURS` | `-RealertHours` | `6` |
| Notify style (macOS) | `LOGI_NOTIFY_STYLE` | — | `notification` (`alert` = blocking dialog) |

## Files

| File | Purpose |
|------|---------|
| [`macos/logi-battery-alert.sh`](macos/logi-battery-alert.sh) | The checker + notifier (`--status`, `--test`) |
| [`macos/install.sh`](macos/install.sh) / [`uninstall.sh`](macos/uninstall.sh) | Install/remove the launchd LaunchAgent |
| [`windows/Logi-BatteryAlert.ps1`](windows/Logi-BatteryAlert.ps1) | The checker + notifier (`-Status`, `-Test`) |
| [`windows/Install-LogiBatteryAlert.ps1`](windows/Install-LogiBatteryAlert.ps1) / [`Uninstall-LogiBatteryAlert.ps1`](windows/Uninstall-LogiBatteryAlert.ps1) | Install/remove the Scheduled Task |
