import 'dart:async';

import 'autopilot.dart';
import 'config.dart';
import 'model.dart';
import 'network.dart';
import 'telemetry/telemetry.dart';
import 'vitals.dart';

/// The time that each walk blocks the UI isolate. It is two times the
/// long task threshold that the fixture gives both SDKs (200 ms), so a
/// tracker that samples the isolate at an interval still measures more
/// than the threshold. scripts/compare/parity.mjs requires a long task of
/// this block.
const int forcedBlockMs = 400;

/// Keeps the UI isolate busy for [ms], as a slow build or a large parse
/// does.
void blockUiIsolate(int ms) {
  final watch = Stopwatch()..start();
  while (watch.elapsedMilliseconds < ms) {
    // Busy on purpose: a timer or an await gives the isolate back.
  }
}

const int _mask32 = 0xffffffff;

int _imul(int a, int b) => (a * b) & _mask32;

/// A small seeded random number generator (mulberry32), so a seed always
/// gives the same walk. It gives the same numbers as the React Native
/// fixture's for the same seed.
double Function() seededRandom(int seed) {
  var a = seed & _mask32;
  return () {
    a = (a + 0x6d2b79f5) & _mask32;
    var t = a;
    t = _imul(t ^ (t >>> 15), t | 1);
    t = (t ^ ((t + _imul(t ^ (t >>> 7), t | 61)) & _mask32)) & _mask32;
    return ((t ^ (t >>> 14)) & _mask32) / 4294967296;
  };
}

/// One launch of the soak scenario (scripts/compare/soak.sh): a random
/// walk through the app from [seed], with the same steps for every SDK.
/// Each step is a new tab, a custom action, a handled error or an app
/// request. The names of actions and errors hold the step number, so
/// scripts/compare/parity.mjs can match what each SDK reported.
///
/// It sends `scenario:<name>` first and `soak:done:<name>` last, so the
/// checks can find the session of the launch and see that the walk ended.
/// With [tapWindow], the walk stops once, at its middle step, until CI made
/// its taps on the tab bar ([waitForTaps]).
/// After the steps, it sends `soak:long-task:<name>` and then blocks the
/// UI isolate for [forcedBlockMs], so the checks know when a long task
/// must start. The walk runs the same with no SDK, so the cost runs
/// measure each SDK against the same work. Returns a stop function.
void Function() runSoak(
  String name,
  int seed,
  int steps,
  GoTo go, {
  bool tapWindow = false,
  int stepMs = 800,
  bool vitals = false,
}) {
  var stopped = false;
  final next = seededRandom(seed);
  unawaited(() async {
    // Let the first view reach the collector first.
    await wait(3000);
    if (stopped) return;
    telemetry.action('scenario:$name', {'seed': seed});
    var tab = 'Home';
    final tapStep = (steps + 1) ~/ 2;
    final measured = vitals ? (Vitals()..start()) : null;
    for (var n = 1; n <= steps && !stopped; n++) {
      await wait(stepMs ~/ 2 + (next() * stepMs).floor());
      if (stopped) return;
      if (tapWindow && n == tapStep) {
        await waitForTaps(name);
        if (stopped) return;
        // CI taps a tab and then Home.
        tab = 'Home';
      }
      final r = next();
      if (r < 0.4) {
        final others = tabs.where((t) => t != tab).toList();
        tab = others[(next() * others.length).floor()];
        go(tab);
        measured?.navigated();
      } else if (r < 0.7) {
        telemetry.action('Soak action $n', {'step': n});
      } else if (r < 0.8) {
        telemetry.error(FixtureError('Soak error $n'), StackTrace.current, {
          'step': n,
        });
      } else {
        final sent = Stopwatch()..start();
        try {
          await appGet('$apiUrl/soak/$n?seed=$seed');
          measured?.requested(sent.elapsedMicroseconds / 1000);
        } catch (_) {
          // The walk goes on without the answer, as an app does offline.
        }
      }
    }
    // Before the forced block, which would hide the app's own slow frames.
    measured?.report(name);
    if (stopped) return;
    telemetry.action('soak:long-task:$name');
    blockUiIsolate(forcedBlockMs);
    go('Home');
    await wait(1000);
    if (!stopped) telemetry.action('soak:done:$name');
  }());
  return () => stopped = true;
}

/// Stops the walk until CI made its taps. The mock collector answers this
/// request when CI tells it that the taps are done, or after a time
/// limit. A tap at a fixed time could come while the walk changes the
/// screen: then no widget handled it, and the SDKs had no tap to record.
/// While the walk waits, the screen is a tab with its tab bar, and no
/// navigation is in progress. The wait does not use the random numbers,
/// so the walk of a seed stays the same.
Future<void> waitForTaps(String name) async {
  try {
    await collectorGet(
      '$controlUrl/fixture/tap-window?name=${Uri.encodeQueryComponent(name)}',
      timeout: const Duration(seconds: 70),
    );
  } catch (_) {
    // The walk goes on: CI records the taps that it could not make.
  }
}
