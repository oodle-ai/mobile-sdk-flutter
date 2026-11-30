/// The boundary between the app and the SDK.
///
/// A bug in the SDK must never end the app or change what the app sees.
/// All SDK code that the app's isolate runs goes through this module:
///
/// - the public API (`guardApi`, `guardApiAsync`),
/// - timers and frame callbacks (`safeTimer`, `safePeriodic`,
///   `safeFrame`, `safePostFrame`),
/// - listeners that the platform or a library calls (`guarded`,
///   `guarded1`, `guarded2`),
/// - futures of SDK code that nothing waits for (`guardFuture`),
/// - the SDK's part of a wrapper around an app function (an HTTP client,
///   an error handler, a navigator observer): `guard` runs the SDK's
///   part, and the app's function runs outside it, so its result and its
///   exceptions reach the app unchanged.
///
/// An exception in SDK code is logged, counted (`sdk_internal_errors` in
/// the SDK telemetry), and gives a fallback value. It never reaches the
/// app. Timers and futures that the SDK starts run in [sdkZone], so an
/// asynchronous error in them comes here and not to the app's zone or to
/// `PlatformDispatcher.onError`, where the SDK's own error tracker would
/// report it as an error of the app.
///
/// `test/guard_test.dart` fails on a raw `Timer`, `Future.delayed`,
/// `addPostFrameCallback` or `scheduleMicrotask` outside this module, and
/// `test/chaos_test.dart` makes SDK code fail in each place and checks
/// that the app sees no difference.
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';

import 'logger.dart';
import 'telemetry.dart';

int _caught = 0;
bool _warned = false;

void _report(Object e, [StackTrace? st]) {
  _caught++;
  try {
    incrTelemetry('sdk_internal_errors');
    // The first one is a warning, so a developer sees it. More are
    // usually the same bug again.
    if (!_warned) {
      _warned = true;
      logger.warn(
        'Internal error; the SDK goes on without this event. Please report it.',
        st == null ? e : '$e\n$st',
      );
    } else {
      logger.debug('internal error', e);
    }
  } catch (_) {
    // A log call must not throw out of the guard.
  }
}

/// The zone for timers and futures that the SDK starts. An uncaught
/// error in it is reported by the guard and goes no further.
final Zone sdkZone = Zone.root.fork(
  specification: ZoneSpecification(
    handleUncaughtError: (self, parent, zone, error, stackTrace) {
      _report(error, stackTrace);
    },
  ),
);

/// Runs SDK code. An exception in it is logged, and gives [fallback].
T guard<T>(T Function() fn, T fallback) {
  try {
    return fn();
  } catch (e, st) {
    _report(e, st);
    return fallback;
  }
}

/// Runs SDK code that gives no value. An exception in it is logged.
void guardVoid(void Function() fn) {
  try {
    fn();
  } catch (e, st) {
    _report(e, st);
  }
}

/// Runs asynchronous SDK code. An exception or a failed future gives
/// [fallback].
Future<T> guardAsync<T>(Future<T> Function() fn, T fallback) async {
  try {
    return await fn();
  } catch (e, st) {
    _report(e, st);
    return fallback;
  }
}

/// Ends a future of SDK code that nothing waits for. A failure is
/// logged, as in [guard]. Left alone, it would reach the app's zone, and
/// the SDK's own tracker would report it as an error of the app.
void guardFuture(Future<void>? future) {
  if (future == null) return;
  // The future of `then` completes without an error, so nothing is left
  // to report.
  unawaited(
    future.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) => _report(e, st),
    ),
  );
}

/// [fn] as a function that never throws, for a callback that the
/// platform or a library calls: a listener, a timer.
void Function() guarded(void Function() fn) {
  return () {
    try {
      fn();
    } catch (e, st) {
      _report(e, st);
    }
  };
}

/// [guarded] for a callback with one argument.
void Function(A) guarded1<A>(void Function(A) fn) {
  return (A a) {
    try {
      fn(a);
    } catch (e, st) {
      _report(e, st);
    }
  };
}

/// [guarded] for a callback with two arguments.
void Function(A, B) guarded2<A, B>(void Function(A, B) fn) {
  return (A a, B b) {
    try {
      fn(a, b);
    } catch (e, st) {
      _report(e, st);
    }
  };
}

/// A one-shot timer for SDK code, in [sdkZone]. Cancel it with
/// `Timer.cancel`.
Timer safeTimer(Duration duration, void Function() fn) {
  return sdkZone.run(() => Timer(duration, guarded(fn)));
}

/// A periodic timer for SDK code, in [sdkZone].
Timer safePeriodic(Duration period, void Function() fn) {
  return sdkZone.run(() => Timer.periodic(period, (_) => guarded(fn)()));
}

/// Runs [fn] in [sdkZone] in a later event-loop turn.
void safeMicrotask(void Function() fn) {
  sdkZone.run(() => scheduleMicrotask(guarded(fn)));
}

/// Runs [fn] once after the next frame is drawn. With no frame scheduler
/// (a test without a binding), a timer only.
void safePostFrame(void Function() fn) {
  final g = guarded(fn);
  try {
    SchedulerBinding.instance.addPostFrameCallback((_) => sdkZone.run(g));
  } catch (_) {
    safeTimer(Duration.zero, fn);
  }
}

/// Runs [fn] after the next frame is drawn, in a later event-loop turn,
/// so the work does not lengthen that frame.
void safeFrame(void Function() fn) {
  safePostFrame(() => safeTimer(Duration.zero, fn));
}

/// Test hook: the number of exceptions caught since the last call.
int takeCaughtErrors() {
  final n = _caught;
  _caught = 0;
  return n;
}
