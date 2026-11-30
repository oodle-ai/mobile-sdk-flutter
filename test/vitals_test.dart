import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/native.dart';
import 'package:oodle_rum_flutter/src/events/vitals.dart';

import 'support/fake_core.dart';
import 'support/rum_harness.dart';

/// 60 Hz.
const int frameUs = 16667;

class _VitalsNative extends FakeNative {
  NativeVitals next = const NativeVitals();
  int collects = 0;
  @override
  Future<NativeVitals> collectVitals() async {
    collects++;
    return next;
  }
}

void main() {
  late RumHarness h;
  late _VitalsNative fake;

  setUp(() async {
    h = await startRum(init: false);
    fake = _VitalsNative();
    native = fake;
    resetVitals();
    startVitalsForTest(expectedFrameUs: frameUs);
  });

  tearDown(() async {
    resetVitals();
    await h.dispose();
  });

  test('gives the rate while the app draws, at most the display rate', () {
    for (var i = 0; i < 120; i++) {
      // A fast frame counts as one display frame.
      addFrame(4000);
    }
    final v = takeVitals();
    expect(v['refresh_rate_avg'] as double, closeTo(60, 0.1));
    expect(v['refresh_rate_min'] as double, closeTo(60, 0.1));
    expect(v['slow_frame_count'], 0);
    expect(v['frozen_frame_count'], 0);
  });

  test('counts slow and frozen frames as the native vitals do', () {
    addFrame(frameUs);
    // Slower than 1.5 frames.
    addFrame(30000);
    // Exactly 1.5 frames is not slow.
    addFrame(frameUs * 3 ~/ 2);
    // Over 700 ms.
    addFrame(800000);
    // A pause (a debugger stop) is not a frame.
    addFrame(6000000);
    final v = takeVitals();
    expect(v['slow_frame_count'], 1);
    expect(v['frozen_frame_count'], 1);
    final avg = v['refresh_rate_avg']! as double;
    expect(
      avg,
      closeTo(4 * 1e6 / (frameUs + 30000 + frameUs * 3 ~/ 2 + 800000), 0.01),
    );
  });

  test('gives the lowest rate of a one second window', () {
    // One second at 30 fps, then one at 60.
    for (var i = 0; i < 30; i++) {
      addFrame(33334);
    }
    for (var i = 0; i < 60; i++) {
      addFrame(frameUs);
    }
    expect(takeVitals()['refresh_rate_min'] as double, closeTo(30, 0.1));
  });

  test('each take starts a new interval, with its duration', () async {
    addFrame(30000);
    await h.time.advance(1500);
    final first = takeVitals();
    expect(first['duration_ms'], 1500);
    expect(first['slow_frame_count'], 1);
    await h.time.advance(500);
    final second = takeVitals();
    expect(second['duration_ms'], 500);
    expect(second['slow_frame_count'], 0);
    expect(second.containsKey('refresh_rate_avg'), isFalse);
  });

  test('merges the native samples by their duration', () async {
    fake.next = const NativeVitals(
      memoryAvgBytes: 100,
      memoryMaxBytes: 150,
      cpuMsPerSec: 10,
    );
    await h.time.advance(1000);
    await pollNativeForTest();
    fake.next = const NativeVitals(
      memoryAvgBytes: 400,
      memoryMaxBytes: 500,
      cpuMsPerSec: 40,
    );
    await h.time.advance(3000);
    await pollNativeForTest();
    expect(fake.collects, 2);
    final v = takeVitals();
    expect(v['memory_avg_bytes'], 325);
    expect(v['memory_max_bytes'], 500);
    expect(v['cpu_ms_per_sec'] as double, closeTo(32.5, 0.001));
    // The next interval starts empty.
    final next = takeVitals();
    expect(next.containsKey('memory_avg_bytes'), isFalse);
    expect(next.containsKey('cpu_ms_per_sec'), isFalse);
  });

  test('a native sample without values adds nothing', () {
    mergeNativeVitals(const NativeVitals(), 1000);
    final v = takeVitals();
    expect(v.containsKey('memory_avg_bytes'), isFalse);
    expect(v.containsKey('memory_max_bytes'), isFalse);
    expect(v.containsKey('cpu_ms_per_sec'), isFalse);
  });

  test('stopped vitals give nothing', () {
    stopVitals();
    addFrame(30000);
    expect(takeVitals(), isEmpty);
  });

  test('startVitals polls native code on the core timers', () async {
    resetVitals();
    startVitals();
    await h.time.advance(nativePollInterval.inMilliseconds * 2 + 10);
    expect(fake.collects, 2);
    stopVitals();
    await h.time.advance(nativePollInterval.inMilliseconds * 2);
    expect(fake.collects, 2);
  });
}
