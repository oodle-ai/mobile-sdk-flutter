// A bug in the SDK must never end the app or change what the app sees.
//
// Each case breaks one part of the SDK's world: the native plugin (it
// throws, gives values of the wrong form, is missing, or never answers),
// the collector, the storage directory, or the app's own beforeSend.
// Then the same app script runs that runs with no SDK: calls of the
// public API, Flutter and platform errors, debugPrint lines, app state
// changes, and time passes so that every timer runs.
//
// The app must see what it sees with no SDK: the same handler calls with
// the same values, the same printed lines, the same results. An error
// that leaves a timer or a future of the SDK fails the test, because the
// test zone reports it.
import 'dart:async';
import 'dart:ui' show ErrorCallback;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/oodle_flutter.dart';
import 'package:oodle_flutter/src/core/guard.dart';
import 'package:oodle_flutter/src/core/logger.dart' show logPrefix;
import 'package:oodle_flutter/src/core/native.dart';
import 'package:oodle_flutter/src/core/storage.dart';
import 'package:oodle_flutter/src/core/transport.dart';

import 'support/fake_core.dart';
import 'support/rum_harness.dart';

const OodleRumConfig chaosConfig = OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'chaos',
  // The test binding sets HttpOverrides of its own; resources_test and
  // fuzz_test cover the HTTP tracker.
  trackResources: false,
  sessionReplay: SessionReplayConfig(sampleRate: 100),
);

/// What the app sees. Two runs must give equal logs.
final List<String> appLog = [];

/// A native bridge that fails each call in the same way.
class BrokenNative extends FakeNative {
  BrokenNative(this.mode);
  final String mode;

  Future<T> _fail<T>() {
    if (mode == 'hangs') return Completer<T>().future;
    throw PlatformException(code: 'injected', message: 'injected fault');
  }

  @override
  Future<DeviceInfo> getDeviceInfo(DeviceInfo fallback) => _fail();
  @override
  Future<String?> getStorageDir() => _fail();
  @override
  Future<bool> enableCrashReporting() => _fail();
  @override
  Future<NativeCrash?> consumePendingCrash() => _fail();
  @override
  Future<bool> startWatchdog(int thresholdMs) => _fail();
  @override
  Future<bool> stopWatchdog() => _fail();
  @override
  Future<List<NativeEvent>> drainNativeEvents() => _fail();
  @override
  Future<bool> startVitals() => _fail();
  @override
  Future<bool> stopVitals() => _fail();
  @override
  Future<NativeVitals> collectVitals() => _fail();
  @override
  Future<String> getConnectivity() => _fail();
  @override
  Future<int> beginBackgroundTask() => _fail();
  @override
  Future<bool> endBackgroundTask(int id) => _fail();
}

/// Values of the wrong form for the real bridge to read.
final List<Object?> garbage = [
  null,
  42,
  -1.5,
  double.nan,
  true,
  '',
  'not json',
  '{"timestamp": "yesterday"}',
  '[1, 2, {"type": "anr"}]',
  '{"type": "anr", "timestamp": 1e400}',
  [1, 2, 3],
  {'k': 'v'},
];

class Case {
  const Case(
    this.name, {
    this.native,
    this.collector = 'none',
    this.storage = 'ok',
    this.beforeSendThrows = false,
  });
  final String name;

  /// throws, hangs, garbage, missing; null for a healthy fake.
  final String? native;

  /// none, throws, hangs, server-error, unreachable.
  final String collector;

  /// ok or unwritable.
  final String storage;
  final bool beforeSendThrows;
}

const List<Case> cases = [
  Case('healthy SDK'),
  Case('native plugin throws', native: 'throws'),
  Case('native plugin never answers', native: 'hangs'),
  Case('native plugin gives values of the wrong form', native: 'garbage'),
  Case('native plugin is missing', native: 'missing'),
  Case('collector post throws', collector: 'throws'),
  Case('collector never answers', collector: 'hangs'),
  Case('collector answers 500', collector: 'server-error'),
  Case('collector cannot be reached', collector: 'unreachable'),
  Case('storage cannot be written', storage: 'unwritable'),
  Case('beforeSend throws', beforeSendThrows: true),
];

/// The app's own handlers, installed before the SDK as an app does.
void installAppHandlers() {
  FlutterError.onError = (details) {
    appLog.add('flutter error: ${details.exceptionAsString()}');
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    appLog.add('platform error: $error');
    return true;
  };
  debugPrint = (String? message, {int? wrapWidth}) {
    // The SDK's own log goes through debugPrint too. It is the SDK's
    // output, not a change in what the app sees.
    if (message != null && message.startsWith(logPrefix)) return;
    appLog.add('debugPrint: $message');
  };
}

/// The app's code: the same in every run.
Future<void> appScript(FakeTime? time) async {
  Future<void> wait(int ms) async {
    if (time != null) {
      await time.advance(ms);
    } else {
      await pumpEventQueue();
    }
  }

  OodleRum.setUser(
    const UserInfo(id: 'u1', name: 'Sam', extraInfo: {'plan': 'pro'}),
  );
  OodleRum.setTags({'team': 'ops', 'n': 3});
  OodleRum.addFeatureFlag('new-checkout', true);
  OodleRum.startView('home', name: 'Home');
  OodleRum.addAction('Refresh', attributes: {'count': 3});
  OodleRum.trackEvent('opened', properties: {'id': 'A-1'});
  OodleRum.addTiming('first_list');
  OodleRum.startOperation('checkout');
  OodleRum.succeedOperation('checkout');
  OodleRum.addError(StateError('handled by the app'));
  // The app reads the session id; its value differs with no SDK.
  OodleRum.getSessionId();
  await wait(100);

  FlutterError.reportError(
    FlutterErrorDetails(exception: ArgumentError('layout'), library: 'app'),
  );
  final handled = PlatformDispatcher.instance.onError?.call(
    StateError('async failure'),
    StackTrace.current,
  );
  appLog.add('platform handler result: $handled');
  debugPrint('warning: slow sync');
  debugPrint('plain line');
  await wait(1000);

  final binding = WidgetsBinding.instance;
  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  await wait(20000);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  OodleRum.startView('orders', name: 'Orders');
  OodleRum.stopView('orders');
  await wait(60000);
  // Long enough for the session to end and for each retry to run.
  await wait(20 * 60 * 1000);
  OodleRum.addAction('After idle');
  OodleRum.flush();
  await wait(120000);
  appLog.add('done');
}

late FlutterExceptionHandler? savedFlutterOnError;
late ErrorCallback? savedPlatformOnError;
late DebugPrintCallback savedDebugPrint;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(nativeChannelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    savedFlutterOnError = FlutterError.onError;
    savedPlatformOnError = PlatformDispatcher.instance.onError;
    savedDebugPrint = debugPrint;
    appLog.clear();
    takeCaughtErrors();
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    FlutterError.onError = savedFlutterOnError;
    PlatformDispatcher.instance.onError = savedPlatformOnError;
    debugPrint = savedDebugPrint;
  });

  Future<List<String>> baseline() async {
    appLog.clear();
    installAppHandlers();
    // No init(): the API calls are buffered and nothing is installed.
    await appScript(null);
    resetAll();
    return List.of(appLog);
  }

  test('has a baseline app run with no SDK', () async {
    final log = await baseline();
    expect(log, contains('done'));
    expect(log, contains('flutter error: Invalid argument(s): layout'));
    expect(log, contains('platform handler result: true'));
    expect(log, contains('debugPrint: warning: slow sync'));
  });

  for (final c in cases) {
    test('the app sees no difference: ${c.name}', () async {
      final expected = await baseline();
      appLog.clear();

      final h = await startRum(init: false);
      installAppHandlers();
      switch (c.native) {
        case 'throws' || 'hangs':
          native = BrokenNative(c.native!);
        case 'garbage':
          var i = 0;
          native = NativeBridge();
          messenger.setMockMethodCallHandler(channel, (call) async {
            return garbage[i++ % garbage.length];
          });
        case 'missing':
          native = NativeBridge();
      }
      switch (c.collector) {
        case 'throws':
          setPoster((url, headers, body) => throw StateError('injected fault'));
        case 'hangs':
          setPoster((url, headers, body) => Completer<PostResult>().future);
        case 'server-error':
          h.collector.status = 500;
        case 'unreachable':
          h.collector.status = 0;
      }
      if (c.storage == 'unwritable') {
        setStorageDirForTest('/dev/null/oodle');
        resetStorage();
      }
      final config = c.beforeSendThrows
          ? OodleRumConfig(
              instanceId: 'inst',
              apiKey: 'key',
              endpoint: 'https://inst.collector.oodle.ai',
              service: 'chaos',
              trackResources: false,
              sessionReplay: const SessionReplayConfig(sampleRate: 100),
              beforeSend: (e) => throw StateError('injected fault'),
            )
          : chaosConfig;

      // The app does not wait for init(): a native call that never
      // answers must not hold the app.
      guardFuture(OodleRum.init(config));
      await appScript(h.time);

      expect(appLog, expected);
      if (c.name == 'healthy SDK') {
        expect(
          takeCaughtErrors(),
          0,
          reason: 'nothing failed, so nothing was caught',
        );
        expect(h.collector.events, isNotEmpty);
      }
      await h.dispose();
    });
  }

  test('runs the app when the native plugin never answers', () async {
    final h = await startRum(init: false);
    native = BrokenNative('hangs');
    var ran = false;
    final started = OodleRum.runApp(chaosConfig, () => ran = true);
    await h.time.advance(10000);
    expect(ran, isTrue, reason: 'init must not wait forever for native code');
    guardFuture(started);
    await h.dispose();
  });

  test('waits for the native calls of init at the same time', () async {
    final h = await startRum(init: false);
    native = BrokenNative('hangs');
    var done = false;
    guardFuture(OodleRum.init(chaosConfig).then((_) => done = true));
    // Each native call gives its fallback after 2 s. One after another,
    // the four calls of init held the app's start for 8 s.
    await h.time.advance(2100);
    expect(
      done,
      isTrue,
      reason: 'init must not wait for each native call in turn',
    );
    await h.dispose();
  });

  test(
    'gives the errors of the app to onError, as runZonedGuarded does',
    () async {
      final h = await startRum(init: false);
      final caught = <Object>[];
      await OodleRum.runApp(
        chaosConfig,
        () => Future<void>.error(StateError('app failure')),
        onError: (e, _) => caught.add(e),
      );
      await settleAsync();
      expect(caught.map((e) => '$e'), ['Bad state: app failure']);
      expect(OodleRum.isInitialized(), isTrue);
      // The SDK records the error before onError gets it, once.
      OodleRum.startView('home');
      await h.settle();
      expect(h.events('error').map((e) => e['exception_message']), [
        'Bad state: app failure',
      ]);
      expect(h.events('error').single['error_handling'], 'unhandled');
      await h.dispose();
    },
  );

  test('runs the app in the zone of a binding that the app made', () async {
    // The test binding exists before runApp, as the binding of an app
    // that starts another SDK first. Flutter reports "Zone mismatch"
    // when runApp runs in another zone.
    final h = await startRum(init: false);
    final outer = Zone.current;
    Zone? inner;
    await OodleRum.runApp(chaosConfig, () => inner = Zone.current);
    expect(inner, same(outer));
    expect(OodleRum.isInitialized(), isTrue);
    await h.dispose();
  });
}
