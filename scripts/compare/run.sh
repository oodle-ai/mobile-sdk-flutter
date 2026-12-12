#!/usr/bin/env bash
# Compares Oodle with a reference SDK on the Fieldwork example, on the
# running Android emulator or a booted iOS simulator. REFERENCE chooses it:
# `reference` (the default) is the first reference SDK, `sentry` the
# second (example/lib/telemetry/sentry.dart).
#   1. parity: PARITY_LAUNCHES soak launches with Oodle and the reference
#      SDK in one app (PROVIDER both or both-sentry), with each start order
#      and each HTTP client of the app (package:http and a dart:io
#      HttpClient), then parity.mjs. Its result is the result of this
#      script.
#   2. cost: cost.sh (no SDK, the reference SDK, and Oodle added next to it,
#      in turn), then cost.mjs.
# Each part has its own mock collector and output folder, so the data of
# one does not mix with the other. The example must be built with this
# branch (scripts/ci/build-example.sh), as CI builds it.
#
# Usage: run.sh android|ios <apk or .app> <output dir>
# Environment: REFERENCE (reference|sentry, default reference), REPLAY
#   (on|off, default on), PARITY_LAUNCHES (default 20),
#   SKIP_PARITY=1 or SKIP_COST=1 to run one part, SIMULATOR (iOS), and
#   the variables of soak.sh and cost.sh. COST_STEPS, COST_STEP_MS,
#   COST_ROWS and COST_VITALS set the load and the measures of the cost part
#   only, and COST_MINUTES its duration (MINUTES of cost.sh). Without one of
#   these, the cost part uses the variable without the COST_ prefix.
#   ENDURANCE_MIN (default 0) more than 0: in place of the two parts, one
#   long walk for each of PROVIDERS, read each SERIES_S seconds (default
#   10), and series.mjs draws CPU and memory over time. It is one launch
#   each: it shows trends, not small differences. replay-check.mjs fails
#   the run when an SDK did not record replay to the end of its walk.
#   LIVE=1: the app sends to the real servers (scripts/ci/build-example.sh).
#   It skips parity: the mock collector gets no data to compare.
#   After the cost or endurance part, one more launch with both SDKs has a
#   name of its own, for the check of what the reference servers stored.
set -euo pipefail
PLATFORM="${1:?android|ios}"
APP="${2:?apk or .app}"
OUT="$(mkdir -p "${3:?output dir}" && cd "$3" && pwd)"
REPLAY="${REPLAY:-on}"
REFERENCE="${REFERENCE:-reference}"
case "$REFERENCE" in
  reference) BOTH=both ;;
  sentry) BOTH=both-sentry ;;
  *) echo "REFERENCE must be reference or sentry, not $REFERENCE" >&2; exit 2 ;;
esac
# The cost part measures what Oodle adds to an app that has the reference
# SDK. `oodle` as a provider measures Oodle alone.
export PROVIDERS="${PROVIDERS:-none $REFERENCE $BOTH}"
PARITY_LAUNCHES="${PARITY_LAUNCHES:-20}"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
export REPLAY
. "$HERE/check-settings.sh"
COST_STEPS="${COST_STEPS:-${STEPS:-12}}"
COST_STEP_MS="${COST_STEP_MS:-${STEP_MS:-800}}"
COST_ROWS="${COST_ROWS:-${ROWS:-0}}"
COST_VITALS="${COST_VITALS:-${VITALS:-off}}"
COST_MINUTES="${COST_MINUTES:-${MINUTES:-0}}"
# Before the parity part, which takes many minutes.
read -r -a providers <<< "$PROVIDERS"
check_providers "${providers[@]}"
check_load "$COST_STEPS" "$COST_STEP_MS" "$COST_ROWS"
ENDURANCE_MIN="${ENDURANCE_MIN:-0}"
if [ "${LIVE:-0}" = 1 ]; then SKIP_PARITY=1; fi
if [ "$ENDURANCE_MIN" -gt 0 ]; then
  SKIP_PARITY=1
  # series.mjs needs it after the long walks: stop now without it.
  if ! (cd "$REPO/tool" && node -e 'require.resolve("handlebars")') 2> /dev/null; then
    echo "Do npm ci in tool/ first: series.mjs needs handlebars" >&2
    exit 2
  fi
fi
. "$HERE/../ci/device.sh"

if [ "$PLATFORM" = android ]; then
  adb install -r "$APP" > /dev/null
  wait_for_network
  adb logcat -c || true
  trap 'stop_collector; adb logcat -d > "$OUT/logcat.txt" 2> /dev/null || true' EXIT
else
  xcrun simctl install "$SIM" "$APP"
  trap 'stop_collector' EXIT
fi

# The first start after an install is slow on a cold emulator, and the app
# reads its scenario with a short timeout: the first soak launch then ran
# without its scenario. One start first warms the app up. soak.sh clears
# the app data, so this start leaves nothing behind.
start_app
sleep 20
kill_app

status=0
if [ "${SKIP_PARITY:-0}" != 1 ]; then
  start_collector "$OUT/parity"
  PROVIDER="$BOTH" ORDER=alternate FETCH=alternate LAUNCHES="$PARITY_LAUNCHES" bash "$HERE/soak.sh" "$PLATFORM" "$OUT/parity"
  stop_collector
  node "$HERE/parity.mjs" --out "$OUT/parity" --platform "$PLATFORM" --replay "$REPLAY" --reference "$REFERENCE" || status=1
fi
if [ "$ENDURANCE_MIN" -gt 0 ]; then
  start_collector "$OUT/endurance"
  for provider in "${providers[@]}"; do
    PROVIDER="$provider" ROUND=endurance LAUNCHES=1 SDK_SETTINGS=shipped \
      WALK_MINUTES="$ENDURANCE_MIN" STEP_MS="$COST_STEP_MS" ROWS="$COST_ROWS" \
      bash "$HERE/soak.sh" "$PLATFORM" "$OUT/endurance"
  done
  stop_collector
  node "$HERE/series.mjs" --out "$OUT/endurance/series.html" "$OUT/endurance/series.ndjson"
  # With LIVE=1 the collector sees no replay upload.
  if [ "${LIVE:-0}" != 1 ]; then
    node "$HERE/replay-check.mjs" "$OUT/endurance" || status=1
  fi
elif [ "${SKIP_COST:-0}" != 1 ]; then
  start_collector "$OUT/cost"
  # ORDER matters only to a provider with both SDKs: each starts first in
  # half of its launches.
  STEPS="$COST_STEPS" STEP_MS="$COST_STEP_MS" ROWS="$COST_ROWS" \
    VITALS="$COST_VITALS" MINUTES="$COST_MINUTES" ORDER="${ORDER:-alternate}" \
    bash "$HERE/cost.sh" "$PLATFORM" "$OUT/cost"
  stop_collector
fi
if [ "${LIVE:-0}" = 1 ]; then
  start_collector "$OUT/check"
  PROVIDER="$BOTH" ROUND="check-$PLATFORM-${GITHUB_RUN_ID:-local}" LAUNCHES=1 TAPS=off SDK_SETTINGS=shipped \
    bash "$HERE/soak.sh" "$PLATFORM" "$OUT/check"
  stop_collector
fi
exit "$status"
