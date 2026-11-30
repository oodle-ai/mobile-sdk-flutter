import 'dart:async';

import 'model.dart';
import 'telemetry/telemetry.dart';

/// The tabs of the app. Each tab is a named route, so the SDKs' navigator
/// observers give a view for each one.
const List<String> tabs = ['Home', 'Orders', 'Comms', 'More'];

/// Opens a tab.
typedef GoTo = void Function(String tab);

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// Walks through the app the way a driver does at the start of a shift,
/// so CI gets every event type without taps it cannot script. It ends on
/// Home, where CI taps the middle of the screen. Returns a stop function.
void Function() runAutopilot(GoTo go) {
  var stopped = false;
  Future<void> step(int ms, FutureOr<void> Function() fn) async {
    await wait(ms);
    if (!stopped) await fn();
  }

  unawaited(() async {
    await step(1500, () => telemetry.action('Fixture action', {'step': 1}));
    await step(1000, () => go('Orders'));
    await step(
      1500,
      () => telemetry.operation('order.complete', 'FW-1042', () => wait(300)),
    );
    await step(
      500,
      () => telemetry.error(
        const FixtureError('Fixture handled error'),
        StackTrace.current,
        {'screen': 'Orders'},
      ),
    );
    await step(500, () => go('Comms'));
    await step(2000, () => go('More'));
    await step(2000, () => go('Home'));
  }());
  return () => stopped = true;
}
