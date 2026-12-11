import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'autopilot.dart';
import 'config.dart';
import 'crash_case.dart';
import 'scenario.dart';
import 'screens/board.dart';
import 'screens/comms.dart';
import 'screens/home.dart';
import 'screens/more.dart';
import 'screens/orders.dart';
import 'screens/rows.dart';
import 'telemetry/telemetry.dart';
import 'vitals.dart';

const Color _accent = Color(0xff1f6feb);

/// A small copy of the Fieldwork One demo: tabs, one telemetry interface
/// for both SDKs, a profile that starts a new session, and a view per tab.
///
/// Each tab is a named route. A tap on the tab bar replaces the route, so
/// the SDKs' navigator observers start a view for each tab, as in an app
/// that routes by name.
class FieldworkApp extends StatefulWidget {
  const FieldworkApp({super.key, required this.scenario, required this.status});

  final Scenario scenario;

  /// The status line at the top of each screen.
  final ValueNotifier<String> status;

  @override
  State<FieldworkApp> createState() => _FieldworkAppState();
}

class _FieldworkAppState extends State<FieldworkApp> {
  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();
  late final List<NavigatorObserver> _observers = [
    // The SDKs first, so their view starts before the app's own observer
    // runs for the same route.
    ...telemetry.observers(),
    _TabObserver(),
  ];
  void Function()? _stopWalk;

  void _go(String tab) {
    final navigator = _navigator.currentState;
    if (navigator == null || currentTab.value == tab) return;
    navigator.pushReplacementNamed(tab);
  }

  @override
  void initState() {
    super.initState();
    goTo = _go;
    // After the first frame: the first view started. That is the end of
    // the start time of a launch.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final crash = widget.scenario.crash;
      // A crash case calls it just before its fault.
      if (crash == null) reportReady(widget.scenario.name);
      // A scenario run replaces the autopilot, so that each run sends
      // only the events its checks look for.
      if (crash != null) {
        _stopWalk = runCrashCase(widget.scenario.name, crash);
      } else if (widget.scenario.name != 'none') {
        _stopWalk = runScenario(widget.scenario, _go);
      } else if (autopilot) {
        _stopWalk = runAutopilot(_go);
      }
    });
  }

  @override
  void dispose() {
    _stopWalk?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return telemetry.wrap(
      MaterialApp(
        title: 'Fieldwork',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: _accent, useMaterial3: true),
        navigatorKey: _navigator,
        navigatorObservers: _observers,
        initialRoute: tabs.first,
        onGenerateRoute: (settings) {
          final tab = tabs.contains(settings.name)
              ? settings.name!
              : tabs.first;
          return PageRouteBuilder<void>(
            settings: RouteSettings(name: tab),
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            pageBuilder: (context, _, _) => _TabPage(
              tab: tab,
              status: widget.status,
              go: _go,
              rows: widget.scenario.rows,
              still: widget.scenario.still,
            ),
          );
        },
      ),
    );
  }
}

/// Opens a tab from a screen (screens/more.dart starts a soak walk).
GoTo goTo = (_) {};

/// The tab on top of the navigator.
final ValueNotifier<String> currentTab = ValueNotifier(tabs.first);

/// Keeps [currentTab], and tells the SDK adapters that a new screen is on
/// top (Telemetry.view).
class _TabObserver extends NavigatorObserver {
  void _top(Route<dynamic>? route) {
    final name = route?.settings.name;
    if (name == null) return;
    currentTab.value = name;
    telemetry.view(name);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _top(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _top(newRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _top(previousRoute);
}

class _TabPage extends StatelessWidget {
  const _TabPage({
    required this.tab,
    required this.status,
    required this.go,
    required this.rows,
    required this.still,
  });

  final String tab;
  final ValueNotifier<String> status;
  final GoTo go;
  final int rows;
  final bool still;

  Widget _screen() => switch (tab) {
    'Orders' => const OrdersScreen(),
    'Comms' => const CommsScreen(),
    'More' => const MoreScreen(),
    _ => HomeScreen(onOpenOrders: () => go('Orders')),
  };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: ValueListenableBuilder(
                valueListenable: status,
                builder: (context, value, _) => Semantics(
                  label: 'Telemetry status',
                  child: Text(
                    value,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff777777),
                    ),
                  ),
                ),
              ),
            ),
            // Two thirds of the height, so the middle of the screen, which
            // CI taps, is on the button of the Home screen.
            Expanded(flex: 2, child: _screen()),
            if (!still) const Expanded(child: Board()),
            // Each tab is a new route, so a screen change builds all of it.
            if (rows > 0) Expanded(child: Rows(count: rows)),
            _TabBar(current: tab, go: go),
          ],
        ),
      ),
    );
  }
}

class _TabBar extends StatelessWidget {
  const _TabBar({required this.current, required this.go});

  final String current;
  final GoTo go;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xffcccccc), width: 0.5)),
      ),
      child: Row(
        children: [
          for (final t in tabs)
            Expanded(
              // CI taps a tab by this label (tap_label in
              // scripts/ci/device.sh). The label is the whole accessible
              // name of the tab, so the element is found by it on both
              // platforms.
              child: Listener(
                onPointerUp: (_) => touched(),
                child: Semantics(
                  label: t,
                  button: true,
                  selected: t == current,
                  excludeSemantics: true,
                  onTap: () => go(t),
                  child: InkWell(
                    onTap: () => go(t),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Text(
                        t,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: t == current
                              ? _accent
                              : const Color(0xff666666),
                          fontWeight: t == current
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
