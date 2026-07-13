#!/bin/bash
# uninstall.sh — remove the launchd LaunchAgent (leaves logs/state in place).
set -uo pipefail
LABEL="com.simata.logibattery"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl unload "$PLIST" 2>/dev/null || true
rm -f "$PLIST"
echo "Removed LaunchAgent $LABEL."
echo "Script and logs remain under: $HOME/Library/Application Support/LogiBatteryAlert"
