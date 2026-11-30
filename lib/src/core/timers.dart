/// The timers and frame callbacks of the core modules (session,
/// transport, views, lifecycle, the public API).
///
/// By default they are the guarded timers of `guard.dart`. Those run in
/// `sdkZone`, which is a child of the root zone, so a fake clock of a
/// test cannot reach them. Tests replace these functions with a fake
/// scheduler, and so run hours of retries and session timeouts in a few
/// milliseconds. App code never changes them.
library;

import 'dart:async';

import 'guard.dart';

/// Starts a one-shot timer. Cancel it with `Timer.cancel`.
Timer Function(Duration duration, void Function() fn) runLater = safeTimer;

/// Starts a periodic timer.
Timer Function(Duration period, void Function() fn) runEvery = safePeriodic;

/// Runs a function after the next frame, in a later event-loop turn.
void Function(void Function() fn) afterFrame = safeFrame;

/// Test hook: the guarded timers again.
void resetTimers() {
  runLater = safeTimer;
  runEvery = safePeriodic;
  afterFrame = safeFrame;
}
