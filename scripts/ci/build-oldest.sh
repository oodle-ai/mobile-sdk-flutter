#!/usr/bin/env bash
# Builds a new Android app with this SDK, as a user of the Flutter on
# PATH makes one: `flutter create`, the SDK from this checkout, and the
# start code of scripts/ci/oldest-app/main.dart. CI runs it on the oldest
# Flutter that the SDK supports, whose apps use the Android Gradle
# plugin 8. The example cannot show that: it has the Gradle files of a
# newer Flutter.
#
# Usage: build-oldest.sh [app directory]   (default: a new temp directory)
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:-$(mktemp -d)/oldest_app}"

flutter create --org ai.oodle --platforms android "$APP"
cd "$APP"
flutter pub add "oodle_flutter:{\"path\":\"$REPO\"}"
cp "$REPO/scripts/ci/oldest-app/main.dart" lib/main.dart
# The test of the template uses the app class that main.dart replaces.
rm -rf test
# A build that fails on a download runs again (retry.sh).
"$REPO/scripts/ci/retry.sh" --transient flutter build apk --debug --target-platform android-x64
