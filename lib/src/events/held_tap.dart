/// Keeps a tap open for a short time, as the reference SDK keeps its tap
/// action. An error in that time makes the tap an error tap: the press did
/// something that failed ("Confirm clock in" answered with an error soon
/// after).
///
/// OpenTelemetry has no frustration signals, so the names are Oodle's:
/// the frustration type is `error_tap`, in the `action_frustration_types`
/// field that the collector already reads.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/clock.dart';
import '../core/guard.dart';
import '../core/timers.dart';
import 'emit.dart';
import 'views.dart' show setTapReleaser;

/// How long a tap stays open. The reference SDK waits 100 ms for errors.
const int errorTapWindowMs = 100;

/// The times of the last errors. An error that the tap handler sends at
/// once can come before the tap is held.
const int _recentErrorsMax = 16;
const int _recentErrorsMs = 1000;
List<int> _recentErrors = [];

class _HeldTap {
  _HeldTap(this.data, this.at, this.errors, this.timer);
  final EventData data;

  /// When the tap happened. The window starts here.
  final int at;
  int errors;
  final Timer timer;
}

_HeldTap? _held;

bool _inWindow(int at, int t) => t >= at && t - at <= errorTapWindowMs;

/// Holds a tap until the window ends. The tap keeps the time it happened.
/// It is sent before the screen changes, so it stays on the screen it was
/// made on (`releaseTap` from views.dart).
///
/// The window starts at the tap, not when the tap is held. Errors that
/// came after the tap and before this call count.
void holdTap(EventData data, int at) {
  releaseTap();
  final wait = at + errorTapWindowMs - nowMs();
  _held = _HeldTap(
    {...data, 'timestamp': isoTime(at)},
    at,
    _recentErrors.where((t) => _inWindow(at, t)).length,
    runLater(Duration(milliseconds: wait < 0 ? 0 : wait), releaseTap),
  );
}

/// Sends the open tap now, as an error tap when an error came in its
/// window.
void releaseTap() {
  final h = _held;
  if (h == null) return;
  _held = null;
  h.timer.cancel();
  if (h.errors > 0) {
    h.data['is_frustration'] = 1;
    h.data['action_frustration_types'] = 'error_tap';
  }
  emit(h.data);
}

/// Called by emit for each error that it sends. A crash sends the open tap
/// first.
void _onError(EventData data) {
  final now = nowMs();
  _recentErrors =
      _recentErrors.where((t) => now - t <= _recentErrorsMs).toList()..add(now);
  if (_recentErrors.length > _recentErrorsMax) _recentErrors.removeAt(0);
  final h = _held;
  if (h == null) return;
  // The timer can run late (a busy UI isolate): an error after the window
  // does not count.
  if (now - h.at <= errorTapWindowMs) h.errors++;
  if (data['error_is_crash'] == 1) releaseTap();
}

/// Makes emit tell this module about each error. Dart runs no code at
/// library load, so the SDK calls this at init (`installErrorTracking`
/// and `OodleRumApp` call it too).
void installHeldTap() {
  guardVoid(() {
    setErrorObserver(_onError);
    // The view module sends the open tap before the screen changes or
    // the app goes to the background.
    setTapReleaser(releaseTap);
  });
}

/// Test hook.
void resetHeldTap() {
  _held?.timer.cancel();
  _held = null;
  _recentErrors = [];
}

/// Test hook: the error observer, as emit calls it.
@visibleForTesting
void observeErrorForTest(EventData data) => _onError(data);
