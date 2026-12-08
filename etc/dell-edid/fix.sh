#!/usr/bin/env bash
# One of my two identical DELL U2717D monitors is sometimes not detected properly
# during KMS: the connector reports as connected, but the EDID read fails (empty EDID),
# so sway falls back to 640x480 and "Unknown" make/model/serial.
# Work around this by feeding the kernel a known-good EDID (a copy of the working one)
# for just the broken connector via debugfs. The copies differ only in their serial number,
# so we pick the one that isn't already in use by the other monitor and sway's
# per-serial output configuration keeps working.
#
# Safety: only acts if exactly one DP connector is connected-with-empty-EDID, that state
# persists for a few seconds, and at least one other DP connector has a healthy EDID.
# Run with DRY_RUN=1 to only print what would be done.
set -u

DIR=$(dirname "$(readlink -f "$0")")
SERIALS=(J0XYN6CEAX0S J0XYN861B2VS)
DEBUGFS=/sys/kernel/debug/dri

# serialize: our own hotplug triggers fire this service again
exec 9>/run/dell-edid-fix.lock
flock -n 9 || exit 0

debugfs_dir() { # /sys/class/drm/card1-DP-2 -> /sys/kernel/debug/dri/1/DP-2
  local name=${1##*/} card output
  card=${name%%-*}
  output=${name#*-}
  echo "$DEBUGFS/${card#card}/$output"
}

# NB: sysfs reports a size of 0 for the edid file regardless of content, so `-s` can't be used
has_edid() {
  [[ $(wc -c <"$1/edid" 2>/dev/null || echo 0) -ge 128 ]]
}

has_override() {
  [[ $(head -c1 "$1" 2>/dev/null | wc -c) -gt 0 ]]
}

reset_override() {
  # the kernel only accepts exactly "reset", without a trailing newline
  printf reset >"$1/edid_override"
}

# connected connectors without a (valid) EDID
find_broken() {
  local conn
  for conn in /sys/class/drm/card*-DP-*; do
    [[ -e "$conn/status" ]] || continue
    [[ $(<"$conn/status") == connected ]] || continue
    has_edid "$conn" && continue
    echo "$conn"
  done
}

# connected connectors with a healthy EDID
count_healthy() {
  local conn n=0
  for conn in /sys/class/drm/card*-DP-*; do
    [[ -e "$conn/status" ]] || continue
    if [[ $(<"$conn/status") == connected ]] && has_edid "$conn"; then
      n=$((n + 1))
    fi
  done
  echo "$n"
}

# drop stale overrides on connectors where nothing is plugged in anymore
for conn in /sys/class/drm/card*-DP-*; do
  [[ -e "$conn/status" ]] || continue
  [[ $(<"$conn/status") == disconnected ]] || continue
  dbg=$(debugfs_dir "$conn")
  if has_override "$dbg/edid_override"; then
    echo "resetting stale override on ${dbg##*/}"
    [[ -z "${DRY_RUN:-}" ]] && reset_override "$dbg"
  fi
done

broken=$(find_broken)
[[ -n "$broken" ]] || exit 0

# debounce: a connector that is merely being (re)probed also has an empty EDID briefly
sleep 3
broken=$(find_broken)
[[ -n "$broken" ]] || exit 0

if [[ $(wc -l <<<"$broken") -ne 1 ]]; then
  echo "more than one connector without EDID, refusing to guess: $broken"
  exit 0
fi
if [[ $(count_healthy) -lt 1 ]]; then
  echo "no healthy reference monitor connected, refusing to apply override"
  exit 0
fi

conn=$broken
dbg=$(debugfs_dir "$conn")
output=${dbg##*/}

# each (re)probe below fires another uevent which starts this script again, so cap the attempts
attempts_file=/run/dell-edid-fix.$output
attempts=$(cat "$attempts_file" 2>/dev/null || echo 0)
if [[ $attempts -ge 3 ]]; then
  echo "giving up on $output after $attempts attempts"
  exit 0
fi

if has_override "$dbg/edid_override"; then
  # e.g. an earlier run wrote the override but the kernel never re-probed the connector
  echo "override already present on $output but EDID still empty, re-probing"
  [[ -n "${DRY_RUN:-}" ]] && exit 0
else
  # pick the serial that the other connected monitors aren't using
  chosen=${SERIALS[0]}
  for serial in "${SERIALS[@]}"; do
    used=
    for other in /sys/class/drm/card*-DP-*; do
      [[ "$other" == "$conn" ]] && continue
      [[ -e "$other/edid" ]] && grep -aq "$serial" "$other/edid" 2>/dev/null && used=1
    done
    if [[ -z "$used" ]]; then
      chosen=$serial
      break
    fi
  done

  echo "applying EDID override for $output ($chosen)"
  [[ -n "${DRY_RUN:-}" ]] && exit 0
  cat "$DIR/U2717D-$chosen.bin" >"$dbg/edid_override"
fi
echo $((attempts + 1)) >"$attempts_file"

# The override is only picked up when the connector is probed again. Start with the least
# intrusive way (re-detect just this connector), and only fall back to a hotplug event
# (which makes the kernel re-probe every connector) if that wasn't enough.
echo detect >"$conn/status"
sleep 1
if ! has_edid "$conn"; then
  echo "EDID still empty after re-detecting $output, sending hotplug event"
  echo 1 >"$dbg/trigger_hotplug"
  sleep 1
fi
has_edid "$conn" && echo "$output now has an EDID" || echo "$output still has no EDID"

# A compositor that already started (wlroots/sway) does not re-read the EDID of a connector
# that stays connected, so make it see a disconnect followed by a connect.
# If we ran early enough (before sway started), it reads the fixed EDID on its own.
if pgrep -x sway >/dev/null; then
  echo "sway is already running, replugging $output virtually"
  printf off >"$dbg/force"
  echo 1 >"$dbg/trigger_hotplug"
  sleep 2
  printf unspecified >"$dbg/force"
  echo 1 >"$dbg/trigger_hotplug"
fi
