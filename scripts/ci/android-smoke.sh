#!/usr/bin/env bash
# Installs the example APK on the running emulator, lets the autopilot
# run, taps "Start shift", sends the app to the background, and checks
# that the app is still alive, logged no crash, and that the collector
# got the expected data.
# Usage: android-smoke.sh <apk> <collector dir>
set -euo pipefail
APK="${1:?apk}"
OUT="${2:?collector dir}"
PLATFORM=android
. "$(dirname "$0")/device.sh"

adb install -r "$APK"
wait_for_network
adb logcat -c
adb shell am start -W -n "$PKG/.MainActivity"
# Start-up plus the autopilot, which ends on Home.
sleep 25
SIZE=$(adb shell wm size | tr -d '\r' | sed -E 's/.*: ([0-9]+)x([0-9]+).*/\1 \2/')
W=${SIZE% *}
H=${SIZE#* }
adb shell input tap $((W / 2)) $((H / 2))
sleep 5
adb shell input keyevent KEYCODE_HOME
sleep 15
adb logcat -d > "$OUT/logcat.txt"
# A Dart error does not end the app: the Flutter engine logs it as
# "Unhandled Exception", and the framework logs an error that it caught
# in a box with "EXCEPTION CAUGHT BY".
if grep -E "FATAL EXCEPTION|AndroidRuntime: FATAL|E/flutter.*Unhandled Exception|EXCEPTION CAUGHT BY" "$OUT/logcat.txt"; then
  echo "The app crashed or threw a Dart error."
  exit 1
fi
if ! adb shell pidof "$PKG" > /dev/null; then
  echo "The app process is gone."
  exit 1
fi
node "$(dirname "$0")/check-collector.mjs" --out "$OUT" --platform android --expect-tap
