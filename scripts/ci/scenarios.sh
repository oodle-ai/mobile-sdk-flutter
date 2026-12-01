#!/usr/bin/env bash
# Runs the Dart error, crash, offline and collector-garbage scenarios on
# the example app, after the smoke run, on the same emulator or simulator
# and mock collector.
#
# Each scenario starts the app with a command that the app reads from the
# collector (example/lib/scenario.dart), ends the app the way the
# scenario says, starts it again, and lets it send what it saved. Then
# check-scenarios.mjs checks what the collector got. The app runs the
# Oodle SDK and the reference SDK together, so every crash also checks that
# each SDK still gets the crash when the other one is installed. The Dart
# error and the native and signal crashes then run again with the second
# reference SDK next to Oodle (provider both-sentry), in both orders: its
# handlers and Oodle's must chain both ways too.
#
# Usage: scenarios.sh android|ios <collector dir>
# Environment: SECOND_REFERENCE (on|off, default on): the runs with the
#   second reference SDK.
set -euo pipefail
PLATFORM="${1:?android|ios}"
OUT="${2:?collector dir}"
COLLECTOR=http://localhost:4318
HERE="$(cd "$(dirname "$0")" && pwd)"
EVENTS="$OUT/events.ndjson"
REFERENCE="$OUT/reference.ndjson"
SENTRY="$OUT/sentry-events.ndjson"
RAN="$OUT/scenarios.txt"
: > "$RAN"
# app_pid, start_app, kill_app.
. "$HERE/device.sh"

if [ "$PLATFORM" = android ]; then
  # A JVM exception on the main thread of the app.
  jvm_crash() { adb shell am crash "$PKG"; }
  # A fatal signal. The shell user cannot signal an app process, so this
  # needs root, which emulator images without Play services allow.
  signal_crash() { adb shell kill -SEGV "$(app_pid)"; }
  after_crash() {
    # A crash dialog in front would hide the next start.
    adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS > /dev/null || true
  }
  CAN_SIGNAL=0
  reference_recorded() { return 2; }
  adb root || true
  # adbd restarts as root, and wait-for-device can return before the old
  # connection drops.
  sleep 3
  adb wait-for-device
  if [ "$(adb shell id -u | tr -d '\r')" = 0 ]; then CAN_SIGNAL=1; fi
  # The second crash of an app within a minute shows the "keeps stopping"
  # dialog, and the process does not end until the dialog is closed. The
  # scenarios crash the app one after another, so the dialogs are off.
  adb shell settings put global hide_error_dialogs 1
  # The device log of the scenarios is kept with the collector data, for
  # a run that fails.
  adb logcat -c || true
  trap 'adb logcat -d > "$OUT/scenarios-logcat.txt" 2> /dev/null || true' EXIT
else
  # Simulator apps are processes of the host user, so the host can signal them.
  signal_crash() { kill -SEGV "$(app_pid)"; }
  after_crash() { :; }
  CAN_SIGNAL=1
  # True when the reference SDK's crash reporter wrote a report to disk
  # after the marker file $1. It reads and removes the report at the next
  # start, so this runs before it. A report on disk shows that the crash
  # handlers chained (the check the scenarios are for); a report that is
  # then not sent is a send-side matter of the reference SDK.
  # Gives 2 (not known) when the reporter's folder is not found, so a
  # change of its path falls back to the check of what it sent.
  reference_recorded() {
    local c dir
    c=$(xcrun simctl get_app_container booted "$BUNDLE" data 2> /dev/null) || return 2
    dir=$(find "$c/Library/Caches" -type d -path '*crash-reporting*' -name Reports 2> /dev/null | head -1)
    [ -n "$dir" ] || return 2
    [ -n "$(find "$dir" -name '*.json' -newer "$1" 2> /dev/null | head -1)" ]
  }
  # The simulator log of the scenarios is kept with the collector data,
  # as the device log is on Android.
  LOG_START=$(date '+%Y-%m-%d %H:%M:%S')
  trap 'xcrun simctl spawn booted log show --style compact --start "$LOG_START" \
    --predicate "process == \"$PROCESS\" OR (process == \"runningboardd\" AND eventMessage CONTAINS \"$BUNDLE\")" \
    > "$OUT/scenarios-simulator-log.txt" 2> /dev/null || true' EXIT
fi

# set_scenario <name> [order] [offline] [provider]
# Without a provider, the app runs the build's provider (both).
set_scenario() {
  local body provider=
  if [ -n "${4:-}" ]; then provider=$(printf ',"provider":"%s"' "$4"); fi
  body=$(printf '{"name":"%s","order":"%s","offline":%s%s}' "$1" "${2:-oodle-first}" "${3:-false}" "$provider")
  curl -fsS -X POST "$COLLECTOR/fixture/scenario" -d "$body" > /dev/null
}

# wait_for <what> <seconds> <command...>
wait_for() {
  local what="$1" seconds="$2"
  shift 2
  for _ in $(seq "$seconds"); do
    if "$@"; then return 0; fi
    sleep 1
  done
  echo "Timed out after ${seconds}s waiting for $what"
  return 1
}

# set_scenario_json <json>: a scenario with fields that set_scenario does not set.
set_scenario_json() {
  curl -fsS -X POST "$COLLECTOR/fixture/scenario" -d "$1" > /dev/null
}

count() {
  local n
  n=$(grep -cF "$1" "$EVENTS" 2> /dev/null) || true
  echo "${n:-0}"
}
armed() { [ "$(count "\"action_name\":\"scenario:$1\"")" -gt 0 ]; }
# The process with this pid has ended. A new process of the app does not
# count: on Android a WorkManager job of the reference SDK can start one
# in the background just after a crash.
pid_gone() { ! app_pid | tr ' ' '\n' | grep -x "$1" > /dev/null; }
# No process of the app runs.
app_gone() { [ -z "$(app_pid)" ]; }
more_crashes_than() { [ "$(count '"error_is_crash":1')" -gt "$1" ]; }
# The second grep reads all its input (no -q). A `grep -q` that stops at
# the first match can end the first grep with SIGPIPE, and with pipefail
# a crash that arrived then reads as not arrived.
reference_crash() { grep -F "\"scenario\":\"$1\"" "$REFERENCE" 2> /dev/null | grep 'is_crash' > /dev/null; }
# More reports of the Dart error of the dart-error scenarios
# (example/lib/scenario.dart) than <n>.
dart_error_sent() { [ "$(count 'Fixture Dart error')" -gt "$1" ]; }
reference_dart_error() { grep -F "\"scenario\":\"$1\"" "$REFERENCE" 2> /dev/null | grep 'Fixture Dart error' > /dev/null; }
# The second reference SDK's reports, by the scenario that was set when
# they arrived (tool/mock-collector.mjs).
sentry_crash() { grep -F "\"scenario\":\"$1\"" "$SENTRY" 2> /dev/null | grep '"level":"fatal"' > /dev/null; }
sentry_dart_error() { grep -F "\"scenario\":\"$1\"" "$SENTRY" 2> /dev/null | grep 'Fixture Dart error' > /dev/null; }
offline_actions_sent() { [ "$(count '"action_name":"Offline action')" -ge 3 ]; }
walk_done() { [ "$(count "\"action_name\":\"soak:done:$1\"")" -gt 0 ]; }

# crash_run <name> <order> <self|jvm|signal> [provider]
# self: the app ends itself through its own native code (the
# native-crash scenarios). With provider both-sentry, the reference SDK is
# the second one.
crash_run() {
  local name="$1" order="$2" how="$3" provider="${4:-}" crashes pid
  echo "--- scenario $name ($order, $how${provider:+, $provider})"
  set_scenario "$name" "$order" false "$provider"
  start_app
  wait_for "the app to send scenario:$name" 60 armed "$name"
  touch "$OUT/.crash-mark"
  pid=$(app_pid | awk '{ print $1 }')
  case "$how" in
    jvm) jvm_crash ;;
    signal) signal_crash ;;
    self) ;; # The app crashes in its own native code.
  esac
  wait_for "the app to end" 30 pid_gone "$pid"
  after_crash
  if [ "$provider" != both-sentry ]; then
    local rc=0
    reference_recorded "$OUT/.crash-mark" || rc=$?
    case "$rc" in
      0) echo recorded > "$OUT/$name.reference" ;;
      1) echo not-recorded > "$OUT/$name.reference" ;;
    esac
  fi
  crashes=$(count '"error_is_crash":1')
  # The next start sends the crash. Its uploads are tagged with this name.
  set_scenario "after-$name" "$order" false "$provider"
  start_app
  wait_for "the Oodle crash report of $name" 60 more_crashes_than "$crashes"
  # check-scenarios.mjs reports a missing reference SDK crash; do not stop here.
  # A new process opens a new connection, and on the CI macOS runners the
  # system proxy lookup for it can take about 30 s, on top of the upload
  # delay of the reference SDK. The second reference SDK can send the crash
  # before the app ends, so its check takes both names.
  local what="the reference SDK crash report of $name" check=reference_crash arg="after-$name"
  if [ "$provider" = both-sentry ]; then
    what="the second reference SDK crash report of $name" check=sentry_crash_of arg="$name"
  fi
  if ! wait_for "$what" 90 "$check" "$arg"; then
    # A reference SDK does not always send the crash that it found in the
    # first launch after it: on iOS it can still hold the report when the
    # next scenario ends the app. One more launch, with the same name,
    # lets it send what it holds. A crash that it did not record is still
    # missing after it.
    start_app
    wait_for "$what (second launch)" 90 "$check" "$arg" || true
  fi
  echo "$name" >> "$RAN"
}
sentry_crash_of() { sentry_crash "$1" || sentry_crash "after-$1"; }

# dart_error_run <name> [provider]: a Dart error does not end a Flutter
# app. Both SDKs must report it, without a crash, and the app must run on.
dart_error_run() {
  local name="$1" provider="${2:-}" before
  echo "--- scenario $name${provider:+ ($provider)}"
  before=$(count 'Fixture Dart error')
  set_scenario "$name" oodle-first false "$provider"
  start_app
  wait_for "the app to send scenario:$name" 60 armed "$name"
  wait_for "the Oodle report of the Dart error" 60 dart_error_sent "$before"
  if [ "$provider" = both-sentry ]; then
    wait_for "the second reference SDK report of the Dart error" 90 sentry_dart_error "$name" || true
  else
    wait_for "the reference SDK report of the Dart error" 90 reference_dart_error "$name" || true
  fi
  if app_gone; then echo "app-ended" > "$OUT/$name.txt"; else echo "app-runs" > "$OUT/$name.txt"; fi
  echo "$name" >> "$RAN"
}

dart_error_run dart-error

crash_run native-crash oodle-first self
crash_run native-crash-reference-first reference-first self
if [ "$PLATFORM" = android ]; then
  crash_run jvm-crash oodle-first jvm
  crash_run jvm-crash-reference-first reference-first jvm
fi
if [ "$CAN_SIGNAL" = 1 ]; then
  crash_run signal-crash oodle-first signal
  crash_run signal-crash-reference-first reference-first signal
else
  echo "SKIP signal-crash: adb root is not available on this emulator image"
fi

if [ "${SECOND_REFERENCE:-on}" = on ]; then
  dart_error_run dart-error-sentry both-sentry
  crash_run native-crash-sentry oodle-first self both-sentry
  crash_run native-crash-sentry-first reference-first self both-sentry
  if [ "$CAN_SIGNAL" = 1 ]; then
    crash_run signal-crash-sentry oodle-first signal both-sentry
    crash_run signal-crash-sentry-first reference-first signal both-sentry
  fi
fi

# No network, then the app is killed without a background event, so only
# what the SDK saved after the failed sends survives. The next start, with
# the network back, sends it.
echo "--- scenario offline"
set_scenario offline oodle-first true
start_app
# The app saves to device storage, which CI cannot see. The time covers
# the start, the scenario's actions, one flush and the save delay.
sleep 20
kill_app
set_scenario after-offline
start_app
wait_for "the offline actions" 60 offline_actions_sent
echo offline >> "$RAN"

# The collector answers each Oodle upload with garbage: a page with
# success, 4xx and 5xx with bad headers, a cut answer, no answer, a reset
# (tool/mock-collector.mjs, GARBAGE_REPLIES). The app must run its soak
# walk to the end and still run after it. A start with the collector back
# to normal then sends a crash, if the SDK ended the app.
echo "--- scenario collector-garbage"
set_scenario_json '{"name":"collector-garbage","collector":"garbage","steps":24,"seed":7}'
start_app
wait_for "the app to send scenario:collector-garbage" 60 armed collector-garbage
wait_for "the walk of collector-garbage to end" 120 walk_done collector-garbage
# Time for more uploads, with their garbage answers and retries.
sleep 20
if app_gone; then echo "app-ended" > "$OUT/collector-garbage.txt"; else echo "app-runs" > "$OUT/collector-garbage.txt"; fi
set_scenario after-collector-garbage
start_app
sleep 20
echo collector-garbage >> "$RAN"

set_scenario none
node "$HERE/check-scenarios.mjs" --out "$OUT" --platform "$PLATFORM"
