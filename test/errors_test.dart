// The tests print on purpose: console tracking records print lines.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/logger.dart';
import 'package:oodle_flutter/src/core/native.dart';
import 'package:oodle_flutter/src/core/storage.dart';
import 'package:oodle_flutter/src/events/errors.dart';
import 'package:oodle_flutter/src/events/views.dart' as views;
import 'package:oodle_flutter/src/rum.dart';

import 'support/fake_core.dart';
import 'support/rum_harness.dart';

OodleRumConfig configWith({
  bool trackConsole = false,
  bool trackErrors = false,
  bool reportSilentFlutterErrors = false,
}) => OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'fieldwork',
  trackErrors: trackErrors,
  reportSilentFlutterErrors: reportSilentFlutterErrors,
  trackResources: false,
  trackConsole: trackConsole,
  sessionReplay: SessionReplayConfig.disabled,
);

class _OrderError implements Exception {
  @override
  String toString() => 'order FW-1043 not found';
}

class _StallNative extends FakeNative {
  List<NativeEvent> events = [];
  @override
  Future<List<NativeEvent>> drainNativeEvents() async {
    final out = events;
    events = [];
    return out;
  }
}

void main() {
  group('normalizeError', () {
    test('gives the Dart type, the message and the stack', () {
      final st = StackTrace.current;
      final n = normalizeError(StateError('bad cart'), st);
      expect(n.type, 'StateError');
      expect(n.message, 'Bad state: bad cart');
      expect(n.stack, st.toString());
      expect(normalizeError(_OrderError()).type, '_OrderError');
      expect(normalizeError(_OrderError()).message, 'order FW-1043 not found');
    });

    test('takes any thrown value', () {
      expect(normalizeError('plain text').type, 'String');
      expect(normalizeError('plain text').message, 'plain text');
      expect(normalizeError(42).message, '42');
      expect(normalizeError(null).type, 'Null');
      expect(normalizeError(<int>[1]).type, 'List');
    });

    test('reads the exception of FlutterErrorDetails', () {
      final st = StackTrace.current;
      final n = normalizeError(
        FlutterErrorDetails(exception: ArgumentError('x'), stack: st),
      );
      expect(n.type, 'ArgumentError');
      expect(n.stack, st.toString());
    });

    test('clips a long message', () {
      final n = normalizeError('m' * 10000);
      expect(n.message.length, lessThanOrEqualTo(4001));
    });
  });

  group('error events', () {
    late RumHarness h;
    setUp(() async => h = await startRum(config: configWith()));
    tearDown(() async {
      resetErrors();
      await h.dispose();
    });

    test('addError sends a handled error that is no crash', () async {
      addError(StateError('bad cart'), attributes: {'cart': 7});
      await h.settle();
      final e = h.events('error').single;
      expect(e['exception_type'], 'StateError');
      expect(e['exception_message'], 'Bad state: bad cart');
      expect(e['error_source'], 'custom');
      expect(e['error_handling'], 'handled');
      expect(e['error_is_crash'], 0);
      expect(jsonDecode(e['event_attributes']! as String), {'cart': 7});
    });

    test(
      'a Flutter error is recorded, and the previous handler runs',
      () async {
        final saved = FlutterError.onError;
        final seen = <FlutterErrorDetails>[];
        FlutterError.onError = seen.add;
        addTearDown(() => FlutterError.onError = saved);
        installErrorTracking();
        final details = FlutterErrorDetails(exception: StateError('layout'));
        FlutterError.reportError(details);
        expect(seen, [same(details)]);
        uninstallErrorTracking();
        expect(FlutterError.onError, isNot(isNull));
        FlutterError.reportError(details);
        expect(seen, hasLength(2));
        await h.settle();
        final e = h.events('error').single;
        expect(e['exception_type'], 'StateError');
        expect(e['error_source'], 'source');
        expect(e['error_handling'], 'unhandled');
        expect(e['error_is_crash'], 0);
      },
    );

    test(
      'a platform error is recorded, and the previous answer kept',
      () async {
        final dispatcher = PlatformDispatcher.instance;
        final saved = dispatcher.onError;
        addTearDown(() => dispatcher.onError = saved);

        dispatcher.onError = (e, st) => true;
        installErrorTracking();
        expect(
          dispatcher.onError!(StateError('async'), StackTrace.current),
          isTrue,
        );
        uninstallErrorTracking();

        dispatcher.onError = null;
        installErrorTracking();
        expect(
          dispatcher.onError!(StateError('async 2'), StackTrace.current),
          isFalse,
        );
        uninstallErrorTracking();
        expect(dispatcher.onError, isNull);

        await h.settle();
        expect(h.events('error').map((e) => e['exception_message']), [
          'Bad state: async',
          'Bad state: async 2',
        ]);
      },
    );

    test('an exception of the previous handler reaches the caller', () {
      final saved = FlutterError.onError;
      FlutterError.onError = (_) => throw StateError('app handler');
      addTearDown(() => FlutterError.onError = saved);
      installErrorTracking();
      addTearDown(uninstallErrorTracking);
      expect(
        () => FlutterError.onError!(FlutterErrorDetails(exception: 'x')),
        throwsA(isA<StateError>()),
      );
    });

    test('a handler that the app set later stays at uninstall', () {
      final saved = FlutterError.onError;
      addTearDown(() => FlutterError.onError = saved);
      installErrorTracking();
      void appHandler(FlutterErrorDetails d) {}
      FlutterError.onError = appHandler;
      uninstallErrorTracking();
      expect(FlutterError.onError, appHandler);
    });
  });

  group('with trackErrors', () {
    late RumHarness h;
    final savedFlutter = FlutterError.onError;
    tearDown(() async {
      resetErrors();
      FlutterError.onError = savedFlutter;
      await h.dispose();
    });

    Future<void> start({bool silent = false}) async {
      FlutterError.onError = (_) {};
      h = await startRum(
        config: configWith(
          trackErrors: true,
          reportSilentFlutterErrors: silent,
        ),
      );
      // An error is activity, but the test keeps one session for all.
      views.startView('home');
    }

    test('a silent Flutter error is not recorded by default', () async {
      await start();
      FlutterError.reportError(
        FlutterErrorDetails(exception: StateError('image'), silent: true),
      );
      FlutterError.reportError(
        FlutterErrorDetails(exception: StateError('layout')),
      );
      await h.settle();
      expect(h.events('error').map((e) => e['exception_message']), [
        'Bad state: layout',
      ]);
    });

    test('reportSilentFlutterErrors records silent errors', () async {
      await start(silent: true);
      FlutterError.reportError(
        FlutterErrorDetails(exception: StateError('image'), silent: true),
      );
      await h.settle();
      expect(h.events('error').single['exception_message'], 'Bad state: image');
    });

    test('an error of the zone handler is recorded once', () async {
      await start();
      // The app passes Flutter errors on to its zone, as many apps do;
      // the zone handler of runApp then sees the same error.
      final forwarded = <Object>[];
      // The app's handler is set before the SDK's, which calls it.
      uninstallErrorTracking();
      FlutterError.onError = (d) {
        forwarded.add(d.exception);
        recordZoneError(d.exception, d.stack ?? StackTrace.empty);
      };
      installErrorTracking();
      final stack = StackTrace.current;
      FlutterError.reportError(
        FlutterErrorDetails(exception: StateError('build'), stack: stack),
      );
      recordZoneError(StateError('zone only'), StackTrace.current);
      await h.settle();
      expect(forwarded, hasLength(1));
      expect(h.events('error').map((e) => e['exception_message']), [
        'Bad state: build',
        'Bad state: zone only',
      ]);
      expect(h.events('error').map((e) => e['error_handling']).toSet(), {
        'unhandled',
      });
    });

    test('an uncaught error of a spawned isolate is recorded', () async {
      await start();
      final isolate = await Isolate.spawn(
        _throwInIsolate,
        null,
        paused: true,
        errorsAreFatal: true,
      );
      OodleRum.trackIsolateErrors(isolate);
      final exit = ReceivePort();
      isolate.addOnExitListener(exit.sendPort);
      isolate.resume(isolate.pauseCapability!);
      await exit.first.timeout(const Duration(seconds: 20));
      // The error message comes before the exit message.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await h.settle();
      final e = h.events('error').single;
      expect(e['exception_type'], 'IsolateError');
      expect(e['exception_message'], 'Bad state: in the isolate');
      expect(e['exception_stacktrace'], contains('_throwInIsolate'));
      expect(e['error_handling'], 'unhandled');
    });
  });

  group('console', () {
    late RumHarness h;
    setUp(() async {
      h = await startRum(config: configWith(trackConsole: true));
      // A console line is no activity: it needs an open session.
      views.startView('home');
    });
    tearDown(() async {
      resetErrors();
      await h.dispose();
    });

    test('records print lines with error or warning words', () async {
      final printed = <String>[];
      runZonedPrints(printed, () {
        runWithConsoleTracking(() {
          print('Payment error: card declined');
          print('Warning: low disk');
          print('hello');
        });
      });
      expect(printed, [
        'Payment error: card declined',
        'Warning: low disk',
        'hello',
      ]);
      await h.settle();
      final c = h.events('console');
      expect(c.map((e) => [e['console_level'], e['console_message']]), [
        ['error', 'Payment error: card declined'],
        ['warn', 'Warning: low disk'],
      ]);
    });

    test('records debugPrint lines once, and not the SDK log', () async {
      final printed = <String>[];
      runZonedPrints(printed, () {
        runWithConsoleTracking(() {
          debugPrint('fetching orders');
          debugPrint('fetch failed: timeout');
          logger.warn('a line of the SDK');
        });
      });
      expect(printed, contains('fetching orders'));
      expect(printed.where((l) => l.startsWith(logPrefix)), hasLength(1));
      await h.settle();
      final c = h.events('console');
      expect(c.map((e) => [e['console_level'], e['console_message']]), [
        ['log', 'fetching orders'],
        ['error', 'fetch failed: timeout'],
      ]);
      uninstallConsoleTracking();
      expect(debugPrint, isNot(isNull));
    });

    test('the lines that print a recorded error are not recorded', () async {
      final saved = FlutterError.onError;
      FlutterError.onError = FlutterError.presentError;
      addTearDown(() => FlutterError.onError = saved);
      installErrorTracking();
      runZonedPrints(<String>[], () {
        runWithConsoleTracking(() {
          FlutterError.reportError(
            FlutterErrorDetails(exception: StateError('render failure')),
          );
        });
      });
      await h.settle();
      expect(h.events('error'), hasLength(1));
      expect(h.events('console'), isEmpty);
    });
  });

  group('native crash and stalls', () {
    late RumHarness h;
    tearDown(() async {
      resetErrors();
      await h.dispose();
    });

    Future<void> initWithCrash(
      Map<String, Object?>? lastContext, {
      String type = 'SIGSEGV',
      String source = 'ios',
    }) async {
      h = await startRum(
        config: configWith(),
        init: false,
        setUpNative: (n) => n.pendingCrash = NativeCrash(
          timestamp: 1700000000000,
          type: type,
          message: 'Segmentation fault',
          stack: '#0 libapp.so',
          source: source,
        ),
      );
      if (lastContext != null) storage.setJson('last_context', lastContext);
      expect(await OodleRum.init(configWith()), isTrue);
      await h.settle();
    }

    test('the crash of the last run goes on its session and screen', () async {
      await initWithCrash({
        'session_id': 'last-session',
        'sampled': true,
        'app_screen_name': 'Checkout',
        'view_id': 'view-9',
        'user': {'id': 'u1', 'name': 'Anna'},
        'tags': {'team': 'field'},
        'version': '0.9.0',
        'app_build_id': '41',
      });
      final e = h.events('error').single;
      expect(e['error_is_crash'], 1);
      expect(e['error_source'], 'native');
      expect(e['error_handling'], 'unhandled');
      expect(e['exception_type'], 'SIGSEGV');
      expect(e['exception_message'], 'Segmentation fault');
      expect(e['session_id'], 'last-session');
      expect(e['app_screen_name'], 'Checkout');
      expect(e['view_id'], 'view-9');
      expect(e['user_id'], 'u1');
      expect(e['user_status'], 'identified');
      expect(e['service_version'], '0.9.0');
      expect(e['app_build_id'], '41');
      expect(e['timestamp'], '2023-11-14T22:13:20.000Z');
    });

    test('a hang that ended the app is a crash with its own source', () async {
      await initWithCrash(
        {'session_id': 'last-session', 'sampled': true},
        type: 'AppHang',
        source: 'app_hang',
      );
      final e = h.events('error').single;
      expect(e['error_is_crash'], 1);
      expect(e['error_source'], 'app_hang');
      expect(e['exception_type'], 'AppHang');
      expect(e['session_id'], 'last-session');
    });

    test('no crash event for a last session that was not sampled', () async {
      await initWithCrash({'session_id': 's', 'sampled': false});
      expect(h.events('error'), isEmpty);
    });

    test('ANR, app hang and memory warning records become errors', () async {
      h = await startRum(config: configWith());
      final n = _StallNative()
        ..events = [
          const NativeEvent(
            type: 'anr',
            timestamp: 1700000000000,
            durationMs: 5200,
          ),
          const NativeEvent(
            type: 'app_hang',
            timestamp: 1700000001000,
            durationMs: 2100,
            stack: 'main',
          ),
          const NativeEvent(type: 'memory_warning', timestamp: 1700000002000),
        ];
      native = n;
      // A user action keeps the session open, so the records are kept.
      addError('keep session');
      await drainNativeEvents();
      await h.settle();
      final e = h.events('error').skip(1).toList();
      expect(e.map((x) => x['exception_type']), [
        'ANR',
        'AppHang',
        'MemoryWarning',
      ]);
      expect(
        e[0]['exception_message'],
        'Application Not Responding: main thread blocked for 5200 ms',
      );
      expect(e[0]['error_source'], 'anr');
      expect(e[0]['long_task_duration_ms'], 5200);
      expect(e[1]['error_source'], 'app_hang');
      expect(e[1]['exception_stacktrace'], 'main');
      expect(e[2]['error_source'], 'native');
      expect(e.every((x) => x['error_is_crash'] == 0), isTrue);
    });
  });
}

/// Runs [body] in a zone that keeps each printed line in [lines] instead
/// of the test output.
void runZonedPrints(List<String> lines, void Function() body) {
  Zone.current
      .fork(
        specification: ZoneSpecification(
          print: (self, parent, zone, line) => lines.add(line),
        ),
      )
      .run(body);
}

void _throwInIsolate(Object? _) {
  throw StateError('in the isolate');
}
