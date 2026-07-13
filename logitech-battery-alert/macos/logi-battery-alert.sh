#!/bin/bash
# logi-battery-alert.sh
# Notify when a Logitech (or any Bluetooth) mouse battery is low — no Logitech
# Options/Options+ required. Reads BatteryPercent straight from IORegistry.
#
# Works for devices connected over Bluetooth. Devices on the Unifying USB
# receiver do NOT expose a battery level to macOS (that needs Logitech's HID++
# protocol) — for those, keep Options+ running.
#
# Usage:
#   ./logi-battery-alert.sh            # check once, alert if low (used by launchd)
#   ./logi-battery-alert.sh --status   # print current battery and exit
#   ./logi-battery-alert.sh --test     # fire a test notification and exit
set -uo pipefail

# ---- Config (override via environment, or edit here) ----
DEVICE_MATCH="${LOGI_DEVICE_MATCH:-MX Master|MX Anywhere|MX Ergo|MX Vertical}"  # awk regex on Product name
THRESHOLD="${LOGI_THRESHOLD:-15}"           # alert at/below this percent
REALERT_DROP="${LOGI_REALERT_DROP:-5}"      # re-alert if it drops this many more points
REALERT_HOURS="${LOGI_REALERT_HOURS:-6}"    # re-alert after this many hours if still low
NOTIFY_STYLE="${LOGI_NOTIFY_STYLE:-notification}"   # notification | alert (alert = blocking dialog)
NOTIFY_SOUND="${LOGI_NOTIFY_SOUND:-Submarine}"      # macOS system sound name, or empty for silent
STATE_DIR="${LOGI_STATE_DIR:-$HOME/Library/Application Support/LogiBatteryAlert}"
STATE_FILE="$STATE_DIR/state"
LOG_FILE="${LOGI_LOG_FILE:-$STATE_DIR/alert.log}"

mkdir -p "$STATE_DIR"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null; }

# Print "NAME<TAB>PERCENT" for the first matching device, or nothing.
# -w0 stops ioreg truncating long property lines to terminal width.
read_battery() {
  ioreg -w0 -r -l -k BatteryPercent 2>/dev/null | awk -v target="$DEVICE_MATCH" '
    /\+-o / {
      if (batt != "" && prod ~ target) { print prod "\t" batt; exit }
      prod=""; batt=""; next
    }
    /"Product"/ {
      s=$0; sub(/.*"Product" = "/,"",s); sub(/".*/,"",s); prod=s
    }
    /"BatteryPercent"/ {
      s=$0; sub(/.*"BatteryPercent" = /,"",s); sub(/[^0-9].*/,"",s); batt=s
    }
    END {
      if (batt != "" && prod ~ target) { print prod "\t" batt }
    }'
}

notify() {
  local title="$1" msg="$2"
  if [ "$NOTIFY_STYLE" = "alert" ]; then
    osascript -e "display alert \"$title\" message \"$msg\" as critical" >/dev/null 2>&1 || true
  elif [ -n "$NOTIFY_SOUND" ]; then
    osascript -e "display notification \"$msg\" with title \"$title\" sound name \"$NOTIFY_SOUND\"" >/dev/null 2>&1 || true
  else
    osascript -e "display notification \"$msg\" with title \"$title\"" >/dev/null 2>&1 || true
  fi
}

case "${1:-}" in
  --status)
    out="$(read_battery)"
    if [ -n "$out" ]; then
      printf '%s: %s%%\n' "${out%$'\t'*}" "${out#*$'\t'}"
    else
      echo "No matching Bluetooth device with a battery level found."
      echo "(Mouse asleep/off, or connected via the Unifying receiver — which macOS can't read.)"
    fi
    exit 0 ;;
  --test)
    notify "Logitech mouse battery" "Test alert — notifications are working."
    exit 0 ;;
esac

out="$(read_battery)"
if [ -z "$out" ]; then log "No matching device found."; exit 0; fi
name="${out%$'\t'*}"; pct="${out#*$'\t'}"
log "Read $name = ${pct}%"

# Above threshold: clear state so the next real drop alerts fresh.
if [ "$pct" -gt "$THRESHOLD" ]; then
  rm -f "$STATE_FILE"
  exit 0
fi

now=$(date +%s); last_pct=999; last_ts=0
if [ -f "$STATE_FILE" ]; then
  read -r last_pct last_ts < "$STATE_FILE" 2>/dev/null || true
  [ -z "${last_pct:-}" ] && last_pct=999
  [ -z "${last_ts:-}" ] && last_ts=0
fi

should=0
if [ "$last_pct" -eq 999 ]; then should=1
elif [ $((last_pct - pct)) -ge "$REALERT_DROP" ]; then should=1
elif [ $(((now - last_ts) / 3600)) -ge "$REALERT_HOURS" ]; then should=1
fi

if [ "$should" -eq 1 ]; then
  notify "$name battery low" "Battery at ${pct}% — charge soon."
  printf '%s %s\n' "$pct" "$now" > "$STATE_FILE"
  log "Alerted at ${pct}%"
fi
