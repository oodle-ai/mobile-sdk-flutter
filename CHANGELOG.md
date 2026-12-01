# Changelog

## Unreleased

- The Android part builds in apps that use the Android Gradle plugin 8,
  such as apps made with Flutter 3.38. Before, only AGP 9 apps could
  build it. Its build file is Groovy now (`android/build.gradle`).
- The SDK records each error that reaches the `onError` of
  `OodleRum.runApp`, then calls `onError`. Before, these errors were not
  recorded. An error that the app's `FlutterError.onError` passes on to
  the zone is recorded once.
- Flutter errors that Flutter marks as silent, such as an image that did
  not load, are not recorded. `reportSilentFlutterErrors: true` records
  them.
- `OodleRum.trackIsolateErrors(isolate)` records the uncaught errors of
  an isolate that the app started with `Isolate.spawn`.
- Each view gets a load time: the time to its first frame.
  `reportViewLoaded` replaces it with the time of the call.
- `SessionReplayConfig.privacyByWidgetType` sets a replay privacy level
  for each use of a widget type.
- A body that fails with 429 or 5xx waits for the `Retry-After` of the
  answer (at most 10 minutes) when it is longer than the backoff.

## 0.1.0

The first version. It is a port of the Oodle React Native SDK: it sends
the same events, in the same envelope, to the same collector, so the RUM
Explorer, Issues and Session Replay pages show Flutter apps as they show
React Native apps.

### Setup

- `OodleRum.runApp` makes the Flutter binding, starts the SDK and runs
  the app. `OodleRum.init` starts the SDK at a later time. Calls made
  before `init` run when it is done.
- `OodleRumApp` above the app records taps and is the root of session
  replay. `OodleNavigatorObserver` gives a view for each named page
  route of a navigator.
- Flutter 3.38 or later, Android API level 24 or later, iOS 15.0 or
  later. The iOS plugin builds with CocoaPods and with Swift Package
  Manager.

### Sessions and views

- A session ends after 15 minutes without user activity, and lasts at
  most 4 hours. Only user activity (a tap, a new screen, a return to the
  app, a Dart error) starts a session. Each launch starts a session of
  its own, linked to the last one (`session_previous_id`).
- A view is sent as numbered updates, with its time spent, its load
  time (`OodleRum.reportViewLoaded`) and its vitals: frame rate, slow and
  frozen frames from Flutter's frame timings, and memory and CPU from
  native code. A return to the app goes on with the view that it left.
- `OodleRum.reportAppFullyDisplayed` gives the time to full display of a
  cold start.

### Actions

- A tap is a touch on a widget with a tap handler. Its name comes from
  an `OodleActionName` widget, a semantics label or tooltip, the text, or
  the icon of the target: `Button(Save draft)`.
- Rage taps (three taps on one target within 1 s) and error taps (an
  error within 100 ms of a tap).
- Custom actions, custom events, timings and operations
  (`startOperation`, `succeedOperation`, `failOperation`).

### Errors and crashes

- Flutter errors and uncaught Dart errors, through the handlers that the
  app set before. Errors that the app reports with `OodleRum.addError`.
- `debugPrint` lines, and `print` lines with error or warning words, as
  console events.
- Android: uncaught JVM exceptions, and from Android 11 native crashes
  and ANRs that ended the app, from the system exit record. iOS: uncaught
  NSExceptions and fatal signals. A crash is sent at the next start, on
  the session that it ended. A crash reporter that was there before the
  SDK still gets the crash.
- ANRs (Android) and app hangs (iOS) from a main thread watchdog, which
  does not run in debug builds. Long tasks of the UI isolate. Memory
  warnings on iOS.

### Resources and traces

- HTTP requests of `dart:io` clients (`package:http`, dio), through
  `HttpOverrides`. `url_full` has the query string; remove it in
  `beforeSend` when it can hold personal data.
- Trace headers for the hosts in `allowedTracingUrls`, with the
  `tracecontext`, `b3`, `b3multi` and `datadog` propagators. A URL prefix
  matches only where a host or path part ends.
- A client span (OTLP/JSON on `/v1/rum/traces`) for each sampled request
  that gets trace headers, so the app is a service in Oodle APM.
  `sendClientSpans: false` turns it off.

### Session replay

- The SDK walks the widget tree after a frame and records the screen as
  rrweb events. On by default for 10% of the recorded sessions.
- `textAndInputPrivacy` is `maskAll` by default: no text of the app is
  recorded unless the app allows it with `OodlePrivacy(level: allow)`.
  Sensitive inputs (passwords, emails, phone numbers, credit cards,
  addresses) are masked at every level. Images, platform views and web
  views are placeholder boxes.
- `OodlePrivacy` sets the privacy of a subtree: `hidden`, `mask` or
  `allow`. Tap names and positions follow the same rules.

### Sending

- Events go to `/v1/rum/ingest` as a gzip NDJSON envelope, every 15 s,
  at once when the app goes to the background, and when a batch is full.
  Compression runs off the UI isolate.
- No event is lost offline or after a crash, and none is sent twice:
  each body has an id (`X-Oodle-Batch-Id`) that stays the same on every
  send and across restarts. The outbox on disk is removed only when its
  bodies have answers. On iOS the SDK asks for background time to finish
  its uploads.
- SDK files are kept out of device backups.
- User, tags, feature flags, tracking consent (`granted`, `pending`,
  `notGranted`), session sampling and `beforeSend`.

### Stack traces

- `dart run oodle_flutter:upload` uploads the R8 mapping and the
  Dart symbol files of a release build (`--r8-mapping`,
  `--dart-symbols`), so Oodle shows errors with source locations.

### A bug in the SDK does not reach the app

- All SDK code that the app's isolate runs goes through one guard: each
  public method, each timer and each callback. An exception in SDK code
  is logged and counted in the SDK telemetry (`sdk_internal_errors`), and
  the app goes on. The app's own functions (its error handlers, HTTP
  clients, `beforeSend`) run outside the guard, so their results and
  errors are as with no SDK.
- A configuration that the SDK cannot use turns the SDK off and does not
  stop the app. A native plugin that fails or never answers does not
  hold the app's start.
