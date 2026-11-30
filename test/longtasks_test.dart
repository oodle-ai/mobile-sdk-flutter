import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/clock.dart';
import 'package:oodle_rum_flutter/src/events/longtasks.dart';
import 'package:oodle_rum_flutter/src/events/views.dart' as views;

import 'support/rum_harness.dart';

OodleRumConfig configWith({int longTaskThresholdMs = 200}) => OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'fieldwork',
  trackErrors: false,
  trackResources: false,
  trackConsole: false,
  vitals: false,
  longTaskThresholdMs: longTaskThresholdMs,
  sessionReplay: SessionReplayConfig.disabled,
);

void main() {
  late RumHarness h;

  Future<void> start([OodleRumConfig? config]) async {
    h = await startRum(config: config ?? configWith());
    // A long task is no activity: it needs an open session.
    views.startView('home');
    stopLongTaskTracking();
  }

  tearDown(() async {
    stopLongTaskTracking();
    await h.dispose();
  });

  /// Blocks the UI isolate for [ms], [after] ms after a tick, and runs the
  /// late tick. Gives the time the block started.
  Future<int> block(int after, int ms) async {
    startLongTaskTracking();
    expect(isLongTaskTracking(), isTrue);
    await h.time.advance(tickMs);
    // The clock moves, but no timer can run during the block.
    final start = h.time.now + after;
    h.time.now = start + ms;
    await h.time.advance(0);
    return start;
  }

  List<Map<String, Object?>> longTasks() => h.events('long_task');

  // The timer cannot tell where in the tick the block started, so the
  // duration is wrong by at most half a tick wherever it starts.
  for (final after in [0, tickMs ~/ 2, tickMs - 1]) {
    test('gives a 400 ms block within half a tick (block $after ms after a '
        'tick)', () async {
      await start();
      final started = await block(after, 400);
      await h.settle();
      final tasks = longTasks();
      expect(tasks, hasLength(1));
      final duration = tasks.single['long_task_duration_ms']! as int;
      expect((duration - 400).abs(), lessThanOrEqualTo(tickMs ~/ 2));
      final at = DateTime.parse(
        tasks.single['timestamp']! as String,
      ).millisecondsSinceEpoch;
      expect(
        (at - (started + clockOffset())).abs(),
        lessThanOrEqualTo(tickMs ~/ 2),
      );
    });
  }

  test('sends no long task for a block shorter than the threshold', () async {
    await start();
    await block(0, 100);
    await h.settle();
    expect(longTasks(), isEmpty);
  });

  test('does not start when long tasks are off', () async {
    await start(configWith(longTaskThresholdMs: 0));
    startLongTaskTracking();
    expect(isLongTaskTracking(), isFalse);
  });

  test('stops its timer', () async {
    await start();
    startLongTaskTracking();
    stopLongTaskTracking();
    expect(isLongTaskTracking(), isFalse);
    h.time.now += 1000;
    await h.settle();
    expect(longTasks(), isEmpty);
  });
}
