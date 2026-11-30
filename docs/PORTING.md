# Port of the React Native SDK: working contract

This file is the contract between the agents that port
`../mobile-sdk-reactnative` (the RN SDK) to this Flutter plugin. It is
deleted when the port is merged; `AGENTS.md` then holds what stays true.

## Rules for every agent

1. Read `../mobile-sdk-reactnative/AGENTS.md` first. Each rule in it
   applies here, except where this file says otherwise. Read the RN files
   that you port in full before you write Dart.
2. Port behavior 1:1: the same constants, the same order of steps, the
   same field names and values, the same edge cases. Keep the "why"
   comments (rewritten for Flutter where needed). Do not invent new
   wire fields: the collector drops a field that it does not know
   (`../mobile-sdk-reactnative/scripts/collector-fields.json`).
3. Names: an RN export keeps its name in lowerCamelCase
   (`SESSION_TIMEOUT_MS` → `sessionTimeoutMs`, `getSession` →
   `getSession`). Types keep PascalCase. `kebab-case.ts` →
   `snake_case.dart`. Module state is top-level private variables, as in
   RN; each module has a `resetX()` test hook where RN has one.
4. Edit only the paths that you own (table below). All agents work in
   the same directory at the same time. Do not run git commands that
   change the tree or the index (no commit, stash, checkout, reset, add).
   Do not edit `pubspec.yaml`, `analysis_options.yaml`,
   `lib/oodle_rum_flutter.dart`, or a file of another owner: put the
   change that you need in your final report.
5. Files marked `// STUB(<owner>)` hold the signatures that other
   modules call. The owner replaces the bodies and may add functions,
   but must keep each signature in the stub (other agents code against
   them). If a signature must change, keep the old one working and say
   so in your report.
6. All SDK code that the app's isolate runs goes through
   `lib/src/core/guard.dart` (`guard`, `guardVoid`, `guardAsync`,
   `guardFuture`, `guarded*`, `safeTimer`, `safePeriodic`,
   `safePostFrame`, `safeFrame`, `sdkZone`). No raw `Timer(`,
   `Timer.periodic(`, `Future.delayed(`, `scheduleMicrotask(` or
   `addPostFrameCallback(` outside guard.dart. A callback that must run
   the app's code outside the guard has `// unguarded: <reason>` on the
   line before it. In a wrapper around an app function, the SDK's part
   runs in `guard`, and the app's function runs outside it, with its
   result, exceptions and arguments unchanged.
7. `analysis_options.yaml` makes `unawaited_futures` and
   `discarded_futures` errors. End a future that nothing waits for with
   `guardFuture(...)`.
8. Write new comments and docs in ASD-STE100 Simplified Technical
   English: short sentences, active voice, the reason for a rule and
   what breaks without it. No dates, ticket ids or measured values in
   comments. This repo is public: do not name other vendors (say "the
   reference SDK" or "other mobile RUM SDKs"), except identifiers that
   code needs.
9. Run `flutter analyze` and `flutter test test/<your files>` and keep
   your files clean. Analyzer errors in files that you do not own are
   not yours; tell the lead in your report if they block you.
10. Final report: the files you wrote, what is ported, what is not and
    why, the tests and their result, any dependency or export to add,
    and any signature that another owner must give you.

## Differences from RN that apply to all

- Native calls are asynchronous (method channel). There is no
  synchronous native call. Storage is Dart (`dart:io` sync file APIs in
  the directory from `native.getStorageDir()`), so the outbox and the
  session can still be written synchronously on the way to the
  background.
- A Dart error does not end the app. So there is no JS-fatal path: no
  `holdSends` on a fatal, no `js_crash_marker`, no
  `FATAL_HANDOFF_DELAY_MS`. Dart errors are `error_is_crash: 0`,
  `error_handling: unhandled`. Only a native crash, read at the next
  start, is `error_is_crash: 1`.
- Envelope and context values: `sdk_name: "flutter"`,
  `platform: "flutter"`, `process_runtime_name: "Flutter"`,
  `process_runtime_version`: the Dart version
  (`Platform.version`, first word). OTLP scope name: `oodle_rum_flutter`.
- Telemetry counter names are fixed (`lib/src/core/telemetry.dart`).
- `actionNameAttribute` does not exist: the `OodleActionName` widget
  names a tap. `useAccessibilityLabel` is `useSemanticsLabel`.
- `trackConsole` records `print` lines (a zone in `OodleRum.runApp`)
  and `debugPrint` lines. The SDK's own logger writes through the
  original `debugPrint` and must not record itself.
- The SDK's own uploads set the header `internalRequestHeader`
  (`lib/src/core/internal.dart`). The resource tracker removes it and
  does not record the request.

## Ownership

| Owner | Paths | Ports from RN |
|---|---|---|
| lead | `pubspec.yaml`, `analysis_options.yaml`, `lib/oodle_rum_flutter.dart`, `lib/src/version.dart`, `lib/src/core/{guard,logger,ids,clock,config,telemetry,internal,privacy,native}.dart`, `docs/`, `README.md`, `AGENTS.md`, `CHANGELOG.md` | — |
| B1 core | `lib/src/rum.dart`, `lib/src/core/{session,context,consent,user,tags,flags,rate_limiter,size,storage,transport}.dart`, `lib/src/events/{emit,view_state,views,lifecycle}.dart`, `lib/src/navigation/`, tests `test/{session,transport,views,lifecycle,navigation,context,config,clock,emit}_test.dart` | `src/rum.ts`, `src/core/*` (not tracing, otlp), `src/events/{emit,view-state,views,lifecycle}.ts`, `src/navigation/` |
| B2 events | `lib/src/core/{tracing,otlp}.dart`, `lib/src/events/{actions,tap_target,held_tap,errors,resources,spans,longtasks,vitals}.dart`, `lib/src/widgets/oodle_rum_app.dart`, tests `test/{actions,tap_target,errors,resources,tracing,longtasks,vitals}_test.dart` | `src/core/{tracing,otlp}.ts`, `src/events/{actions,tap-target,held-tap,press-tracking,errors,resources,spans,longtasks}.ts`, `src/react/OodleProvider.tsx` |
| B3 replay | `lib/src/replay/`, `lib/src/widgets/oodle_privacy.dart`, `tool/rrweb-check.mjs`, `tool/package.json`, tests `test/{rrweb,recorder,walker,privacy}_test.dart` | `src/replay/*`, `src/react/OodlePrivacy.tsx`, node mapping of `ios/WireframeWalker.swift` and `android/.../WireframeCapture.kt` |
| B4 Android | `android/` | `android/src/main/java/ai/oodle/rum/*` (not `WireframeCapture.kt`) |
| B5 iOS | `ios/` | `ios/*` (not `WireframeWalker.swift`; no `postGzip`) |
| B6 tooling | `bin/`, `tool/` (not B3's files), `example/`, `scripts/`, `.github/`, `test/{collector_fields,version}_test.dart` | `bin/`, `scripts/`, `.github/`, `fixtures/fieldwork`, `test/{version,ios-upload}.test.ts` |

The lead writes `test/{sdk,chaos,fuzz,guard}_test.dart` after the merge.

## Cross-owner calls

The stubs list them; this is the map of who calls whom.

- **B1 → B2:** `rum.dart` calls `actions.dart` (`addAction`, `trackEvent`,
  `addTiming`, operations), `errors.dart` (`addError`,
  `installErrorTracking`, `runWithConsoleTracking`, `reportPendingCrash`,
  `drainNativeEvents`), `resources.dart`, `longtasks.dart`,
  `vitals.dart` (`startVitals`, `stopVitals`). `views.dart` calls
  `vitals.takeVitals()` (synchronous) for each view update.
  `transport.dart` calls `otlp.buildTraceBody` for the spans body.
- **B1 → B3:** `rum.dart` and `lifecycle.dart` call `recorder.dart`
  (`initReplay`, `syncRecording`, start/stop, background/foreground,
  `onReplaySessionRenew`, `flushReplay`); `views.dart` calls
  `onViewChanged`; `transport.dart` calls the replay drop handler that
  B3 sets with `setReplayDropHandler`. `context.dart` reads the replay
  id through `setReplayIdProvider`, which B3 calls with
  `replayIdForEvents`.
- **B2 → B1:** `emit`, `emitRaw`, `canRecord`, `attributesJson`,
  `setErrorObserver`, `setViewCounter`, session, context, view state,
  `enqueue(spansBatchKey, ...)`, `isServerRateLimited`, `getConfig`.
- **B2 → B3:** `OodleRumApp` calls `setReplayRoot` with its element and
  sends each pointer to `recordTouchStart/Move/End` and
  `isOverPrivateArea`. The tap resolver calls `privacyLevelOf(element)`.
- **B3 → B1:** session (`nextReplaySegmentIndex`, `replaySampled`),
  `enqueue(replayBatchKey, ...)`, view state, `viewUrlFor`, config.

## Native channel

`lib/src/core/native.dart` is the channel contract (method names,
arguments, JSON result shapes). B4 and B5 implement exactly those
methods. B1/B2 call them only through `native` (a `NativeBridge` that
tests replace).
