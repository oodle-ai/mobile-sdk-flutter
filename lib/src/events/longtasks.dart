/// Long tasks: times when the UI isolate was busy and could not run a
/// timer.
///
/// A timer should fire every [tickMs]. It runs only in the foreground, in
/// a sampled session. When the UI isolate is busy, the timer fires late.
/// A timer is used rather than a frame callback, so an idle app does not
/// wake the isolate on every frame.
///
/// The block ends when the late tick runs. It starts between the last
/// tick and one tick after it, and the timer cannot tell where. The time
/// since the last tick, less half a tick, is wrong by at most half a
/// tick.
library;

import 'dart:async';

import '../core/clock.dart';
import '../core/config.dart';
import '../core/timers.dart';
import '../core/session.dart';
import 'emit.dart';
import 'lifecycle.dart';

const int tickMs = 50;

Timer? _timer;

/// When the last tick ran: the UI isolate was free then.
int _lastRun = 0;

void _tick() {
  final now = nowMs();
  final blocked = now - _lastRun - tickMs ~/ 2;
  final threshold = getConfig()?.longTaskThresholdMs ?? 0;
  if (threshold > 0 && blocked >= threshold) {
    // A long task is not user activity.
    emit({
      'event_type': 'long_task',
      'timestamp': isoTime(now - blocked),
      'long_task_duration_ms': blocked,
    }, activity: false);
  }
  _lastRun = now;
  _timer = runLater(const Duration(milliseconds: tickMs), _tick);
}

void startLongTaskTracking() {
  if (_timer != null || (getConfig()?.longTaskThresholdMs ?? 0) <= 0) return;
  // The events of a session that is not sampled are not sent. In the
  // background the isolate is paused, not blocked.
  if (!isSessionSampled() || !isForeground()) return;
  _lastRun = nowMs();
  _timer = runLater(const Duration(milliseconds: tickMs), _tick);
}

void stopLongTaskTracking() {
  _timer?.cancel();
  _timer = null;
}

/// Test hook.
bool isLongTaskTracking() => _timer != null;
