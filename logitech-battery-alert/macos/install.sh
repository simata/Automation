#!/bin/bash
# install.sh — install the Logitech battery alert as a launchd LaunchAgent
# so it runs automatically in your login session every INTERVAL seconds.
#
# Usage:
#   ./install.sh                       # defaults: 15% threshold, every 30 min
#   ./install.sh --threshold 20 --interval 900
set -euo pipefail

THRESHOLD=15
INTERVAL=1800          # seconds between checks
LABEL="com.simata.logibattery"

while [ $# -gt 0 ]; do
  case "$1" in
    --threshold) THRESHOLD="$2"; shift 2 ;;
    --interval)  INTERVAL="$2";  shift 2 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$HOME/Library/Application Support/LogiBatteryAlert"
SCRIPT="$APP_DIR/logi-battery-alert.sh"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p "$APP_DIR" "$HOME/Library/LaunchAgents"
cp "$SRC_DIR/logi-battery-alert.sh" "$SCRIPT"
chmod +x "$SCRIPT"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SCRIPT</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>LOGI_THRESHOLD</key>
        <string>$THRESHOLD</string>
    </dict>
    <key>StartInterval</key>
    <integer>$INTERVAL</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$APP_DIR/launchd.out.log</string>
    <key>StandardErrorPath</key>
    <string>$APP_DIR/launchd.err.log</string>
</dict>
</plist>
PLIST

# Reload if already installed.
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load -w "$PLIST"

echo "Installed."
echo "  Script:    $SCRIPT"
echo "  LaunchAgent: $PLIST"
echo "  Threshold: ${THRESHOLD}%   Interval: ${INTERVAL}s"
echo
echo "Test it now:   \"$SCRIPT\" --test"
echo "Check battery: \"$SCRIPT\" --status"
echo
echo "First run will ask macOS for notification permission — allow it, or enable"
echo "notifications for 'Script Editor' in System Settings > Notifications."
