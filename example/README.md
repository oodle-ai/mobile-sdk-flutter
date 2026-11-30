# Fieldwork: the Oodle RUM example

A small field service app that uses the Oodle RUM SDK: tabs as named
routes, a list, a form with a password, a hidden area (`OodlePrivacy`),
HTTP requests with trace headers, and buttons that make a Dart error, a
native crash and a long task.

The Oodle setup is in `lib/telemetry/oodle.dart`. To send to your Oodle
instance:

```sh
flutter run \
  --dart-define=COLLECTOR_URL=https://<instance>-rum.collector.oodle.ai \
  --dart-define=OODLE_INSTANCE_ID=<instance> \
  --dart-define=OODLE_API_KEY=<RUM API key> \
  --dart-define=OODLE_ENV=dev
```

Without these settings, the app sends to the mock collector of this
repository (`node tool/mock-collector.mjs --api-port 4319`).

CI runs the same app as the fixture of its device checks
(`scripts/ci/`) and of the comparison with the reference SDK
(`scripts/compare/`). There it also starts the reference SDK
(`lib/telemetry/reference.dart`), and reads each launch's scenario from the
mock collector (`lib/scenario.dart`).
