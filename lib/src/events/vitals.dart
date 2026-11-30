/// Frame, memory and CPU statistics for the time since the last
/// [takeVitals]. The view module takes them at each view update, so each
/// view gets its own.
///
/// Frames come from Flutter's frame timings. Memory and CPU come from
/// native code, which samples them on its own threads; the SDK reads them
/// in the background, so [takeVitals] stays synchronous.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FrameTiming, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../core/clock.dart';
import '../core/guard.dart';
import '../core/native.dart';
import '../core/timers.dart';
import 'lifecycle.dart';

/// A frame this long is a frozen frame.
const int frozenFrameUs = 700000;

/// A frame longer than this is not a frame of a running app (a debugger
/// stop, a device that slept), and is not counted.
const int _pauseUs = 5000000;

/// How often the native memory and CPU samples are read.
const Duration nativePollInterval = Duration(seconds: 2);

const int _defaultFrameUs = 16667;

bool _started = false;
bool _callbackAdded = false;
Timer? _poll;
bool _polling = false;

/// The time of one frame at the display refresh rate.
int _expectedFrameUs = _defaultFrameUs;

int _frames = 0;
int _frameUsSum = 0;
int _slow = 0;
int _frozen = 0;
int _windowUs = 0;
int _windowFrames = 0;
double _minFps = 0;
int _intervalStartMs = 0;

// Native samples since the last take, merged by the duration of each.
double _memSum = 0;
double _memDuration = 0;
int _memMax = 0;
double _cpuSum = 0;
double _cpuDuration = 0;
int _lastPollMs = 0;

int _readExpectedFrameUs() {
  try {
    final views = PlatformDispatcher.instance.views;
    if (views.isNotEmpty) {
      final rate = views.first.display.refreshRate;
      if (rate.isFinite && rate > 1) return (1000000 / rate).round();
    }
  } catch (_) {
    // No display yet (a test without a binding): the default rate.
  }
  return _defaultFrameUs;
}

/// One drawn frame of [frameUs] microseconds.
///
/// Build and raster run on two threads, one frame behind the other, so
/// the longer of the two sets how fast frames come. A frame cannot come
/// faster than the display draws, so a short frame counts as one display
/// frame. An idle app draws no frames, so the rate is the rate while the
/// app draws, as other mobile RUM SDKs give it.
@visibleForTesting
void addFrame(int frameUs) {
  if (frameUs <= 0 || frameUs > _pauseUs) return;
  final us = math.max(frameUs, _expectedFrameUs);
  _frames++;
  _frameUsSum += us;
  if (us > frozenFrameUs) {
    _frozen++;
  } else if (us > _expectedFrameUs * 3 ~/ 2) {
    _slow++;
  }
  _windowFrames++;
  _windowUs += us;
  if (_windowUs >= 1000000) {
    final fps = _windowFrames * 1e6 / _windowUs;
    if (_minFps == 0 || fps < _minFps) _minFps = fps;
    _windowUs = 0;
    _windowFrames = 0;
  }
}

void _onTimings(List<FrameTiming> timings) {
  if (!_started) return;
  for (final t in timings) {
    addFrame(
      math.max(t.buildDuration.inMicroseconds, t.rasterDuration.inMicroseconds),
    );
  }
}

/// Merges one native sample, which covers the time since the last one.
@visibleForTesting
void mergeNativeVitals(NativeVitals v, int durationMs) {
  if (durationMs <= 0) return;
  final mem = v.memoryAvgBytes;
  if (mem != null && mem > 0) {
    _memSum += mem * durationMs;
    _memDuration += durationMs;
  }
  final max = v.memoryMaxBytes;
  if (max != null && max > _memMax) _memMax = max;
  final cpu = v.cpuMsPerSec;
  if (cpu != null && cpu.isFinite) {
    _cpuSum += cpu * durationMs;
    _cpuDuration += durationMs;
  }
}

Future<void> _pollNative() async {
  if (_polling || !_started || !isForeground()) return;
  _polling = true;
  try {
    final v = await native.collectVitals();
    final now = nowMs();
    if (_started) mergeNativeVitals(v, now - _lastPollMs);
    _lastPollMs = now;
  } finally {
    _polling = false;
  }
}

void startVitals() {
  if (_started) return;
  _started = true;
  _expectedFrameUs = _readExpectedFrameUs();
  _resetCounters();
  _lastPollMs = nowMs();
  guardFuture(native.startVitals());
  if (!_callbackAdded) {
    try {
      SchedulerBinding.instance.addTimingsCallback(guarded1(_onTimings));
      _callbackAdded = true;
    } catch (_) {
      // No binding (a test, a background isolate): no frame statistics.
    }
  }
  _poll ??= runEvery(nativePollInterval, () => guardFuture(_pollNative()));
}

/// The app is back in front. The native samples are weighted by the time
/// since the last poll, and no poll runs in the background. Without this
/// reset, the first sample after a return counts for all the time away.
void onVitalsForeground() {
  if (_started) _lastPollMs = nowMs();
}

/// The session is not sampled: its vitals would not be sent.
void stopVitals() {
  if (!_started) return;
  _started = false;
  _poll?.cancel();
  _poll = null;
  guardFuture(native.stopVitals());
  _resetCounters();
}

void _resetCounters() {
  _frames = 0;
  _frameUsSum = 0;
  _slow = 0;
  _frozen = 0;
  _windowUs = 0;
  _windowFrames = 0;
  _minFps = 0;
  _memSum = 0;
  _memDuration = 0;
  _memMax = 0;
  _cpuSum = 0;
  _cpuDuration = 0;
  _intervalStartMs = nowMs();
}

/// Frame, memory and CPU stats since the last call, in the form of the
/// native `collectVitals` result of the React Native SDK: the view fields
/// (`refresh_rate_avg`, `refresh_rate_min`, `slow_frame_count`,
/// `frozen_frame_count`, `memory_avg_bytes`, `memory_max_bytes`,
/// `cpu_ms_per_sec`) and `duration_ms`, the time that they cover. The
/// view module weights each part by `duration_ms` when it merges them
/// (`mergeVitals` in the React Native SDK), and does not send that key.
/// Empty when vitals are off. Synchronous: native samples are read ahead.
Map<String, Object?> takeVitals() {
  if (!_started) return {};
  final now = nowMs();
  final out = <String, Object?>{'duration_ms': now - _intervalStartMs};
  if (_frames > 0 && _frameUsSum > 0) {
    out['refresh_rate_avg'] = _frames * 1e6 / _frameUsSum;
  }
  if (_minFps > 0) out['refresh_rate_min'] = _minFps;
  out['slow_frame_count'] = _slow;
  out['frozen_frame_count'] = _frozen;
  if (_memDuration > 0) {
    out['memory_avg_bytes'] = (_memSum / _memDuration).round();
  }
  if (_memMax > 0) out['memory_max_bytes'] = _memMax;
  if (_cpuDuration > 0) out['cpu_ms_per_sec'] = _cpuSum / _cpuDuration;
  _resetCounters();
  _intervalStartMs = now;
  return out;
}

/// Test hook.
void resetVitals() {
  _poll?.cancel();
  _poll = null;
  _started = false;
  _polling = false;
  _expectedFrameUs = _defaultFrameUs;
  _resetCounters();
}

/// Test hook: starts the counters without the binding or the native poll.
@visibleForTesting
void startVitalsForTest({int expectedFrameUs = _defaultFrameUs}) {
  _started = true;
  _expectedFrameUs = expectedFrameUs;
  _resetCounters();
  _lastPollMs = nowMs();
}

/// Test hook: one native poll now.
@visibleForTesting
Future<void> pollNativeForTest() => _pollNative();
