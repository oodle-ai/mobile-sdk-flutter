import 'dart:async';

import 'autopilot.dart';
import 'config.dart';
import 'fixture_native.dart';
import 'scenario.dart';
import 'telemetry/telemetry.dart';

/// A case of scripts/compare/crash-reporters.sh: the SDKs to start, in
/// order, and the fault to make.
class CrashCase {
  const CrashCase({
    required this.order,
    required this.kind,
    this.ms = 0,
    this.gap = const Duration(milliseconds: 1500),
  });

  /// `oodle`, `reference` and `sentry`, in the order that they start.
  final List<TelemetryProvider> order;

  /// `dart` (an uncaught Dart error), `block` (the main thread sleeps for
  /// [ms]), `none`, `jvm` or `objc` (an uncaught exception), or a native
  /// fault (fixture_native.dart).
  final String kind;
  final int ms;

  /// The time between the starts of two SDKs. With zero, they start as in
  /// the startup code of an app.
  final Duration gap;
}

/// Makes the fault of [c] while the app runs its screen as usual.
/// scripts/compare/crash-reporters.sh waits for the `ready` call, which
/// comes just before the fault.
void Function() runCrashCase(String name, CrashCase c) {
  var stopped = false;
  unawaited(() async {
    await wait(3000);
    if (stopped) return;
    telemetry.action('scenario:$name');
    await wait(4000);
    if (stopped) return;
    reportReady(name);
    await wait(500);
    if (stopped) return;
    switch (c.kind) {
      case 'none':
        break;
      case 'dart':
        throwUncaught();
      case 'block':
        await blockNatively(c.ms);
      case 'jvm' || 'objc':
        await crashNatively();
      default:
        await faultNatively(c.kind);
    }
  }());
  return () => stopped = true;
}
