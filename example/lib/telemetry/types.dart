import 'package:flutter/widgets.dart';

import '../model.dart';

typedef Attributes = Map<String, Object>;

/// One interface for each SDK, as in the Fieldwork One demo, so the app
/// uses the SDKs the way that app does.
abstract class Telemetry {
  /// Starts the SDK, then runs [next] (the next SDK, or the app) inside
  /// it. [replay] false starts the SDK without session replay. Gives a
  /// status line for the screen.
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  });

  /// A new screen is on top. The SDKs start their views from their
  /// navigator observers ([observers]); this only resets what [ready]
  /// reports for the screen.
  void view(String name);
  void action(String name, [Attributes attributes = const {}]);
  void error(Object error, StackTrace? stackTrace, [Attributes attributes]);
  Future<void> user(User? user);
  Future<void> consent(bool granted);
  Future<void> replay(bool record);

  /// The content of the current screen is loaded.
  void ready();
  Future<String?> sessionId();
  Future<T> operation<T>(String name, String key, Future<T> Function() action);

  /// The widgets that the SDK needs above the app: tap tracking and the
  /// root of the session replay.
  Widget wrap(Widget app);

  /// The navigator observers that start a view for each named route.
  List<NavigatorObserver> observers();
}
