# Changelog

## Unreleased

- iOS: a hang that the app does not come back from is reported as a crash
  (`error_source` `app_hang`, `exception_type` `AppHang`) at the next
  start, on the session that hung. Before, only a hang that ended was
  reported. It has no stack, and needs `trackAnrs` (on by default).
- Docs: how to record the errors of the root zone when another SDK has an
  error listener on the main isolate and Oodle did not start first
  (`OodleRum.trackIsolateErrors(Isolate.current)`).

## 0.1.1

### Fixes

- A semantics label, tooltip or `OodleActionName` that wraps a tap target
  names it also when a `Material` or a `Card` is between them. A list card
  with a semantics label above its `InkWell` was named `InkWell(unknown)`.
  A label above an element that holds other widgets too names that group,
  so it does not name each target in it.
- The time spent on a view (`view_time_spent_ms`) does not include the
  time in the background. A view that the app returns to goes on as one
  view, as before, but its time stops while the app is away. Before, a
  screen left open in the background for an hour had an hour of time on
  it. The closing update of a view that the app left (a new screen or a
  new session after the return) has the time until the app left it.
- Timestamps stay right after a return to the app. The SDK corrects the
  device clock from the `Date` header of the collector's answers. An
  answer that the app read after the OS stopped it in the background
  had a round trip of the time away, and the SDK moved all later
  timestamps back by half of it, until the next answer. In the compare
  runs, the start of a view moved by 2 to 6 s on iOS. Answers with a
  round trip of more than 2 s are not used now.

### Performance

- `init` asks the native plugin for the storage directory, the device
  facts, the connectivity and the crash of the last run at the same time,
  not one after another. Each is a trip to a native thread and back, and
  `OodleRum.runApp` waits for `init` before the app's first frame. When
  the plugin does not answer, `init` waits 2 s, not 8 s.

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
  Manager. The Android plugin builds with the Android Gradle plugin 8
  and 9.

### Sessions and views

- A session ends after 15 minutes without user activity, and lasts at
  most 4 hours. Only user activity (a tap, a new screen, a return to the
  app, a Dart error) starts a session. Each launch starts a session of
  its own, linked to the last one (`session_previous_id`).
- A view is sent as numbered updates, with its time spent, its load
  time (the time to its first frame, or the time of
  `OodleRum.reportViewLoaded`) and its vitals: frame rate, slow and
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
  app set before, and the errors that reach the `onError` of
  `OodleRum.runApp`. Errors that the app reports with
  `OodleRum.addError`. Flutter errors that Flutter marks as silent are
  left out unless `reportSilentFlutterErrors` is on.
- `OodleRum.trackIsolateErrors` records the uncaught errors of an
  isolate from `Isolate.spawn`.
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
  `allow`, and `privacyByWidgetType` sets it for each use of a widget
  type. Tap names and positions follow the same rules.

### Sending

- Events go to `/v1/rum/ingest` as a gzip NDJSON envelope, every 15 s,
  at once when the app goes to the background, and when a batch is full.
  Compression runs off the UI isolate.
- No event is lost offline or after a crash, and none is sent twice:
  each body has an id (`X-Oodle-Batch-Id`) that stays the same on every
  send and across restarts. The outbox on disk is removed only when its
  bodies have answers. A failed body waits for the `Retry-After` of the
  answer. On iOS the SDK asks for background time to finish its
  uploads.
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
