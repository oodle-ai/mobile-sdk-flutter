import 'dart:async';
import 'dart:convert';

import 'package:flutter/scheduler.dart';

import 'config.dart';
import 'network.dart';

void Function()? _onTouch;

/// The tab bar calls this when a touch on a tab ends (app.dart).
void touched() => _onTouch?.call();

/// Measures how the app responds during a soak walk. The app measures it
/// with the same code for every SDK and for none, so the numbers compare.
/// It asks for a frame after each frame, so its own CPU time is in every
/// launch that has it.
class Vitals {
  final Stopwatch _clock = Stopwatch();
  final List<double> _frames = [];
  final List<double> _navigations = [];
  final List<double> _requests = [];
  final List<double> _taps = [];
  double _last = 0;
  bool _running = false;

  double get _now => _clock.elapsedMicroseconds / 1000;

  void start() {
    _clock.start();
    _running = true;
    // From the end of the touch, which is before the tap handler and the
    // work that an SDK does in it, to the frame after the next.
    _onTouch = () => _afterTwoFrames(_taps);
    SchedulerBinding.instance.scheduleFrameCallback(_frame);
  }

  void _frame(Duration _) {
    if (!_running) return;
    final now = _now;
    _frames.add(now - _last);
    _last = now;
    SchedulerBinding.instance.scheduleFrameCallback(_frame);
  }

  void _afterTwoFrames(List<double> into) {
    final from = _now;
    final scheduler = SchedulerBinding.instance;
    scheduler.scheduleFrameCallback(
      (_) => scheduler.scheduleFrameCallback((_) => into.add(_now - from)),
    );
  }

  /// Call after a screen change: the time until the frame after the next.
  void navigated() => _afterTwoFrames(_navigations);

  void requested(double ms) => _requests.add(ms);

  /// Stops the measures and sends them to the mock collector.
  void report(String name) {
    _running = false;
    _onTouch = null;
    final total = _frames.fold(0.0, (a, b) => a + b);
    final body = jsonEncode({
      'name': name,
      'ui_fps': total > 0 ? _frames.length * 1000 / total : null,
      // A frame that took more than two frame times at 60 Hz, and one of
      // 700 ms or more.
      'slow_frames': _frames.where((d) => d > 33.4).length,
      'frozen_frames': _frames.where((d) => d >= 700).length,
      'navigation_ms': _navigations,
      'request_ms': _requests,
      'tap_ms': _taps,
    });
    unawaited(
      collectorPost(
        '$controlUrl/fixture/vitals',
        body,
      ).catchError((Object _) {}),
    );
  }
}
