#!/usr/bin/env bash
# Builds the Fieldwork example (example/) for the CI device runs: the
# Oodle SDK of this checkout and the two reference SDKs side by side, so
# CI checks that all of them compile and load in one app. The app reads each
# scenario from the mock collector, so one build serves every run.
#
#   android  a release APK for the x86_64 emulator. R8 is on in Flutter
#            release builds, so the consumer keep rules of both SDKs are
#            checked.
#   ios      a debug app for the simulator: Flutter builds release apps
#            only for devices. The Dart code runs in JIT mode there, so
#            the iOS cost numbers are higher than in a release app.
#
# Usage: build-example.sh android|ios [none|oodle|reference|both|sentry|both-sentry]
# The provider is the SDKs of a launch whose scenario does not choose
# them (default both: Oodle and the first reference SDK).
# With REFERENCE_PROBE_APPLICATION_ID, REFERENCE_PROBE_CLIENT_TOKEN and
# REFERENCE_PROBE_SITE set, the app sends the data of the reference SDK
# to the reference SDK's own servers with these credentials, with its debug
# log on (the replay probe, scripts/ci/reference-replay-probe.sh). Otherwise
# it sends to the mock collector, as in every other run.
# With OBFUSCATE=1, the Android build is obfuscated (--obfuscate
# --split-debug-info), as many store builds are. Code that reads class
# names (runtimeType) gets other names there; the CI run shows that the
# SDK and the checks still work.
# With LIVE=1, the SDKs send to their real servers, with no debug log: the
# reference SDK with the REFERENCE_PROBE_* values, Oodle with
# OODLE_PERF_INSTANCE_ID, OODLE_PERF_RUM_KEY and OODLE_PERF_ENDPOINT. The
# scenarios still come from the mock collector, and a start that gets none
# runs no SDK. The second reference SDK has no real server here. Such a
# build holds credentials: do not upload it. Its build log is not printed,
# because the build tools write the settings there in base64, which GitHub
# does not mask.
# Writes APP_PATH (the APK or the .app) to $GITHUB_ENV, and prints it.
set -euo pipefail
PLATFORM="${1:?android|ios}"
PROVIDER="${2:-both}"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO/example"
# shellcheck source=retry.sh
. "$REPO/scripts/ci/retry.sh"

AUTOPILOT=true
if [ "${LIVE:-0}" = 1 ]; then
  PROVIDER=none
  AUTOPILOT=false
fi
DEFINES=(
  "--dart-define=FIXTURE_PROVIDER=$PROVIDER"
  "--dart-define=FIXTURE_AUTOPILOT=$AUTOPILOT"
)
if [ -n "${REFERENCE_PROBE_APPLICATION_ID:-}" ]; then
  DEFINES+=(
    "--dart-define=REFERENCE_PROBE_APPLICATION_ID=$REFERENCE_PROBE_APPLICATION_ID"
    "--dart-define=REFERENCE_PROBE_CLIENT_TOKEN=${REFERENCE_PROBE_CLIENT_TOKEN:-}"
    "--dart-define=REFERENCE_PROBE_SITE=${REFERENCE_PROBE_SITE:-US1}"
  )
fi

if [ "${LIVE:-0}" = 1 ]; then
  DEFINES+=(
    "--dart-define=FIXTURE_LIVE=true"
    "--dart-define=COLLECTOR_URL=${OODLE_PERF_ENDPOINT:?}"
    "--dart-define=OODLE_INSTANCE_ID=${OODLE_PERF_INSTANCE_ID:?}"
    "--dart-define=OODLE_API_KEY=${OODLE_PERF_RUM_KEY:?}"
    "--dart-define=OODLE_ENV=perf"
  )
  : "${REFERENCE_PROBE_APPLICATION_ID:?}" "${REFERENCE_PROBE_CLIENT_TOKEN:?}"
fi

# build <flutter build arguments>
build() {
  if [ "${LIVE:-0}" != 1 ]; then
    retry_transient flutter build "$@" "${DEFINES[@]}"
  elif ! RETRY_QUIET=1 retry_transient flutter build "$@" "${DEFINES[@]}"; then
    echo "The live build failed. Its log is not printed; run the same build without LIVE to see the error." >&2
    exit 1
  fi
}

retry flutter pub get
if [ "$PLATFORM" = android ]; then
  if [ "${OBFUSCATE:-}" = 1 ]; then
    DEFINES+=(--obfuscate --split-debug-info=build/symbols)
  fi
  build apk --release --target-platform android-x64
  APP="$REPO/example/build/app/outputs/flutter-apk/app-release.apk"
else
  build ios --simulator --debug
  APP="$REPO/example/build/ios/iphonesimulator/Runner.app"
fi
test -e "$APP"
echo "APP_PATH=$APP" >> "${GITHUB_ENV:-/dev/null}"
echo "$APP"
