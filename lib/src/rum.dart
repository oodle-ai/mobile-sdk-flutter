import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';

import 'core/clock.dart';
import 'core/config.dart';
import 'core/consent.dart';
import 'core/context.dart';
import 'core/flags.dart' as flags;
import 'core/guard.dart';
import 'core/logger.dart';
import 'core/native.dart';
import 'core/session.dart' as session;
import 'core/storage.dart';
import 'core/tags.dart' as tags;
import 'core/telemetry.dart';
import 'core/timers.dart';
import 'core/transport.dart' as transport;
import 'core/user.dart' as user;
import 'events/actions.dart' as actions;
import 'events/errors.dart' as errors;
import 'events/held_tap.dart' show installHeldTap;
import 'events/lifecycle.dart';
import 'events/longtasks.dart';
import 'events/resources.dart';
import 'events/views.dart' as views;
import 'events/vitals.dart' as vitals;
import 'replay/recorder.dart' as recorder;

export 'core/user.dart' show UserInfo;

const int _telemetryIntervalMs = 60000;
const int _maxBufferedCalls = 100;

bool _initialized = false;
Future<bool>? _initializing;
Timer? _telemetryTimer;

/// Calls made before init(). They run, in order, once init() succeeds.
List<void Function()> _buffered = [];

void _whenReady(void Function() fn) {
  if (_initialized) {
    guardVoid(fn);
    return;
  }
  if (_buffered.length < _maxBufferedCalls) _buffered.add(fn);
}

void _flushTelemetry() {
  final counters = takeTelemetry();
  if (counters == null) return;
  transport.enqueue(transport.telemetryBatchKey, {
    '_type': 'sdk_telemetry',
    'timestamp': isoTime(),
    'session_id': session.peekSession()?.id ?? '',
    ...counters,
  });
}

/// Runs the native watchdog and vitals, and the long task timer, only for
/// a session that is sampled and while consent allows collection. Native
/// code also stops them in the background.
void _syncCollectors() {
  final config = getConfig();
  if (config == null) return;
  final on =
      session.isSessionSampled() && getConsent() != TrackingConsent.notGranted;
  if (config.trackAnrs) {
    // Dart runs on the main thread, so a stop at a Dart breakpoint blocks
    // that thread. In a debug build the watchdog would then report an ANR
    // or a hang for each stop, so it does not run there.
    guardFuture(
      on && !kDebugMode
          ? native.startWatchdog(config.anrThresholdMs)
          : native.stopWatchdog(),
    );
  }
  if (config.vitals) {
    guardVoid(on ? vitals.startVitals : vitals.stopVitals);
  }
  guardVoid(
    on && isForeground() ? startLongTaskTracking : stopLongTaskTracking,
  );
}

/// Native code that never answers (a plugin of another version, a
/// blocked main thread) must not hold init(), or the app that waits for
/// it. Each native call that init() waits for gives its fallback after
/// this time, and the SDK goes on without that native part.
const int _nativeWaitMs = 2000;

/// The time that runApp() waits for init() before it starts the app.
/// init() then goes on in the background, and the calls that the app
/// makes before it is done are buffered.
const int _runAppWaitMs = 3000;

/// True when the app made the Flutter binding already. The getter throws
/// when there is no binding, in debug and in release builds.
bool _bindingExists() {
  try {
    WidgetsBinding.instance;
    return true;
  } catch (_) {
    return false;
  }
}

/// The value of [fn], or [fallback] when it throws, fails or takes more
/// than [ms] milliseconds.
Future<T> _bounded<T>(
  Future<T> Function() fn,
  T fallback, [
  int ms = _nativeWaitMs,
]) {
  final done = Completer<T>();
  void finish(T value) {
    if (!done.isCompleted) done.complete(value);
  }

  final timer = runLater(Duration(milliseconds: ms), () => finish(fallback));
  try {
    guardFuture(
      fn().then(
        (v) {
          timer.cancel();
          finish(v);
        },
        onError: (Object e) {
          timer.cancel();
          logger.debug('a native step of init() failed', e);
          finish(fallback);
        },
      ),
    );
  } catch (e) {
    timer.cancel();
    logger.debug('a native step of init() failed', e);
    finish(fallback);
  }
  return done.future;
}

/// init() runs in the app's start code. An exception there would end the
/// app, so the SDK turns itself off instead.
Future<bool> _init(OodleRumConfig input) async {
  try {
    return await _initUnchecked(input);
  } catch (e, st) {
    logger.error('init() failed; the SDK is off', '$e\n$st');
    setConfig(null);
    return false;
  }
}

Future<bool> _initUnchecked(OodleRumConfig input) async {
  final resolved = resolveConfig(input);
  final config = resolved.config;
  if (config == null) {
    logger.error('init() failed: ${resolved.error}');
    return false;
  }
  // The consent of the config is set before the first wait. A consent
  // that the app sets while init() waits must stay: otherwise the config
  // value replaces a decline, and the SDK records a user who said no.
  setConsentState(config.trackingConsent);
  // Native calls need the binding.
  guardVoid(WidgetsFlutterBinding.ensureInitialized);
  // Storage and device facts first: the first event reads both. These
  // native calls do not need each other, so they run at the same time:
  // each is a trip to a native thread and back, and the app waits for
  // init() before its first frame. The crash of the last run is read now
  // too, and reported below, after the config is set.
  final pendingCrash = _bounded<NativeCrash?>(native.consumePendingCrash, null);
  await Future.wait<void>([
    initStorage(() => _bounded(native.getStorageDir, null)),
    _bounded<Object?>(initDeviceInfo, null),
    _bounded<Object?>(() => guardAsync(refreshConnectivity, null), null),
  ]);

  setVerbosity(config.verbosity);
  setConfig(config);
  session.setSampleRates(
    config.sessionSampleRate,
    config.replay.sampleRate.toDouble(),
  );
  tags.initTags(config.tags);

  transport.setCanSend(() => getConsent() == TrackingConsent.granted);
  transport.setReplayDropHandler(recorder.onSegmentDropped);
  setReplayIdProvider(recorder.replayIdForEvents);
  session.onSessionRenew((previous, next) {
    guardVoid(() => recorder.onReplaySessionRenew(previous));
    guardVoid(_syncCollectors);
    guardVoid(() => views.restartViewForNewSession(next.id));
  });
  onConsentChange((next, previous) {
    if (next == TrackingConsent.granted) {
      guardVoid(transport.resume);
    } else if (next == TrackingConsent.notGranted) {
      guardVoid(transport.clearAll);
    }
    guardVoid(recorder.syncRecording);
    guardVoid(_syncCollectors);
  });
  views.installViewCounter();

  // The crash report reads the context that the last run saved, so it
  // goes before anything in this run saves a new one.
  await _bounded<Object?>(
    () => guardAsync(() => errors.reportPendingCrash(pendingCrash), null),
    null,
  );
  if (config.nativeCrashReporting) guardFuture(native.enableCrashReporting());
  // A crash from the last run is queued now and must reach disk at once.
  // Otherwise the outbox is read after the first frame: it can be 4 MB.
  if (transport.hasQueuedItems()) {
    transport.restoreOutbox();
  } else {
    transport.deferRestoreOutbox(afterFrame);
  }

  // The open tap learns of each error, so an error right after a tap
  // makes it an error tap. This works also without error tracking (a
  // custom error) and before OodleRumApp is mounted.
  guardVoid(installHeldTap);
  if (config.trackErrors) guardVoid(errors.installErrorTracking);
  // debugPrint lines are recorded also when the app does not start
  // through OodleRum.runApp (and so has no print zone).
  if (config.trackConsole) guardVoid(errors.installConsoleTracking);
  if (config.trackResources) guardVoid(installResourceTracking);
  installLifecycle(
    LifecycleHooks(
      onBackground: () {
        guardVoid(recorder.onReplayBackground);
        guardVoid(_flushTelemetry);
      },
      onForeground: (_) {
        guardVoid(vitals.onVitalsForeground);
        guardVoid(recorder.onReplayForeground);
      },
    ),
  );
  _syncCollectors();
  _telemetryTimer = runEvery(
    const Duration(milliseconds: _telemetryIntervalMs),
    _flushTelemetry,
  );

  _initialized = true;
  final calls = _buffered;
  _buffered = [];
  for (final fn in calls) {
    _whenReady(fn);
  }
  guardVoid(recorder.initReplay);
  saveLastContext();
  logger.debug('initialized ${config.service} ${config.endpoint}');
  return true;
}

/// The public API of Oodle RUM. Each method is guarded: a failure in the
/// SDK gives the fallback value, and never reaches the app. All methods
/// are safe to call before [init], or when it is never called; calls that
/// record data before [init] are kept (up to 100) and run after it.
class OodleRum {
  OodleRum._();

  /// Starts the SDK. Call it once, as early as possible. Gives false when
  /// the configuration is not usable; the reason is logged.
  static Future<bool> init(OodleRumConfig config) {
    try {
      if (_initialized) {
        logger.warn('init() was already called; this call is ignored');
        return Future<bool>.value(true);
      }
      return _initializing ??= _init(config).then((ok) {
        if (!ok) _initializing = null;
        return ok;
      });
    } catch (e) {
      logger.error('init() failed; the SDK is off', e);
      return Future<bool>.value(false);
    }
  }

  /// Starts the SDK and then the app. It makes the Flutter binding,
  /// calls [init], and runs [appRunner] (which calls `runApp`). With
  /// `trackConsole`, all of it runs in a zone that records `print`
  /// lines, so the binding and `runApp` are in the same zone.
  ///
  /// When the app made the binding before this call, the SDK does not
  /// make the zone: Flutter reports an error when `runApp` runs in a
  /// zone other than the zone of the binding. Then the SDK records
  /// `debugPrint` lines but not `print` lines.
  ///
  /// An app that catches errors with `runZonedGuarded` gives its handler
  /// as [onError], and does not make a zone in [appRunner]. The binding
  /// keeps the zone that it was made in for all frame and input
  /// callbacks, and the SDK makes the binding before [appRunner] runs.
  /// So a zone made in [appRunner] does not get the errors of the UI.
  /// With [onError], all of it runs in a guarded zone. The SDK records
  /// each error of that zone (with `trackErrors`), then gives it to
  /// [onError] as it does without the SDK.
  static Future<void> runApp(
    OodleRumConfig config,
    FutureOr<void> Function() appRunner, {
    void Function(Object error, StackTrace stack)? onError,
  }) async {
    final useZone = config.trackConsole && !guard(_bindingExists, true);
    if (config.trackConsole && !useZone) {
      logger.debug(
        'The binding was made before OodleRum.runApp, so print lines '
        'are not recorded. debugPrint lines are recorded.',
      );
    }
    var ran = false;
    Future<void> body() async {
      ran = true;
      guardVoid(WidgetsFlutterBinding.ensureInitialized);
      await _bounded(() => init(config), false, _runAppWaitMs);
      // unguarded: the app's code. Its result and exceptions reach the
      // app unchanged.
      await appRunner();
    }

    if (onError != null) {
      final done = Completer<void>();
      // unguarded: the app's zone. An error of the app's code is recorded,
      // then goes to onError, as in runZonedGuarded without the SDK.
      runZonedGuarded<void>(
        () {
          final run = useZone ? errors.runWithConsoleTracking(body) : body();
          // The error still goes to onError: this zone is the app's.
          // ignore: discarded_futures
          run.whenComplete(() {
            if (!done.isCompleted) done.complete();
          });
        },
        (error, stack) {
          guardVoid(
            () => _whenReady(() => errors.recordZoneError(error, stack)),
          );
          // unguarded: the app's handler, and its exception is the app's.
          onError(error, stack);
        },
      );
      return done.future;
    }
    try {
      if (useZone) {
        await errors.runWithConsoleTracking(body);
      } else {
        await body();
      }
    } catch (e) {
      // The app's error goes on to the app. A failure of the SDK's zone
      // before the app started runs the app without it.
      if (ran) rethrow;
      await body();
    }
  }

  static bool isInitialized() => _initialized;

  /// Starts a screen view. A view with another key stops the current one.
  static void startView(
    String key, {
    String? name,
    Map<String, Object?>? attributes,
  }) {
    guardVoid(() {
      final at = nowMs();
      _whenReady(
        () => views.startView(
          key,
          name: name,
          attributes: attributes,
          startMs: at,
        ),
      );
    });
  }

  static void stopView([String? key]) {
    guardVoid(() => _whenReady(() => views.stopView(key)));
  }

  /// Records a named user action.
  static void addAction(String name, {Map<String, Object?>? attributes}) {
    guardVoid(() => _whenReady(() => actions.addAction(name, attributes)));
  }

  /// Records a handled error.
  static void addError(
    Object error, {
    StackTrace? stackTrace,
    Map<String, Object?>? attributes,
  }) {
    guardVoid(
      () => _whenReady(
        () => errors.addError(
          error,
          stackTrace: stackTrace,
          source: 'custom',
          attributes: attributes,
        ),
      ),
    );
  }

  /// Records the uncaught errors of an isolate that the app started with
  /// `Isolate.spawn`. Such an error does not reach the error handlers of
  /// the main isolate, so without this call it is lost. `Isolate.run` and
  /// `compute` give the error to the caller, and do not need it.
  static void trackIsolateErrors(Isolate isolate) {
    guardVoid(() {
      late final RawReceivePort port;
      port = RawReceivePort(
        guarded1<Object?>((message) {
          // The exit listener sends null: the isolate ended.
          if (message == null) {
            port.close();
            return;
          }
          // An error comes as [error text, stack text].
          if (message is! List || message.length != 2) return;
          final text = '${message[0]}';
          final stack = '${message[1] ?? ''}';
          _whenReady(() => errors.addIsolateError(text, stack));
        }),
      );
      isolate.addErrorListener(port.sendPort);
      isolate.addOnExitListener(port.sendPort);
    });
  }

  /// Records a custom event with properties.
  static void trackEvent(String name, {Map<String, Object?>? properties}) {
    guardVoid(() => _whenReady(() => actions.trackEvent(name, properties)));
  }

  /// Records the time since the current view started, under a name.
  static void addTiming(String name) {
    guardVoid(() {
      final at = nowMs();
      _whenReady(() {
        final elapsed = views.viewElapsedMs();
        if (elapsed < 0 || name.isEmpty) return;
        actions.trackEvent('timing:$name', {
          'value_ms': elapsed - (nowMs() - at),
        });
      });
    });
  }

  /// Marks the current view as loaded (`view_loading_time_ms`). Without
  /// this call, the SDK sets the time to the first frame of the view.
  /// The time of this call replaces it.
  static void reportViewLoaded({bool overwrite = false}) {
    guardVoid(
      () => _whenReady(() => views.reportViewLoaded(overwrite: overwrite)),
    );
  }

  /// Marks the app as fully displayed after a cold start (`app_ttfd_ms`).
  static void reportAppFullyDisplayed() {
    guardVoid(() => _whenReady(views.reportAppFullyDisplayed));
  }

  /// Identifies the user. `extraInfo` goes out as `usr.<key>` tags.
  static void setUser(user.UserInfo info) {
    guardVoid(() {
      if (info.id.isEmpty) {
        logger.warn('setUser() needs an id');
        return;
      }
      user.setUser(info);
      if (_initialized) saveLastContext();
    });
  }

  static void clearUser() {
    guardVoid(() {
      user.clearUser();
      if (_initialized) saveLastContext();
    });
  }

  /// Adds or replaces tags on every later event.
  static void setTags(Map<String, Object?> values) {
    guardVoid(() => tags.setTags(values));
  }

  static void removeTag(String key) {
    guardVoid(() => tags.removeTag(key));
  }

  static void addFeatureFlag(String name, Object? value) {
    guardVoid(() => flags.addFeatureFlag(name, value));
  }

  /// `pending` holds events on the device; `granted` sends them;
  /// `notGranted` deletes them and stops collection and replay.
  static void setTrackingConsent(TrackingConsent consent) {
    guardVoid(() => setConsentState(consent));
  }

  static TrackingConsent getTrackingConsent() =>
      guard(getConsent, TrackingConsent.granted);

  /// Ends the session. The next view or event starts a new one.
  static void stopSession() {
    guardVoid(
      () => _whenReady(() {
        views.stopView();
        guardVoid(recorder.flushReplay);
        session.stopSession();
      }),
    );
  }

  /// The current session id, or an empty string when there is none.
  static String getSessionId() => guard(() {
    if (!_initialized || getConfig() == null) return '';
    final s = session.peekSession();
    return s != null && !session.isSessionExpired() && s.sampled ? s.id : '';
  }, '');

  static void startOperation(String name, {String? key}) {
    guardVoid(() => _whenReady(() => actions.startOperation(name, key: key)));
  }

  static void succeedOperation(
    String name, {
    String? key,
    Map<String, Object?>? attributes,
  }) {
    guardVoid(
      () => _whenReady(
        () => actions.succeedOperation(name, key: key, attributes: attributes),
      ),
    );
  }

  static void failOperation(
    String name, {
    String? key,
    String reason = 'error',
    Map<String, Object?>? attributes,
  }) {
    guardVoid(
      () => _whenReady(
        () => actions.failOperation(
          name,
          key: key,
          reason: reason,
          attributes: attributes,
        ),
      ),
    );
  }

  /// Sends everything queued now.
  static void flush() {
    guardVoid(() {
      if (!_initialized) return;
      // Native records arrive after this flush, so they get one of
      // their own.
      guardFuture(
        errors.drainNativeEvents().whenComplete(
          () => guardVoid(transport.flush),
        ),
      );
      views.flushActiveView();
      guardVoid(recorder.flushReplay);
      transport.flush();
    });
  }
}

/// Session replay controls. Recording also needs consent `granted`.
class OodleSessionReplay {
  OodleSessionReplay._();

  /// Starts recording, if the session is sampled for replay.
  static void start() => guardVoid(recorder.startRecording);

  /// Stops recording. Segments that are already recorded are still sent.
  static void stop() => guardVoid(recorder.stopRecording);

  static bool get isRecording => guard(recorder.isRecording, false);
}

/// Test hook: forget init() so that a test can start again.
void resetRumForTests() {
  _telemetryTimer?.cancel();
  _telemetryTimer = null;
  _initialized = false;
  _initializing = null;
  _buffered = [];
  guardVoid(uninstallLifecycle);
  setConfig(null);
}
