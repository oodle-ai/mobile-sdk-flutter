/// Screen views from a `Navigator`.
library;

import 'package:flutter/widgets.dart';

import '../core/guard.dart';
import '../core/ids.dart';
import '../rum.dart';

/// The view of a route.
class OodleViewInfo {
  const OodleViewInfo({required this.name, this.attributes});

  /// The screen name (`app_screen_name`).
  final String name;

  /// Attributes of the view (`event_attributes`).
  final Map<String, Object?>? attributes;
}

/// The view of a route, or null when the route is not a view.
typedef ViewInfoExtractor = OodleViewInfo? Function(Route<Object?> route);

/// The default [ViewInfoExtractor]: the route name (`RouteSettings.name`)
/// without its query string or fragment, which can hold personal data.
/// A route without a name is not a view.
OodleViewInfo? defaultViewInfoExtractor(Route<Object?> route) {
  final name = route.settings.name;
  if (name == null || name.isEmpty) return null;
  final end = name.indexOf(RegExp('[?#]'));
  final clean = end < 0 ? name : name.substring(0, end);
  return OodleViewInfo(name: clean.isEmpty ? name : clean);
}

/// The default route filter: only pages are views. Dialogs, popups and
/// bottom sheets show over a screen, and the screen goes on under them.
bool defaultRouteFilter(Route<Object?> route) => route is PageRoute;

/// The key of each route, the same for all of its life. A route that
/// comes back to the top keeps its key, as a route in other navigation
/// libraries does.
final Expando<String> _routeKeys = Expando<String>('oodle_route_key');

String _keyOf(Route<Object?> route) => _routeKeys[route] ??= uuid();

/// Starts a view for each screen that a navigator shows, and stops it
/// when the screen goes.
///
/// Give one to each navigator: `MaterialApp(navigatorObservers: [...])`,
/// `GoRouter(observers: [...])`, or the `observers` of a nested
/// `Navigator`. A navigator can have only one instance, so make a new one
/// for each. The screen of the last navigation in any navigator is the
/// current view.
class OodleNavigatorObserver extends RouteObserver<ModalRoute<Object?>> {
  OodleNavigatorObserver({
    ViewInfoExtractor? viewInfoExtractor,
    bool Function(Route<Object?> route)? routeFilter,
  }) : viewInfoExtractor = viewInfoExtractor ?? defaultViewInfoExtractor,
       routeFilter = routeFilter ?? defaultRouteFilter;

  /// Gives the view of a route. Return null to skip the route.
  final ViewInfoExtractor viewInfoExtractor;

  /// Selects the routes that are views. Default: `PageRoute`s.
  final bool Function(Route<Object?> route) routeFilter;

  OodleViewInfo? _info(Route<Object?>? route) {
    if (route == null) return null;
    // unguarded: the app's filter and extractor. The caller's guard
    // catches their exceptions; a route with a failed one is not a view.
    if (!routeFilter(route)) return null;
    return viewInfoExtractor(route);
  }

  void _start(Route<Object?> route, OodleViewInfo info) {
    OodleRum.startView(
      _keyOf(route),
      name: info.name,
      attributes: info.attributes,
    );
  }

  /// The view routes that were pushed and are not gone, oldest first. A
  /// page under a popup is in it, so it can be the view again when a page
  /// above the popup goes.
  final List<Route<Object?>> _pages = [];

  /// [shown] is on top now. When it is not a view, the view of [gone]
  /// stops, and the nearest page under [shown] is the view again.
  void _show(Route<Object?>? shown, Route<Object?>? gone) {
    final info = _info(shown);
    if (shown != null && info != null) {
      // A new view stops the view before it.
      _start(shown, info);
      return;
    }
    if (gone == null || _info(gone) == null) return;
    // A page went, and a popup or nothing is on top. The page under the
    // popup shows again. Without this, the view of the page that went
    // stays open while the user sees another page.
    OodleRum.stopView(_keyOf(gone));
    for (final page in _pages.reversed) {
      if (!page.isActive) continue;
      final below = _info(page);
      if (below != null) _start(page, below);
      return;
    }
  }

  @override
  void didPush(Route<Object?> route, Route<Object?>? previousRoute) {
    super.didPush(route, previousRoute);
    guardVoid(() {
      final info = _info(route);
      if (info == null) return;
      _pages.add(route);
      _start(route, info);
    });
  }

  @override
  void didPop(Route<Object?> route, Route<Object?>? previousRoute) {
    super.didPop(route, previousRoute);
    guardVoid(() {
      _pages.remove(route);
      _show(previousRoute, route);
    });
  }

  @override
  void didReplace({Route<Object?>? newRoute, Route<Object?>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    guardVoid(() {
      final i = oldRoute == null ? -1 : _pages.indexOf(oldRoute);
      if (i >= 0) _pages.removeAt(i);
      if (newRoute != null && _info(newRoute) != null) {
        _pages.insert(i >= 0 ? i : _pages.length, newRoute);
      }
      _show(newRoute, oldRoute);
    });
  }

  @override
  void didRemove(Route<Object?> route, Route<Object?>? previousRoute) {
    super.didRemove(route, previousRoute);
    guardVoid(() {
      _pages.remove(route);
      // The removed route can be under the top one; its view stops only
      // when it is the current view (stopView checks the key).
      if (_info(route) != null) OodleRum.stopView(_keyOf(route));
      final below = previousRoute;
      if (below != null && below.isCurrent) {
        final info = _info(below);
        if (info != null) _start(below, info);
      }
    });
  }
}
