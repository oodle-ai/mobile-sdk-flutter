# mobile-sdk-flutter

Flutter RUM SDK for Oodle (`oodle_flutter`). Dart does the work; the
native plugin (`android/`, `ios/`) only does what Dart cannot.

You are the owner and long-term maintainer of this codebase, and its design is up to you.

The SDK is a port of the React Native SDK (`oodle-ai/mobile-sdk-reactnative`):
the same wire format, constants, order of steps and edge cases. Both send
to one collector and one replay player, so a change of behavior here
usually needs the same change there, and the other way. Its `AGENTS.md`
has the history of the rules below. Names follow it (`SESSION_TIMEOUT_MS`
is `sessionTimeoutMs`, `kebab-case.ts` is `snake_case.dart`), so one
search finds a rule in both.

## The wire contract is the browser SDK's

The SDK posts the browser SDK's NDJSON envelope to `/v1/rum/ingest`, and
the collector reads all SDKs with one schema. Keep these rules, or
sessions and views are counted wrong:

- Every event has `log_record_uid`; one event per session has
  `session_is_new: 1`. A view is sent as numbered updates
  (`view_update_seq`): the first has `view_is_new: 1`, the last
  `view_is_active: 0`.
- Do not add a wire field: the collector drops a field that its schema
  does not name. A new field needs a collector change first, then an
  entry in the React Native SDK's `scripts/collector-fields.json`, then
  the same entry in `tool/collector-fields.json` (a byte-for-byte copy).
  The Dart tests and the device checks fail on a field not in the list.
  `tool/mock-collector.mjs` is a copy too; change both together.
- Telemetry counter names (`telemetry.dart`) are fixed for the same
  reason; `tap_fiber_missing` keeps its React Native name.
- A client span goes out only for a trace that this SDK or the reference
  SDK started: the app's own tracer sends the span of a `traceparent`
  that the app set. `beforeSend` does not see spans, so a span's
  `url.full` has no query string.

## Sending: lose nothing, send nothing twice

An app release is the only way to fix a shipped SDK, so the transport
(`lib/src/core/transport.dart`) keeps these rules:

- Only answers from the collector (429, 5xx) count toward the retry
  limit. A send that cannot reach the collector backs off and tries
  again until the body is too old: a phone can be offline for hours.
  After a 429 or 5xx the body waits for the `Retry-After` of the answer
  when it is longer than the backoff. The collector sends one when
  another send of the same batch id is still being stored; a send
  before then gets the same answer. The wait has a limit, so a wrong
  header cannot stop the sends for hours.
- Every body has an id (`X-Oodle-Batch-Id`) that stays the same on every
  send and across restarts. A body is sent again when its answer was
  lost, and the collector stores a body with one id once.
- The outbox on disk is the only copy of what it holds. Remove it only
  when its bodies have answers. The retry queue is oldest first, so
  replay segments arrive in order. A crash is never rate limited.
- Writes run on the I/O threads, except on the way to the background:
  there the outbox, the session and the saved context are written
  synchronously. A backgrounded app can get too little CPU for a queued
  write to run before the OS ends it. Each step on that way has its own
  guard, so a step that fails does not stop the outbox write.
- The SDK's uploads carry `internalRequestHeader`. The resource tracker
  removes it and skips the request; otherwise each upload records itself
  and feeds the next upload.
- A Dart error does not end the app, so there is no fatal path. Only a
  native crash, read at the next start, has `error_is_crash: 1`.

## A bug in the SDK never reaches the app

An exception that leaves SDK code reaches the app's zone or
`PlatformDispatcher.onError`: the SDK's own tracker then reports it as an
app error, and a release app can end. All SDK code that the app's isolate
runs goes through `lib/src/core/guard.dart`. The guard logs each
exception and counts it in `sdk_internal_errors`, the only sign of an SDK
bug. `test/guard_test.dart` enforces:

- No raw `Timer(`, `Timer.periodic(`, `Timer.run(`, `Future.delayed(`,
  `Future.microtask(`, `scheduleMicrotask(`, `add*FrameCallback(` or
  `scheduleFrameCallback(` in `lib/` outside `guard.dart` and
  `timers.dart`. Use `safeTimer`, `safePeriodic`, `safeFrame`,
  `safePostFrame`, or the `runLater` / `runEvery` / `afterFrame` hooks of
  `timers.dart`, which tests replace with a fake clock.
- No `unawaited(`: it hides a future from the analyzer but does not catch
  its failure. End the future with `guardFuture`. `analysis_options.yaml`
  makes `unawaited_futures` and `discarded_futures` errors.
- A callback that must run app code outside the guard has
  `// unguarded: <reason>` on the line before it.
- Kotlin: each callback that the platform calls runs its body in
  `safely { }` or `safe()` (`Safe.kt`), or in a `try` that catches
  `Throwable`. An exception on any thread ends the app.
- Swift cannot catch a trap: no `as!`, `try!` or force unwrap, and a
  float becomes an integer only through `finiteInt` or `finiteInt64`. A
  line that needs one has `// force: <reason>` or `// trap-free: <reason>`
  on the line before it.

Rules that no static check finds:

- SDK timers and futures run in `sdkZone`, so their errors stay there.
- In a wrapper around an app function (an HTTP client, an error handler,
  `debugPrint`, `beforeSend`, a navigator callback), the SDK's part runs
  in `guard` and the app's function runs outside it, with its result,
  exceptions and arguments unchanged.
- Keep top-level initializers trivial: Dart runs them at first access,
  outside any guard.
- The SDK logger writes through `debugPrint` with `logPrefix`, never
  `print`; the console tracker skips that prefix.
- `init` waits for each native call, and `OodleRum.runApp` for `init`,
  for a bounded time: a plugin that never answers must not hold the
  app's start. `native.dart` checks the form of each result.

`test/chaos_test.dart` breaks one part at a time (the plugin, the
collector, storage, `beforeSend`) and runs the same app script as with no
SDK; the app must see the same results. A new hook into the app needs a
step in that script.

## runApp, the binding and the print zone

Only a zone sees `print` lines, so `OodleRum.runApp` runs the app in one.
Flutter reports an error when `runApp` runs in a zone other than the
zone of the binding. So `OodleRum.runApp` makes the binding inside its
zone, and makes no zone when the app made the binding first (it then
records `debugPrint` lines only). Keep `ensureInitialized` out of the
example's `main` before `OodleRum.runApp`.

## Native code does little

Dart code is the same on both platforms and runs in unit tests, so Dart
does the work. Native code only gives device facts, the storage
directory (out of device backups), crash capture, the main thread
watchdog, memory and CPU samples, connectivity, iOS memory warnings and
the iOS background task. Do not move logic to native code.

- `lib/src/core/native.dart` is the method channel contract
  (`ai.oodle.rum/native`): names, arguments and JSON result shapes.
  Change Dart, Kotlin and Swift together. Without the plugin every call
  gives its fallback, and the SDK runs from Dart alone.
- Flutter runs Dart on the main thread, so the watchdog also finds long
  Dart tasks. It does not run in debug builds: a breakpoint would be an
  ANR.
- Android reads native crashes and ANR kills from the system exit record
  (API 30 and later); the JVM handler cannot see them. Each crash handler
  calls the one installed before it: customers who move from another
  SDK run both in one app.
- The iOS signal handler runs on an alternate stack: a stack overflow
  leaves no room on the thread stack.
- iOS builds with CocoaPods (`oodle_flutter.podspec`) and with Swift
  Package Manager (`Package.swift`). Keep their sources and platform
  versions the same.

## A hang that ends the app is a crash

iOS gives no record of why it ended an app, so the hang watchdog writes
`crash-hang.json` once the main thread is blocked past the threshold, and
the block that it sent to the main thread removes it when it runs. A file
that is still there at the next start is a fatal hang. There is none in
the background or under a debugger. A crash file of the same run wins
over it (`consumeUnsafeWithDirectory`).

## Sessions, views, taps and replay

- A session ends after 15 minutes without user activity (a tap or other
  action, a new view, a return to the app, a Dart error). Background
  work passes `activity: false`; otherwise an app left open on one screen
  starts a new session every 15 minutes. Each launch starts a session of
  its own, linked to the last one.
- A return to the app goes on with the view it left, but the view's time
  stops while the app is away: time spent is the time on the screen.
  Each view is closed once: readers take a view's vitals from its
  closing update.
- The clock offset (`clock.dart`) comes only from answers with a round
  trip of 2 s or less. An answer that the app read after the OS stopped
  it in the background moved every later timestamp back by half the
  time away.
- A tap is a short touch on a widget with a live tap handler, as in the
  reference SDK. `OodleRumApp` uses a translucent `Listener` and never
  joins the gesture arena. `tap_fiber_missing` counts touches with no
  element: Flutter internals changed. A tap is held for
  `errorTapWindowMs`; an error in that time makes it an error tap.
- `walker.dart` gives wireframes of the same form as the React Native
  native walkers, and `rrweb.dart` must give the same events as the React
  Native SDK: the Oodle player reads both. A walk runs in short slices
  with a total budget and a node limit, so it does not hold a frame. A
  frame between two slices can move the boxes, so the walk reads each box
  again after a frame, and the next capture walks again. The diff and
  the serialization run in later turns. A `truncated` snapshot keeps the
  views after its last node.
- The SDK adds no error listener to the main isolate by itself: the VM
  then stops calling `PlatformDispatcher.onError`, and the app's handler
  gets no error. When another SDK has a listener and Oodle did not start
  first, the app calls `OodleRum.trackIsolateErrors(Isolate.current)`
  (the example does, `example/lib/telemetry/oodle.dart`).
- Rage taps are counted per widget (element), not per name: under
  `maskAll`, different buttons have the same name.
- `maskAll` removes tap text only while replay is on (`masksTapText`), so
  a button has one name in every session.
- `tool/rrweb-check.mjs` replays the events that the replay tests write to
  `build/rrweb` with rrweb's own `Replayer`. Keep rrweb pinned
  (`tool/package.json`) to the versions of the Oodle frontend.

## Tests and CI

```bash
dart format --output=none --set-exit-if-changed . && flutter analyze && flutter test
(cd tool && npm ci && node rrweb-check.mjs ../build/rrweb)              # after flutter test
(cd example/android && ./gradlew :oodle_flutter:testDebugUnitTest)  # Kotlin tests
```

- `ci.yml` runs these checks on Flutter 3.38, stable and beta, and
  `flutter pub publish --dry-run`. A beta failure does not fail the
  workflow: it is the warning that a Flutter change breaks the SDK, which
  reads the widget and render trees. `build-oldest` builds the example
  APK on Flutter 3.38, for the Kotlin and Gradle parts. Then it builds the
  example with this SDK and the reference SDK, and runs it on an Android
  emulator and an iOS simulator against the mock collector: a smoke run,
  then the scenarios of `scripts/ci/`. The Android job also runs the
  Kotlin tests. Its APK is obfuscated (`OBFUSCATE=1`), so code that reads
  class names (`runtimeType`) must work with other names. The checks of
  the runs read messages and labels, never Dart type names. The app reads each scenario from the mock
  collector, so a new scenario needs no native change.
- `compare.yml` (each day, `scripts/compare/`) checks parity and cost
  against the reference SDK. Where the two differ and it is not clear
  which is right, do what the reference SDK does, as its data shows.
  `parity-allowlist.json` explains each known difference; an entry with
  `"reference": "sentry"` is for the second reference SDK.
  The views of the two SDKs are paired in the order of their start.
  `view-chain` fails when an Oodle view is not closed when the next one
  starts. The reference SDK leaves about one view of each launch open,
  or closes it late (`view-chain (reference)`), so `time-spent` compares
  only pairs that both SDKs closed in time. The reference SDK reports a
  block of the UI thread twice (from native code and from Dart):
  `long-tasks` counts tasks within 100 ms of each other once.
- A second reference SDK (`example/lib/telemetry/sentry.dart`) is a peer
  of the first: `REFERENCE=sentry scripts/compare/run.sh`, providers
  `sentry` and `both-sentry`. It has no view or action events. Its
  actions, taps, screens of replaced routes and HTTP requests are
  breadcrumbs, which it sends only with a later error or transaction and
  in the replay. So `parity.mjs` makes those checks info for it, and
  finds a launch by the tags of its events (`fixture.process`,
  `fixture.scenario`). Its envelopes arrive at the mock collector on
  `/api/<project>/envelope/` (`tool/sentry-intake.mjs`, tested by
  `node --test tool/sentry-intake.test.mjs`). The React Native SDK's copy
  of the mock collector does not have this part. `scripts/ci/scenarios.sh`
  also runs the Dart error and the crashes with it next to Oodle, in both
  orders (`SECOND_REFERENCE=off` skips them).
- `sentry_flutter` is pinned to 9.x: 10.x needs Flutter 3.44, and the
  `check (3.38.x)` job resolves the example too.
- CI shell scripts use `set -euo pipefail`. Do not stop reading a pipe
  early (`head`, `grep -q`): the writer gets SIGPIPE and the script stops
  at random.
  A measure of a process that is gone (`cpu_ms`, `mem_kb`) fails too:
  end it with `|| true` where the app can have ended.
- The CI taps of a soak launch come in a tap window: the walk stops at
  its middle step (`/fixture/tap-window` of the mock collector) until
  `soak.sh` made its taps. A tap at a fixed time could come while the
  walk changed the screen; then no widget handled it, and `taps` failed
  with no SDK at fault.
- The example app is as large as a real app: each tab screen also holds a
  board with thousands of records that change, pictures, animations and a
  deep widget tree (`example/lib/screens/board.dart`). A scenario with
  `still` leaves the board out: Android reads the tab positions for the
  taps of CI only from a screen with no motion. Keep the middle of the
  screen on the "Start shift" button; the smoke run taps there.
- The crash-reporters jobs of `compare.yml`
  (`scripts/compare/crash-reporters.sh`) make real faults with Oodle and
  both reference SDKs started in each order. A report that the others
  get without Oodle, and lose with it, is Oodle's fault.
  `crash-reporters-allowlist.json` explains each known failure. iOS has
  no block cases: the simulator takes debug builds only, and the Oodle
  watchdog does not run in them.
- The cost runs compare no SDK, the reference SDK, and Oodle added next
  to it. With `live` (`LIVE=1`), Oodle and the reference SDK send to their
  real servers; the secrets `OODLE_PERF_*` and `REFERENCE_PROBE_*` hold
  the credentials. A live build and its logs hold them too: this repo is
  public, so the job prints no build log and uploads only the measures.
- A step that downloads dependencies runs through `scripts/ci/retry.sh`.
  A build runs again only through
  `retry.sh --transient`, and only when its log has a failed-download line
  of Gradle or CocoaPods (a 429 or 5xx answer, a timeout). Do not retry a
  check or a test.

## Release

1. Set the version in `pubspec.yaml` and `lib/src/version.dart`
   (`test/version_test.dart` checks that they match; the podspec reads
   `pubspec.yaml`). Add a `CHANGELOG.md` entry. Merge to `main`.
2. Push the tag `v<version>`. `publish.yml` checks that the tag matches
   `pubspec.yaml`, runs analyze and test, and publishes through pub.dev
   automated publishing (an OIDC token, no secret) in the GitHub
   environment `pub.dev`.
3. The first version is published by hand (`flutter pub publish` from a
   clean checkout of the tag). Then, on the pub.dev admin page of the
   package, enable publishing from GitHub Actions for
   `oodle-ai/mobile-sdk-flutter` with the tag pattern `v{{version}}`,
   and require the environment `pub.dev`. Create that environment in the
   repository settings.

`.pubignore` keeps CI, scripts, tools, tests and these notes out of the
package. It replaces `.gitignore` for pub, so a new `.gitignore` entry
goes there too.

This repo is public. Do not name other vendors or their products in
files, branch names or commit messages: call the SDK that the comparison
runs "the reference SDK", and other SDKs "other mobile RUM SDKs". Only
identifiers that code needs keep a vendor name.

Write new prose and comments in Simplified Technical English.
