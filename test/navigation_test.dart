import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/events/views.dart' as views;
import 'package:oodle_rum_flutter/src/navigation/oodle_navigator_observer.dart';

import 'support/rum_harness.dart';

late RumHarness h;

String? current() => views.getActiveView()?.name;

PageRoute<void> page(String? name) => PageRouteBuilder<void>(
  pageBuilder: (_, _, _) => const SizedBox(),
  settings: RouteSettings(name: name),
);

class _TestPage extends Page<void> {
  const _TestPage({required String super.name, required this.child});
  final Widget child;

  @override
  Route<void> createRoute(BuildContext context) =>
      PageRouteBuilder<void>(settings: this, pageBuilder: (_, _, _) => child);
}

void main() {
  setUp(() async {
    h = await startRum();
  });
  tearDown(() => h.dispose());

  group('observer calls', () {
    test('starts a view for each page that is pushed, and the page below '
        'on a pop', () {
      final o = OodleNavigatorObserver();
      final home = page('/home');
      final orders = page('/orders?id=42');
      o.didPush(home, null);
      expect(current(), '/home');
      final homeView = views.getActiveView()!.id;
      o.didPush(orders, home);
      // The query string can hold personal data.
      expect(current(), '/orders');
      o.didPop(orders, home);
      expect(current(), '/home');
      // Back on a screen is a new view of it.
      expect(views.getActiveView()!.id, isNot(homeView));
    });

    test('keeps the page as the view under a dialog', () {
      final o = OodleNavigatorObserver();
      final home = page('/home');
      o.didPush(home, null);
      final id = views.getActiveView()!.id;
      final dialog = RawDialogRoute<void>(
        pageBuilder: (_, _, _) => const SizedBox(),
        settings: const RouteSettings(name: 'dialog'),
      );
      o.didPush(dialog, home);
      expect(views.getActiveView()!.id, id);
      o.didPop(dialog, home);
      expect(views.getActiveView()!.id, id);
    });

    test('stops the view of a page that is popped onto a dialog', () {
      final o = OodleNavigatorObserver();
      final home = page('/home');
      final dialog = RawDialogRoute<void>(
        pageBuilder: (_, _, _) => const SizedBox(),
        settings: const RouteSettings(name: 'dialog'),
      );
      final details = page('/details');
      o.didPush(home, null);
      o.didPush(dialog, home);
      o.didPush(details, dialog);
      expect(current(), '/details');
      o.didPop(details, dialog);
      expect(current(), isNot('/details'));
    });

    test('skips a route without a name, and stops the view when the last '
        'page goes', () {
      final o = OodleNavigatorObserver();
      final home = page('/home');
      o.didPush(home, null);
      o.didPush(page(null), home);
      expect(current(), '/home');
      o.didPop(home, null);
      expect(views.getActiveView(), isNull);
    });

    test('follows a replace and a remove', () {
      final o = OodleNavigatorObserver();
      final a = page('/a');
      final b = page('/b');
      o.didPush(a, null);
      o.didReplace(newRoute: b, oldRoute: a);
      expect(current(), '/b');
      o.didRemove(b, null);
      expect(views.getActiveView(), isNull);
    });

    test('takes the view from the app extractor and filter', () {
      final o = OodleNavigatorObserver(
        viewInfoExtractor: (r) => r.settings.name == '/secret'
            ? null
            : OodleViewInfo(
                name: 'Screen ${r.settings.name}',
                attributes: {'k': 'v'},
              ),
        routeFilter: (r) => true,
      );
      o.didPush(page('/a'), null);
      expect(current(), 'Screen /a');
      o.didPush(page('/secret'), null);
      expect(current(), 'Screen /a');
    });

    test('an extractor that throws does not reach the app', () {
      final o = OodleNavigatorObserver(
        viewInfoExtractor: (r) => throw StateError('app bug'),
      );
      expect(() => o.didPush(page('/a'), null), returnsNormally);
      expect(views.getActiveView(), isNull);
    });
  });

  testWidgets('tracks the screens of a Navigator', (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xFF000000),
        pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
          settings: settings,
          pageBuilder: (context, _, _) => builder(context),
        ),
        navigatorKey: key,
        navigatorObservers: [OodleNavigatorObserver()],
        initialRoute: '/',
        routes: {
          '/': (_) => const Text('home'),
          '/details': (_) => const Text('details'),
        },
      ),
    );
    expect(current(), '/');
    unawaited(key.currentState!.pushNamed('/details'));
    await tester.pumpAndSettle();
    expect(current(), '/details');
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(current(), '/');
    unawaited(key.currentState!.pushReplacementNamed('/details'));
    await tester.pumpAndSettle();
    expect(current(), '/details');
  });

  testWidgets('tracks the pages of a Navigator with a page list', (
    tester,
  ) async {
    var pages = <Page<void>>[
      const _TestPage(name: '/list', child: Text('list')),
    ];
    late StateSetter setPages;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: StatefulBuilder(
          builder: (context, setState) {
            setPages = setState;
            return Navigator(
              observers: [OodleNavigatorObserver()],
              pages: pages,
              onDidRemovePage: (page) {},
            );
          },
        ),
      ),
    );
    expect(current(), '/list');
    setPages(() {
      pages = [...pages, const _TestPage(name: '/item/7', child: Text('item'))];
    });
    await tester.pumpAndSettle();
    expect(current(), '/item/7');
    setPages(() => pages = [pages.first]);
    await tester.pumpAndSettle();
    expect(current(), '/list');
  });
}
