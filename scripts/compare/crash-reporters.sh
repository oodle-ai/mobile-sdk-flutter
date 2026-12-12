#!/usr/bin/env bash
# Runs each crash and block on the Fieldwork example with the Oodle SDK,
# the reference SDK (`reference`) and the second reference SDK (`sentry`)
# started in each order. The same cases also run without Oodle (controls):
# a report that the others get there and lose with Oodle is Oodle's fault.
# Each SDK also runs alone, to show what it reports with nothing next to
# it. check-crash-reporters.mjs makes the table.
#
# A failed case runs again, once: a reporter can lose a report by chance.
# A case in which only reports of other SDKs are lost runs up to two more
# times. The run fails if the case fails each time. With more than
# MAX_RETRIES failed cases nothing runs again: that is not chance, and the
# job has a time limit.
#
# Each case keeps the device log of both launches (device.log), with the
# debug lines of the SDKs, to find why a report did not come.
#
# Each case installs the app again, so no SDK has data or a system exit
# record of the case before, and has a mock collector and folder of its own.
# The faults are real faults in the app's code (example/lib/crash_case.dart).
# A signal sent from outside does not go the way that a bad memory access
# goes on iOS (a Mach exception first).
#
# iOS has no block cases: the simulator takes only debug builds, and the
# main thread watchdog of Oodle does not run in a debug build.
#
# Usage: crash-reporters.sh android|ios <apk or .app> <output dir>
# Environment: KINDS and ORDERS (space-separated; an order is SDK names with
#   commas), GAP (ms between SDK starts: 1500 or 0), SIMULATOR (iOS,
#   default booted), MAX_RETRIES (default 5), AFTER_SECONDS (how long the
#   start after a crash runs, to send it; default 25).
set -euo pipefail
PLATFORM="${1:?android|ios}"
APP="${2:?apk or .app}"
OUT="$(mkdir -p "${3:?output dir}" && cd "$3" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
ORDERS="${ORDERS:-sentry,reference,oodle sentry,oodle,reference reference,sentry,oodle reference,oodle,sentry oodle,sentry,reference oodle,reference,sentry sentry,reference reference,sentry oodle reference sentry}"
# app_pid, start_app, kill_app.
. "$HERE/../ci/device.sh"
# start_collector, stop_collector.
. "$HERE/../ci/collector.sh"

if [ "$PLATFORM" = android ]; then
  KINDS="${KINDS:-dart jvm segv hang fatal-hang}"
  wait_for_network
  adb shell settings put global hide_error_dialogs 1
  # A larger buffer, so that the log of a case is complete.
  adb logcat -G 16M || true
else
  KINDS="${KINDS:-dart segv trap objc}"
fi

install_fresh() {
  if [ "$PLATFORM" = android ]; then
    adb uninstall "$PKG" > /dev/null 2>&1 || true
    adb install "$APP" > /dev/null
  else
    xcrun simctl uninstall "$SIM" "$BUNDLE" > /dev/null 2>&1 || true
    xcrun simctl install "$SIM" "$APP"
  fi
}

# save_device_log <file> <start of the case>. A log that cannot be read
# does not fail the run.
save_device_log() {
  if [ "$PLATFORM" = android ]; then
    adb logcat -d > "$1" 2>&1 || true
  else
    xcrun simctl spawn "$SIM" log show --style compact --info --start "$2" \
      --predicate "process == \"$PROCESS\"" > "$1" 2>&1 || true
  fi
}

trap stop_collector EXIT

# set_scenario <name> <order> <kind> <block ms>
set_scenario() {
  local order="\"${2//,/\",\"}\""
  curl -fsS -X POST http://localhost:4318/fixture/scenario \
    -d "{\"name\":\"$1\",\"crash\":{\"order\":[$order],\"kind\":\"$3\",\"ms\":$4,\"gap\":${GAP:-1500}}}" > /dev/null
}

run_case() {
  local order="$1" kind="$2" dir app_kind="$2" ms=0 armed=0 pid ended=0 since
  dir="$OUT/$kind/$order"
  mkdir -p "$dir"
  case "$kind" in
    # A block that ends. Android's own limit for input is 5 s, but with no
    # input there is no system ANR.
    hang) app_kind=block ms=8000 ;;
    # A block that does not end: the app is ended while it is blocked.
    fatal-hang) app_kind=block ms=600000 ;;
  esac
  install_fresh
  start_collector "$dir"
  set_scenario case "$order" "$app_kind" "$ms"
  since=$(date '+%Y-%m-%d %H:%M:%S')
  if [ "$PLATFORM" = android ]; then adb logcat -c || true; fi
  start_app
  # The app calls ready just before its fault.
  for _ in $(seq 90); do
    if grep -F '"kind":"ready"' "$dir/fixture.ndjson" > /dev/null 2>&1; then
      armed=1
      break
    fi
    sleep 1
  done
  pid=$(app_pid)
  case "$kind" in
    hang) sleep 20 ;;
    fatal-hang)
      sleep 3
      # Input that waits on a blocked main thread makes the system ANR.
      # With hide_error_dialogs the system then ends the app itself.
      adb shell input tap 300 600 > /dev/null 2>&1 &
      sleep 2
      adb shell input tap 300 600 > /dev/null 2>&1 &
      sleep 20
      ;;
    *) sleep 10 ;;
  esac
  if [ -z "$(app_pid)" ] || [ "$(app_pid)" != "$pid" ]; then ended=1; fi
  # The next start sends what each SDK saved.
  kill_app
  set_scenario after "$order" none 0
  start_app
  sleep "${AFTER_SECONDS:-25}"
  kill_app
  stop_collector
  save_device_log "$dir/device.log" "$since"
  echo "{\"platform\":\"$PLATFORM\",\"kind\":\"$kind\",\"order\":\"$order\",\"armed\":$armed,\"ended\":$ended}" >> "$OUT/cases.ndjson"
  echo "$kind $order armed=$armed ended=$ended"
}

: > "$OUT/cases.ndjson"
rm -f "$OUT/first-failures.txt" "$OUT/failed-cases.txt" "$OUT/lost-cases.txt"
for kind in $KINDS; do
  for order in $ORDERS; do
    run_case "$order" "$kind"
  done
done
# run_again <file of cases> <name of the attempt that the folder keeps>
run_again() {
  local kind order
  # File descriptor 3: the device tools in run_case read standard input.
  while read -r kind order <&3; do
    echo "Run again: $kind $order"
    rm -rf "$OUT/$kind/$order.$2"
    mv "$OUT/$kind/$order" "$OUT/$kind/$order.$2"
    run_case "$order" "$kind"
  done 3< "$1"
}
check() {
  node "$HERE/check-crash-reporters.mjs" --out "$OUT" "$@"
}

if check --first; then
  exit 0
fi
count=$(awk 'END { print NR }' "$OUT/failed-cases.txt")
if [ "$count" -gt 0 ] && [ "$count" -le "${MAX_RETRIES:-5}" ]; then
  cp "$OUT/failures.txt" "$OUT/first-failures.txt"
  run_again "$OUT/failed-cases.txt" first
  for attempt in second third; do
    if check --first; then break; fi
    [ -s "$OUT/lost-cases.txt" ] || break
    run_again "$OUT/lost-cases.txt" "$attempt"
  done
fi
check
