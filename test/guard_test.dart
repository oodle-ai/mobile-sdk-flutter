import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/guard.dart';
import 'package:oodle_rum_flutter/src/core/telemetry.dart';

/// All files under [dir] whose name matches [ext].
List<File> filesIn(String dir, RegExp ext) {
  final d = Directory(dir);
  if (!d.existsSync()) return const [];
  return d
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => ext.hasMatch(f.path))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}

/// The code of a line, without its string literals and its comment.
String codeOf(String line) => line
    .replaceAll(RegExp(r'"([^"\\]|\\.)*"'), '""')
    .replaceAll(RegExp(r"'([^'\\]|\\.)*'"), "''")
    .replaceAll(RegExp(r'//.*$'), '');

/// True when the line before has a comment `// <tag>: <reason>`.
bool justified(List<String> lines, int i, String tag) =>
    i > 0 && RegExp('^\\s*// $tag: \\S').hasMatch(lines[i - 1]);

/// Calls that run a callback later, from the platform or the framework.
/// An exception in that callback reaches the app's zone or
/// `PlatformDispatcher.onError`, where the SDK's own error tracker
/// reports it as an error of the app.
final List<RegExp> callbackCalls = [
  RegExp(r'(?<![\w$.])Timer\('),
  RegExp(r'\bTimer\.(periodic|run)\('),
  RegExp(r'\bFuture\.(delayed|microtask)\('),
  RegExp(r'(?<![\w$])scheduleMicrotask\('),
  RegExp(r'\.add(PostFrame|PersistentFrame|Timings)Callback\('),
  RegExp(r'\.scheduleFrameCallback\('),
];

/// `unawaited` hides a failed future from the analyzer, but does not
/// catch the failure: it still reaches the app's zone.
final RegExp unawaitedCall = RegExp(r'(?<![\w$])unawaited\(');

/// Kotlin blocks and methods that the platform calls on a thread of its
/// own or on the main thread.
final List<RegExp> kotlinCallbacks = [
  RegExp(r'\.post\s*\{'),
  RegExp(r'\.postDelayed\s*\(\s*\{'),
  RegExp(r'\.postAtFrontOfQueue\s*\{'),
  RegExp(r'runOnUiThread\s*\{'),
  RegExp(r'\.(execute|submit)\s*\{'),
  RegExp(r'\bThread\s*\(\s*\{'),
  RegExp(r'(?<!:\s*)\bRunnable\s*\{'),
  RegExp(r'setDefaultUncaughtExceptionHandler\s*\{'),
  RegExp(r'\bOn\w*Listener\s*\{'),
  RegExp(
    r'\boverride fun (run|doFrame|uncaughtException|onReceive|onAvailable|onLost|'
    r'onCapabilitiesChanged|onTrimMemory|onLowMemory|onConfigurationChanged|'
    r'onMethodCall|onAttachedToEngine|onDetachedFromEngine|onActivity\w+)\(',
  ),
];

/// Swift that traps: a force cast, a force try, a force unwrap, an
/// integer conversion.
final List<(String, RegExp)> swiftTraps = [
  ('force', RegExp(r'\bas!')),
  ('force', RegExp(r'\btry!')),
  // A force unwrap: a ! after a name, ) or ], but not the ! of as! and try!.
  ('force', RegExp(r'(?<=[\w)\]])(?<!\bas|\btry)!(?!=)')),
  (
    'trap-free',
    RegExp(
      r'(?<![\w.])(Int|Int8|Int16|Int32|Int64|UInt|UInt8|UInt16|UInt32|UInt64)\('
      r'(?!bitPattern:|truncatingIfNeeded:|clamping:)',
    ),
  ),
];

/// The files that may start timers directly: the guard itself, and the
/// timer functions that it gives to the core modules.
const Set<String> timerModules = {
  'lib/src/core/guard.dart',
  'lib/src/core/timers.dart',
};

void main() {
  group('the boundary between the app and the SDK', () {
    test(
      'runs every timer and frame callback of the SDK through the guard',
      () {
        // A call is allowed when its line gives the callback through
        // guarded(), or when a comment on the line before starts with
        // "unguarded:" and gives the reason (the callback runs app code).
        final found = <String>[];
        for (final f in filesIn('lib', RegExp(r'\.dart$'))) {
          if (timerModules.contains(f.path)) continue;
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final code = codeOf(lines[i]);
            if (RegExp(r'^\s*(///|\*|/\*)').hasMatch(lines[i])) continue;
            if (!callbackCalls.any((re) => re.hasMatch(code))) continue;
            if (RegExp(r'\bguarded\d?\(').hasMatch(code)) continue;
            if (justified(lines, i, 'unguarded')) continue;
            found.add('${f.path}:${i + 1}: ${lines[i].trim()}');
          }
        }
        expect(
          found,
          isEmpty,
          reason:
              'Use safeTimer, safePeriodic, safeFrame, safePostFrame or '
              'guarded() from lib/src/core/guard.dart',
        );
      },
    );

    test(
      'ends every future that the SDK does not wait for with guardFuture()',
      () {
        final found = <String>[];
        for (final f in filesIn('lib', RegExp(r'\.dart$'))) {
          if (f.path == 'lib/src/core/guard.dart') continue;
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            if (!unawaitedCall.hasMatch(codeOf(lines[i]))) continue;
            if (justified(lines, i, 'unguarded')) continue;
            found.add('${f.path}:${i + 1}: ${lines[i].trim()}');
          }
        }
        expect(
          found,
          isEmpty,
          reason: 'Use guardFuture() from lib/src/core/guard.dart',
        );
      },
    );

    test('finds a raw timer, so the checks above are not empty by mistake', () {
      bool raw(String s) => callbackCalls.any((re) => re.hasMatch(codeOf(s)));
      expect(raw('_retry = Timer(const Duration(seconds: 1), drain);'), isTrue);
      expect(raw('Timer.periodic(d, (_) => tick());'), isTrue);
      expect(raw('await Future.delayed(d);'), isTrue);
      expect(raw('binding.addPostFrameCallback((_) => capture());'), isTrue);
      expect(raw('_retry = safeTimer(d, drain);'), isFalse);
      expect(raw('final t = runLater(d, drain);'), isFalse);
      expect(unawaitedCall.hasMatch('unawaited(send(body));'), isTrue);
      expect(unawaitedCall.hasMatch('guardFuture(send(body));'), isFalse);
    });
  });

  group('the boundary between the app and the SDK in native code', () {
    test(
      'runs the body of each Kotlin callback of the platform in safely { } or safe()',
      () {
        // The callback's line has the guard, or its next line of code
        // starts with it.
        final found = <String>[];
        for (final f in filesIn('android/src/main', RegExp(r'\.kt$'))) {
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final code = codeOf(lines[i]);
            if (!kotlinCallbacks.any((re) => re.hasMatch(code))) continue;
            if (RegExp(r'\bsafely\s*\{|\bsafe\(').hasMatch(code)) continue;
            // An empty body cannot throw.
            if (RegExp(r'\{\s*\}\s*$').hasMatch(code)) continue;
            final next = lines
                .skip(i + 1)
                .firstWhere(
                  (l) => l.trim().isNotEmpty && !RegExp(r'^\s*//').hasMatch(l),
                  orElse: () => '',
                );
            if (RegExp(r'^\s*(safely\s*\{|safe\()').hasMatch(next)) continue;
            // A body that runs in a try block with a catch of every
            // Throwable is a guard too: it can also answer a method call
            // with an error. One plain line (a local value) may come
            // before the try.
            final body = lines
                .skip(i + 1)
                .where(
                  (l) => l.trim().isNotEmpty && !RegExp(r'^\s*//').hasMatch(l),
                )
                .take(12)
                .toList();
            final tryAt = body.indexWhere(
              (l) => RegExp(r'^\s*try\s*\{').hasMatch(l),
            );
            final catchesAll = body.any(
              (l) =>
                  RegExp(r'catch\s*\(\s*\w+\s*:\s*Throwable\s*\)').hasMatch(l),
            );
            if (tryAt >= 0 && tryAt <= 1 && catchesAll) continue;
            if (justified(lines, i, 'unguarded')) continue;
            found.add('${f.path}:${i + 1}: ${lines[i].trim()}');
          }
        }
        expect(
          found,
          isEmpty,
          reason:
              'Put the body in safely { } (android/src/main/kotlin/ai/oodle/rum/Safe.kt)',
        );
      },
    );

    test('has no Swift that traps without a reason', () {
      final found = <String>[];
      for (final f in filesIn('ios', RegExp(r'\.swift$'))) {
        if (f.path.contains('/.build/')) continue;
        final lines = f.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final code = codeOf(lines[i]);
          for (final (tag, re) in swiftTraps) {
            if (re.hasMatch(code) && !justified(lines, i, tag)) {
              found.add(
                '${f.path}:${i + 1}: ${lines[i].trim()} (// $tag: <reason>)',
              );
            }
          }
        }
      }
      expect(
        found,
        isEmpty,
        reason: 'Use finiteInt or finiteInt64, or give the reason',
      );
    });

    test(
      'scans native files, so the checks above are not empty by mistake',
      () {
        expect(filesIn('android/src/main', RegExp(r'\.kt$')), isNotEmpty);
        expect(filesIn('ios', RegExp(r'\.swift$')), isNotEmpty);
      },
    );

    test('finds what the native checks look for', () {
      bool kotlin(String s) =>
          kotlinCallbacks.any((re) => re.hasMatch(codeOf(s)));
      expect(kotlin('    main.post { step() }'), isTrue);
      expect(
        kotlin(
          '  override fun onMethodCall(call: MethodCall, result: Result) {',
        ),
        isTrue,
      );
      expect(kotlin('    worker.execute {'), isTrue);
      expect(kotlin('    h.post(sampleTask)'), isFalse);
      List<String> swift(String s) => [
        for (final (tag, re) in swiftTraps)
          if (re.hasMatch(codeOf(s))) tag,
      ];
      expect(swift('let a = b as! CGImage'), ['force']);
      expect(swift('let a = try! f()'), ['force']);
      expect(swift('let w = view.window!.frame'), ['force']);
      expect(swift('let n = Int(size.width)'), ['trap-free']);
      expect(swift('if a != b && !c { }'), isEmpty);
      expect(swift('let s = "Hello!"'), isEmpty);
      expect(swift('let u = UInt8(bitPattern: v)'), isEmpty);
      expect(swift('let n = finiteInt(size.width)'), isEmpty);
    });
  });

  group('guard', () {
    Never boom() => throw StateError('sdk bug');

    setUp(() {
      takeCaughtErrors();
      resetTelemetry();
    });

    test('gives the value, or the fallback when the SDK code throws', () {
      expect(guard(() => 7, 0), 7);
      expect(guard<int>(boom, 0), 0);
      guardVoid(boom);
      expect(takeCaughtErrors(), 2);
    });

    test(
      'counts each caught exception in the SDK telemetry (sdk_internal_errors)',
      () {
        expect(guard(() => 1, 0), 1);
        expect(takeTelemetry(), isNull);
        guardVoid(boom);
        guarded(boom)();
        guarded1<int>((_) => boom())(1);
        guarded2<int, int>((_, _) => boom())(1, 2);
        expect(takeTelemetry()?['sdk_internal_errors'], 4);
        expect(takeTelemetry(), isNull);
      },
    );

    test('gives the fallback for an async function that fails', () async {
      expect(await guardAsync(() async => 3, 0), 3);
      expect(await guardAsync<int>(() async => boom(), -1), -1);
      expect(takeCaughtErrors(), 1);
    });

    test('logs the failure of a future that nothing waits for', () async {
      guardFuture(Future<void>.error(StateError('sdk bug')));
      guardFuture(Future<void>.value());
      guardFuture(null);
      await pumpEventQueue();
      expect(takeCaughtErrors(), 1);
    });

    test(
      'runs timers and microtasks without letting an exception out',
      () async {
        // An error that left the guard would fail this test: the test zone
        // reports uncaught errors.
        final ran = <String>[];
        safeTimer(const Duration(milliseconds: 1), () {
          ran.add('timer');
          boom();
        });
        final periodic = safePeriodic(const Duration(milliseconds: 1), () {
          ran.add('periodic');
          boom();
        });
        safeMicrotask(() {
          ran.add('microtask');
          boom();
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        periodic.cancel();
        expect(ran, containsAll(['timer', 'periodic', 'microtask']));
        expect(takeCaughtErrors(), ran.length);
      },
    );

    test('catches an async error of SDK code started in sdkZone', () async {
      sdkZone.run(() {
        // A failed future that nobody handles: the zone reports it.
        // ignore: discarded_futures
        Future<void>.error(StateError('sdk bug'));
      });
      await pumpEventQueue();
      expect(takeCaughtErrors(), 1);
    });

    testWidgets('runs a post-frame callback in the guard', (tester) async {
      var ran = false;
      safePostFrame(() {
        ran = true;
        boom();
      });
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(ran, isTrue);
      expect(takeCaughtErrors(), 1);
    });
  });
}
