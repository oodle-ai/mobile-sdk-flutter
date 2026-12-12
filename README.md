# oodle_flutter

Real User Monitoring for Flutter apps on [Oodle](https://oodle.ai). It
records screen views, taps, network requests, Dart errors, native
crashes, ANRs and app hangs, long tasks, vitals and session replays. The
data goes to the same RUM Explorer, Issues and Session Replay pages as the
browser SDK and the React Native SDK.

## Requirements

- Flutter 3.38 or later, Dart 3.10 or later.
- Android 7.0 (API level 24) or later.
- iOS 15.0 or later. The plugin builds with CocoaPods and with Swift
  Package Manager.
- A RUM API key from **Settings > API Keys** (RUM role). The key can only
  write RUM data, so it is safe in an app.

## Install

```bash
flutter pub add oodle_flutter
```

Build the app again after you add the package: it has native code.

## Quick start

```dart
import 'package:flutter/material.dart';
import 'package:oodle_flutter/oodle_flutter.dart';

const config = OodleRumConfig(
  instanceId: '<OODLE_INSTANCE_ID>',
  apiKey: '<OODLE_RUM_API_KEY>',
  endpoint: 'https://<COLLECTOR_DOMAIN>',
  service: 'my-app',
  env: 'production',
  allowedTracingUrls: ['api.example.com'],
);

Future<void> main() => OodleRum.runApp(config, () {
  runApp(const OodleRumApp(child: MyApp()));
});

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorObservers: [OodleNavigatorObserver()],
      initialRoute: '/',
      routes: {
        '/': (_) => const HomeScreen(),
        '/orders': (_) => const OrdersScreen(),
      },
    );
  }
}
```

The three parts:

- `OodleRum.runApp` makes the Flutter binding, starts the SDK, and then
  runs your function. It waits at most 3 s for the SDK; after that, the
  SDK starts in the background. With `trackConsole` on, the app runs in a
  zone that records `print` lines. Do not call
  `WidgetsFlutterBinding.ensureInitialized()` before `OodleRum.runApp`:
  Flutter reports an error when `runApp` runs in a zone other than the
  zone of the binding. If the app must make the binding first,
  `OodleRum.runApp` does not make the zone, and records `debugPrint`
  lines only.
- An app that catches errors with `runZonedGuarded` gives its handler as
  `onError`, and does not make a zone in its function:
  `OodleRum.runApp(config, () => runApp(...), onError: report)`. The
  binding keeps the zone that it was made in for all frame and input
  callbacks, and `OodleRum.runApp` makes the binding before your
  function runs. So a zone that your function makes does not get the
  errors of the UI.
- `OodleRumApp` goes above `MaterialApp` (or `CupertinoApp`, or
  `WidgetsApp`). It records taps and is the root of session replay. It
  only listens to pointers, and does not change how a touch is handled.
- `OodleNavigatorObserver` starts a view for each named route. Give a new
  instance to each navigator.

To start the SDK later (for example after consent), call
`await OodleRum.init(config)` yourself. Call it before the app makes its
HTTP clients: a client made before `init` is not recorded. Every other
method is safe to call before `init`. Calls that record data (views,
actions, errors, events, timings, operations) wait and run when `init`
is done, up to 100 calls.

A configuration that the SDK cannot use (an empty required value, an
`http://` endpoint for a public host) does not stop the app: `init`
returns `false`, logs the reason, and the SDK stays off.

## API

```dart
import 'package:oodle_flutter/oodle_flutter.dart';

OodleRum.runApp(config, appRunner, onError: ...)  // Future<void>
OodleRum.init(config)                            // Future<bool>
OodleRum.isInitialized()
OodleRum.startView(key, name: ..., attributes: ...)  // a screen
OodleRum.stopView([key])
OodleRum.reportViewLoaded(overwrite: false)      // the screen has its data
OodleRum.reportAppFullyDisplayed()               // first screen has its data (cold start)
OodleRum.addAction(name, attributes: ...)
OodleRum.addError(error, stackTrace: ..., attributes: ...)
OodleRum.addTiming(name)                         // time since the view started
OodleRum.trackEvent(name, properties: ...)
OodleRum.trackIsolateErrors(isolate)             // errors of an Isolate.spawn isolate
OodleRum.startOperation(name, key: ...)
OodleRum.succeedOperation(name, key: ..., attributes: ...)
OodleRum.failOperation(name, key: ..., reason: 'error', attributes: ...)
OodleRum.setUser(UserInfo(id: ..., name: ..., email: ..., extraInfo: {...}))
OodleRum.clearUser()
OodleRum.setTags(tags) / OodleRum.removeTag(key)
OodleRum.addFeatureFlag(name, value)
OodleRum.setTrackingConsent(TrackingConsent.granted | .pending | .notGranted)
OodleRum.getTrackingConsent()
OodleRum.stopSession()
OodleRum.getSessionId()                          // '' when there is none
OodleRum.flush()

OodleSessionReplay.start() / .stop() / .isRecording
```

Each method is guarded: a failure in the SDK is logged and never reaches
the app.

## Configuration

`OodleRumConfig` has these options:

| Option | Default | Description |
|--------|---------|-------------|
| `instanceId`, `apiKey`, `endpoint`, `service` | required | Where and as what the data is sent. The endpoint must use `https`, except for a local or private host |
| `env` | `''` | Environment |
| `version`, `build` | native values | App version and build number |
| `trackingConsent` | `TrackingConsent.granted` | `pending` keeps events on the device until `granted` |
| `sessionSampleRate` | `100` | Percentage of sessions recorded |
| `trackInteractions` | `true` | Taps, through `OodleRumApp` |
| `useSemanticsLabel` | `true` | Name taps by semantics labels and tooltips |
| `trackResources` | `true` | HTTP requests of `dart:io` clients (`package:http`, dio). See [Resources and traces](#resources-and-traces) |
| `trackErrors` | `true` | Flutter errors (`FlutterError.onError`) and uncaught Dart errors (`PlatformDispatcher.onError`, the zone of `OodleRum.runApp`) |
| `reportSilentFlutterErrors` | `false` | Also record the Flutter errors that Flutter marks as silent, such as an image that did not load |
| `trackConsole` | `true` | `debugPrint` lines, and `print` lines with error or warning words |
| `allowedTracingUrls` | `[]` | Requests that get trace headers. See [Resources and traces](#resources-and-traces) |
| `traceSampleRate` | `100` | Percentage of traced requests marked as sampled |
| `sendClientSpans` | `true` | A client span to Oodle APM for each sampled request that gets trace headers |
| `nativeCrashReporting` | `true` | JVM exceptions and system crash records (Android), NSExceptions and fatal signals (iOS) |
| `trackAnrs` | `true` | Main thread watchdog: ANRs (Android) and app hangs (iOS). On iOS, an app that ends while its main thread is blocked sends the hang as a crash at the next start. It does not run in debug builds |
| `anrThresholdMs` | 5000 Android, 2000 iOS | Main thread block that counts. At most 60000 |
| `longTaskThresholdMs` | `200` | UI isolate block that counts as a long task. `0` turns long tasks off; values under 50 become 50 |
| `vitals` | `true` | Frame rate, slow and frozen frames, memory and CPU per view |
| `tags` | `{}` | Tags on every event. Values become strings |
| `sessionReplay` | on, `sampleRate: 10` | A `SessionReplayConfig`, or `SessionReplayConfig.disabled`. See [Session replay](#session-replay) |
| `flushIntervalMs` | `15000` | Batch interval. The app going to the background and a full batch (50 items or 500 KB) send at once. While items wait, they are written to disk every 5 s. Values under 1000 give the default |
| `beforeSend` | none | Change an event, or return `null` to drop it. An event whose `beforeSend` throws is dropped |
| `verbosity` | `Verbosity.warn` | SDK log level: `debug`, `warn`, `error` or `none` |

## Views

`OodleNavigatorObserver` gives a view for each page route that has a name
(`RouteSettings.name`). The view name is the route name without its query
string or fragment, which can hold personal data. Dialogs, popups and
bottom sheets are not views: the page under them stays the current view.
When a page comes back to the top (after a pop), it is the current view
again.

```dart
MaterialApp(navigatorObservers: [OodleNavigatorObserver()]);
GoRouter(observers: [OodleNavigatorObserver()], routes: [...]);

// Your own names, or skip a route (return null):
OodleNavigatorObserver(
  viewInfoExtractor: (route) {
    final name = route.settings.name;
    if (name == null) return null;
    return OodleViewInfo(name: name, attributes: {'tab': 'orders'});
  },
);
```

`routeFilter` selects the routes that are views (default: `PageRoute`).
Without a navigator, call `OodleRum.startView(key, name: ...)` and
`OodleRum.stopView(key)` yourself.

Each view gets a load time (`view_loading_time_ms`): the time from its
start to its first frame. `OodleRum.reportViewLoaded()` replaces it with
the time of the call, for a screen that shows its data later than its
first frame.
`OodleRum.reportAppFullyDisplayed()` sets the time to full display of a
cold start: call it once, when the first screen shows its data.

## Taps

`OodleRumApp` records a tap when a touch with one finger moves 12 logical
pixels or less, ends within 1.5 s, and hits a widget with a tap handler
(a button, an `InkWell`, a `GestureDetector`, a list tile, and other
widgets). A touch that only scrolls a list is not a tap.

The action name is `<Component>(<label>)`, for example
`Button(Save draft)`. The label comes from the first of these that is
set:

1. an `OodleActionName` widget around the target,
2. a semantics label or a tooltip (with `useSemanticsLabel`),
3. the text in the target,
4. its icon.

A target without a label is named `<Component>(unknown)`.

```dart
OodleActionName(
  name: 'Submit order',
  child: FilledButton(onPressed: submit, child: const Text('Send')),
);
```

You set `OodleActionName`, so it is sent also where session replay masks
text. Three taps on one target within 1 s give a rage tap. An error
within 100 ms of a tap makes it an error tap.

`OodleRum.addAction(name)` records a custom action.

## Errors and crashes

With `trackErrors`, the SDK chains `FlutterError.onError` and
`PlatformDispatcher.instance.onError`. The handlers that were set before
it still run after it. Set your own handlers before `OodleRum.runApp`
(or `init`), or call the handler that you replace: a handler that does
not call the one before it stops the SDK from seeing the errors.

A Dart error does not end the app, so it is an error, not a crash
(`error_is_crash: 0`). The SDK records each error that reaches the
`onError` of `OodleRum.runApp`, then calls `onError`. An error that your
own `runZonedGuarded` catches does not reach the SDK; report it with
`OodleRum.addError(error, stackTrace: stack)`. When your
`FlutterError.onError` passes errors on to the zone, the SDK records
each one once.

Flutter marks some errors as silent (`FlutterErrorDetails.silent`), such
as an image that did not load, and does not print them in release
builds. The SDK does not record them unless `reportSilentFlutterErrors`
is on.

An uncaught error of an isolate that the app starts with `Isolate.spawn`
does not reach these handlers. Call
`OodleRum.trackIsolateErrors(isolate)` to record them (type
`IsolateError`; the isolate sends only the text of the error and of its
stack). `Isolate.run` and `compute` give the error to the caller.

Another SDK can add an error listener to the main isolate. The Dart VM
then gives the uncaught errors of the root zone (for example, a throw in
a timer) to the listeners only, and not to `PlatformDispatcher.onError`.
`OodleRum.runApp` is not in the root zone when it starts the app first,
so it records those errors in its zone. When another SDK starts first,
the app runs in the root zone: call
`OodleRum.trackIsolateErrors(Isolate.current)` after `OodleRum.init` (or
in the app function of `OodleRum.runApp`). Do not call it when no other
SDK listens: the VM then gives errors to the SDK's listener, and not to
`PlatformDispatcher.onError`, so a handler of the app does not run.

With `nativeCrashReporting`, native code writes a crash to disk when it
occurs:

- Android: uncaught JVM exceptions. From Android 11, also native crashes
  (a signal in the Flutter engine, in Dart code compiled to machine code,
  or in a native library) and ANRs that ended the app, from the system
  exit record.
- iOS: uncaught NSExceptions and fatal signals.

The next start sends the crash (`error_is_crash: 1`) on the session that
it ended, with the screen and the user of that time. The handlers chain:
a crash reporter that was there before the SDK still gets the crash.

With `trackAnrs`, a watchdog thread reports a main thread that does not
answer for `anrThresholdMs` as an ANR (Android) or an app hang (iOS).
Flutter runs Dart on the main thread, so the watchdog also finds a long
Dart task. The watchdog does not run in debug builds: a stop at a
breakpoint looks like a hang. On iOS, a memory warning is an error event
too.

`trackConsole` records `debugPrint` lines (level `log`, `warn` or
`error`, from the words in the line). It records a `print` line only when
the line has error or warning words, and only in the zone of
`OodleRum.runApp`. When the app's Flutter error handler prints an error
that the SDK has recorded, those lines are not recorded again.

## Resources and traces

With `trackResources`, the SDK sets `HttpOverrides.global`, so it sees
each `dart:io` `HttpClient` that the app makes after `init`. This
includes `package:http` (its `IOClient`) and the default adapter of dio.
An `HttpOverrides` that the app set before `init` still runs: the SDK
wraps the clients that it makes. Set your own `HttpOverrides.global`
before `init`; one set after `init` replaces the SDK's. Clients that do
not use `dart:io` (for example a client on the platform's own HTTP stack)
are not recorded.

A resource has the full URL of the request in `url_full`, with its query
string, as in other mobile RUM SDKs. If a query string can hold a token
or personal data, remove it in `beforeSend`:

```dart
final config = OodleRumConfig(
  // ...
  beforeSend: (event) {
    final url = event['url_full'];
    if (url is String) event['url_full'] = url.split(RegExp('[?#]')).first;
    return event;
  },
);
```

A request that matches `allowedTracingUrls` gets trace headers, and its
resource event records the trace (`trace_id`, `span_id`). An entry is one
of:

- a host: `'api.example.com'` matches that host and its subdomains;
- a URL prefix: `'https://api.example.com/v1'`. A prefix matches only
  where a host or path part ends, so `https://api.example.com` does not
  match `https://api.example.com.evil.net`;
- a `RegExp` or a `bool Function(String url)`, which gets the full URL;
- a `TracingUrl(match, propagators: [...])`, to select the header
  formats: `Propagator.tracecontext` (the default), `b3`, `b3multi`,
  `datadog`.

```dart
allowedTracingUrls: [
  'api.example.com',
  TracingUrl(
    RegExp(r'^https://legacy\.example\.com/'),
    propagators: [Propagator.tracecontext, Propagator.b3multi],
  ),
],
```

When the backend is traced too (with OpenTelemetry for `tracecontext`),
the backend's spans join that trace.

For each sampled request that gets trace headers, the SDK also sends a
client span to the collector's trace path (`/v1/rum/traces`, OTLP/JSON),
as the browser SDK does. The app is then a service in Oodle APM, under
its `service` name, and its span is the parent of the backend's spans:

- name: the HTTP method; kind: client
- `http.request.method`, `url.full`, `url.path`, `server.address`,
  `server.port`, `http.response.status_code`, and `error.type` with an
  error status when the request failed (4xx, 5xx, or no answer)
- `session.id`: the RUM session of the request
- resource: `service.name`, `service.version`,
  `deployment.environment.name`, `os.name`, `os.version`,
  `device.manufacturer`, `device.model.identifier`

`url.full` has no query string, fragment or user info: they can hold
tokens, and `beforeSend` does not see spans. A request whose
`traceparent` the app set itself gets no span: the app's own tracer
sends it. Set `sendClientSpans: false` to send no spans.

## User, tags and feature flags

```dart
OodleRum.setUser(const UserInfo(
  id: 'u-123',
  name: 'Ada',
  email: 'ada@example.com',
  extraInfo: {'plan': 'pro'},   // sent as the tag usr.plan
));
OodleRum.clearUser();

OodleRum.setTags({'team': 'checkout'});
OodleRum.removeTag('team');

OodleRum.addFeatureFlag('new_checkout', true);
```

The user, the tags and the feature flags go on every later event. These
calls work before `init` too. On a key that both set, a tag from
`setTags` wins over `tags` in the configuration.

## Consent

`trackingConsent` (in the configuration) and
`OodleRum.setTrackingConsent` take one of:

- `granted`: events are sent.
- `pending`: events are kept on the device, and sent when consent
  becomes `granted`.
- `notGranted`: queued events are deleted, and the SDK stops collection
  and session replay.

`init` sets the consent from the configuration. Set the first value
there, and call `setTrackingConsent` after `init` for later changes.

## Session replay

After a frame, the SDK walks the widget tree and describes each part of
the screen that draws something as a wireframe (position, colors, border,
text). It turns the wireframes into
[rrweb](https://github.com/rrweb-io/rrweb) events: a full snapshot first,
and the changes after it. The Oodle replay player plays them as it plays
browser sessions.

Replay is on by default for 10% of the recorded sessions:

```dart
sessionReplay: SessionReplayConfig(
  sampleRate: 10,          // percentage of recorded sessions
  textAndInputPrivacy: TextAndInputPrivacy.maskAll,
  touchPrivacy: TouchPrivacy.show,
  startRecordingImmediately: true,  // false: wait for OodleSessionReplay.start()
),
```

Use `sessionReplay: SessionReplayConfig.disabled` to turn it off.
Recording also needs consent `granted`.

Privacy:

- `textAndInputPrivacy`: `maskAll` (default), `maskAllInputs` or
  `maskSensitiveInputs`. Under `maskAll` no text of the app is recorded.
- Sensitive inputs are masked at every level: obscured text fields
  (passwords), fields with an email, phone, password or address
  keyboard, and fields with autofill hints for passwords, one-time codes,
  emails, phone numbers, credit cards and addresses.
- Images, platform views and web views are recorded as placeholder boxes.
  Icons and small drawings (`CustomPaint`) are recorded as pictures: they
  are the app's own graphics.
- `touchPrivacy: TouchPrivacy.hide` leaves touches out.
- `OodlePrivacy` sets the privacy of one subtree. The nearest one above a
  widget sets its level:

```dart
OodlePrivacy(level: PrivacyLevel.hidden, child: CardDetails());  // an empty box
OodlePrivacy(level: PrivacyLevel.mask, child: Inbox());           // text masked
OodlePrivacy(level: PrivacyLevel.allow, child: ProductList());    // text shown
```

`privacyByWidgetType` sets a level for every use of a widget type, as
if each one were in an `OodlePrivacy`. The type must be the exact type
of the widget, not a supertype:

```dart
sessionReplay: SessionReplayConfig(
  privacyByWidgetType: {CardNumberField: PrivacyLevel.hidden},
),
```

Tap actions follow the same rules. A tap inside a `hidden` or `mask`
subtree, or anywhere under `maskAll` (except in an `allow` subtree), is
named only by its `OodleActionName`, or else by its component
(`Button(unknown)`): no text, semantics label or tooltip of the target is
sent. The tap position is not sent there, nor anywhere with
`TouchPrivacy.hide`. With replay off, `maskAll` does not apply to taps
(nothing is recorded); `hidden` and `mask` subtrees still apply. With
replay on, `maskAll` applies to the taps of every session, also those
that `sampleRate` does not record, so a button has the same name in each
session.

## Readable stack traces

Release builds can rename the Java and Kotlin classes (R8), and Dart
stack traces have no symbols when the build uses `--split-debug-info`
(with or without `--obfuscate`). Upload the R8 mapping and the Dart
symbol files after each release build, with the version and build number
that the app sends. Oodle then shows errors and crashes with source file
names and lines.

```bash
flutter build apk --release --obfuscate --split-debug-info=build/symbols

export OODLE_API_URL=https://<API_DOMAIN> OODLE_INSTANCE=<INSTANCE_ID> OODLE_API_KEY=<API_KEY>

dart run oodle_flutter:upload --service my-app --version 1.4.0 --build 112 \
  --r8-mapping build/app/outputs/mapping/release/mapping.txt \
  --dart-symbols build/symbols
```

- `--dart-symbols` takes the `--split-debug-info` directory (one
  `.symbols` file for each target architecture) or one `.symbols` file.
- Give `--r8-mapping`, `--dart-symbols`, or both. On iOS, give
  `--dart-symbols` only.
- `--api-url`, `--instance` and `--api-key` can replace the environment
  variables.
- The tool exits with 0 when every file was uploaded, 1 when the API
  refused one, and 2 for a wrong command line.

The API key must be able to change RUM settings. Do not use the RUM key
that is in the app.

## How it works

| Part | Where |
|------|-------|
| Sessions, views, taps, requests, errors, batching, offline queue, replay walk and rrweb conversion | Dart (`lib/`) |
| Device facts, the storage directory, crash capture, the main thread watchdog, memory and CPU samples, connectivity, the iOS background task | Native plugin (`android/`, `ios/`) |

Data goes to `POST <endpoint>/v1/rum/ingest` as a gzip NDJSON envelope,
the same protocol as the browser SDK. Each body has an id that stays the
same on every send, so the collector stores a body that is sent again
only once. Unsent data is written to the device when the app goes to the
background or a send fails, and is sent on the next start. On iOS the SDK
asks the system for time to finish its uploads in the background. A
native crash is written to disk when it occurs and sent on the next
start, on the session that it ended.

Without the native plugin (a unit test, a platform that the plugin does
not support), the SDK runs from Dart alone, without crash capture, ANR
detection and native vitals.

## Example app

`example/` is Fieldwork, a small field service app with the SDK set up as
an app sets it up (`example/lib/telemetry/oodle.dart`): `OodleRum.runApp`,
`OodleRumApp`, `OodleNavigatorObserver`, `OodlePrivacy`, traced requests,
and buttons that make a Dart error, a native crash and a long task. See
[example/README.md](example/README.md) to run it against your instance or
the local mock collector.

## Develop

```bash
flutter pub get
dart format --output=none --set-exit-if-changed .
flutter analyze
flutter test

# The replay tests write their rrweb events to build/rrweb. rrweb's own
# player replays them and checks the result (Node 22 or later):
(cd tool && npm ci && node rrweb-check.mjs ../build/rrweb)

# The Kotlin unit tests of the Android plugin:
(cd example/android && ./gradlew :oodle_flutter:testDebugUnitTest)

# A local collector on :4318 that writes what it receives:
node tool/mock-collector.mjs --out .collector
```

Point an emulator at the mock collector with
`endpoint: 'http://10.0.2.2:4318'` (Android) or `'http://localhost:4318'`
(iOS simulator). Plain HTTP is accepted only for local and private hosts.

### Compare with other mobile RUM SDKs

The example app also runs two reference SDKs: the first one
(`example/lib/telemetry/reference.dart`) and a second one
(`example/lib/telemetry/sentry.dart`). `scripts/compare/run.sh` runs the
same soak walks with Oodle and one reference SDK in one app (parity),
then with each SDK alone (cost). The mock collector stores the data of
all SDKs. Set `REFERENCE` to choose the reference SDK: `reference` (the
default) or `sentry` (the second one).

```bash
# An Android emulator or an iOS simulator must run.
scripts/ci/build-example.sh android both      # or: ios both
REFERENCE=sentry scripts/compare/run.sh android <apk or .app> /tmp/compare

# Parity only, with 4 launches; or a short cost run only.
REFERENCE=sentry SKIP_COST=1 PARITY_LAUNCHES=4 scripts/compare/run.sh android <apk> /tmp/compare
REFERENCE=sentry SKIP_PARITY=1 ROUNDS=3 LAUNCHES=1 scripts/compare/run.sh android <apk> /tmp/compare
```

The reports are `parity/parity.md` and `cost/cost.md` in the output
folder. The build for CI is x86_64. On an arm64 emulator (Apple
silicon), build with `--target-platform android-arm64` and the same
`--dart-define` values as `build-example.sh`.

In CI, `compare.yml` runs each day with the first reference SDK (replay
on and off) and with the second one (replay on). Start it by hand with
the input `reference` to choose the reference SDK.

To measure what Oodle adds to an app that already has a reference SDK,
run the cost part with no SDK, that SDK alone and both together. The
load settings and the app's own measures of its response (frames,
screen change, tap and request times) are optional:

```bash
gh workflow run compare.yml -f reference=sentry \
  -f providers="none sentry both-sentry" -f rows=200 -f vitals=on
```

The cost part runs 6 rounds. For a run of a fixed duration, add
`-f cost_minutes=15` (or `30`): each SDK setup then gets at least that
many minutes of launches.

To see CPU and memory over time, add `-f endurance_min=30`: each SDK
setup then gets one long walk of that duration, in place of the parity
and cost parts. The run fails when an SDK does not record replay to the
end of its walk. For a local run, do `npm ci` in `tool/` first.

For a local run, set `PROVIDERS`, `COST_STEPS`, `COST_STEP_MS`,
`COST_ROWS`, `COST_VITALS` and `COST_MINUTES` for `run.sh`. `scripts/compare/report.mjs`
makes one chart for each measure from the `cost.json` files of runs with
different loads.

## License

Apache-2.0. See [LICENSE](LICENSE).
