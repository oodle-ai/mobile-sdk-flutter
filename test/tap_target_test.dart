// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/privacy.dart';
import 'package:oodle_flutter/src/events/tap_target.dart';
import 'package:oodle_flutter/src/widgets/oodle_privacy.dart';
import 'package:oodle_flutter/src/widgets/oodle_rum_app.dart';

/// Pumps [child] in a Material app under a root that the resolver stops
/// at, as `OodleRumApp` is.
Future<Element> pumpApp(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    KeyedSubtree(
      key: const ValueKey('root'),
      child: MaterialApp(
        home: Scaffold(body: Center(child: child)),
      ),
    ),
  );
  return tester.element(find.byKey(const ValueKey('root')));
}

/// The target of a tap at the center of [finder].
TapTarget? targetAt(
  WidgetTester tester,
  Element root,
  Finder finder, {
  bool useSemanticsLabel = true,
  bool maskText = false,
}) {
  final hit = hitTestElement(root, tester.getCenter(finder));
  expect(hit.hit, isTrue);
  expect(hit.element, isNotNull, reason: 'the hit has an element');
  return resolveTapTarget(
    hit.element,
    root: root,
    useSemanticsLabel: useSemanticsLabel,
    maskText: maskText,
  );
}

void noop() {}

void main() {
  group('resolveTapTarget', () {
    testWidgets('names a button by its text, as the reference SDK does', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        ElevatedButton(onPressed: noop, child: const Text('Save draft')),
      );
      final t = targetAt(tester, root, find.text('Save draft'))!;
      expect(t.name, 'Button(Save draft)');
      expect(t.component, 'Button');
      expect(t.label, 'Save draft');
      expect(t.path, endsWith('ElevatedButton'));
      expect(t.path, contains('Scaffold'));
      expect(t.private, isFalse);
    });

    testWidgets('names the other button kinds as Button', (tester) async {
      for (final button in <Widget>[
        TextButton(onPressed: noop, child: const Text('Go')),
        OutlinedButton(onPressed: noop, child: const Text('Go')),
        FilledButton(onPressed: noop, child: const Text('Go')),
      ]) {
        final root = await pumpApp(tester, button);
        expect(targetAt(tester, root, find.text('Go'))!.name, 'Button(Go)');
      }
    });

    testWidgets('names an icon button by its tooltip, not by its glyph', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        IconButton(
          onPressed: noop,
          tooltip: 'Notifications',
          icon: const Icon(Icons.notifications),
        ),
      );
      final t = targetAt(tester, root, find.byType(IconButton))!;
      expect(t.name, 'IconButton(Notifications)');
    });

    testWidgets('uses the icon label of an icon button without a tooltip', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        IconButton(
          onPressed: noop,
          icon: const Icon(Icons.delete, semanticLabel: 'Delete'),
        ),
      );
      expect(
        targetAt(tester, root, find.byType(IconButton))!.name,
        'IconButton(Delete)',
      );
    });

    testWidgets('gives unknown for a target without a label', (tester) async {
      final root = await pumpApp(
        tester,
        IconButton(onPressed: noop, icon: const Icon(Icons.delete)),
      );
      final t = targetAt(tester, root, find.byType(IconButton))!;
      expect(t.name, 'IconButton(unknown)');
      expect(t.label, '');
    });

    testWidgets('ignores a tap on a widget that does not respond', (
      tester,
    ) async {
      final root = await pumpApp(tester, const Text('Just text'));
      expect(targetAt(tester, root, find.text('Just text')), isNull);
    });

    testWidgets('ignores a disabled button', (tester) async {
      final root = await pumpApp(
        tester,
        const ElevatedButton(onPressed: null, child: Text('Off')),
      );
      expect(targetAt(tester, root, find.text('Off')), isNull);
    });

    testWidgets('names a floating action button by its tooltip', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        FloatingActionButton(
          onPressed: noop,
          tooltip: 'Add order',
          child: const Icon(Icons.add),
        ),
      );
      expect(
        targetAt(tester, root, find.byType(FloatingActionButton))!.name,
        'FloatingActionButton(Add order)',
      );
    });

    testWidgets('prefers a list tile to the InkWell inside it', (tester) async {
      final root = await pumpApp(
        tester,
        ListTile(title: const Text('Customers & sites'), onTap: noop),
      );
      expect(
        targetAt(tester, root, find.text('Customers & sites'))!.name,
        'ListTile(Customers & sites)',
      );
    });

    testWidgets('names an InkWell or a GestureDetector without its text', (
      tester,
    ) async {
      var root = await pumpApp(
        tester,
        InkWell(onTap: noop, child: const Text('Card FW-1043')),
      );
      expect(
        targetAt(tester, root, find.text('Card FW-1043'))!.name,
        'InkWell(unknown)',
      );
      root = await pumpApp(
        tester,
        GestureDetector(onTap: noop, child: const Text('Row')),
      );
      expect(
        targetAt(tester, root, find.text('Row'))!.name,
        'GestureDetector(unknown)',
      );
    });

    testWidgets('a Semantics label names an InkWell', (tester) async {
      final root = await pumpApp(
        tester,
        Semantics(
          label: 'Open order',
          child: InkWell(onTap: noop, child: const Text('FW-1043')),
        ),
      );
      expect(
        targetAt(tester, root, find.text('FW-1043'))!.name,
        'InkWell(Open order)',
      );
    });

    testWidgets('a Semantics label names an InkWell inside a Material', (
      tester,
    ) async {
      // A list card: the Material between the label and the InkWell builds
      // many elements of its own.
      final root = await pumpApp(
        tester,
        Semantics(
          label: 'Order FW-1043, Northside Clinic',
          button: true,
          excludeSemantics: true,
          child: Material(
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              onTap: noop,
              child: const Padding(
                padding: EdgeInsets.all(14),
                child: Text('FW-1043'),
              ),
            ),
          ),
        ),
      );
      final text = find.text('FW-1043');
      expect(
        targetAt(tester, root, text)!.name,
        'InkWell(Order FW-1043, Northside Clinic)',
      );
      // Text that the replay masks is not sent: the label is visible text.
      expect(
        targetAt(tester, root, text, maskText: true)!.name,
        'InkWell(unknown)',
      );
      expect(
        targetAt(tester, root, text, useSemanticsLabel: false)!.name,
        'InkWell(unknown)',
      );
    });

    testWidgets('a Semantics label of a group does not name each target', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        Semantics(
          label: 'Order actions',
          child: Material(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkWell(onTap: noop, child: const Text('Call')),
                InkWell(onTap: noop, child: const Text('Map')),
              ],
            ),
          ),
        ),
      );
      expect(
        targetAt(tester, root, find.text('Call'))!.name,
        'InkWell(unknown)',
      );
    });

    testWidgets('names switches, checkboxes and sliders', (tester) async {
      var root = await pumpApp(tester, Switch(value: true, onChanged: (_) {}));
      expect(targetAt(tester, root, find.byType(Switch))!.component, 'Switch');
      root = await pumpApp(tester, Checkbox(value: true, onChanged: (_) {}));
      expect(
        targetAt(tester, root, find.byType(Checkbox))!.component,
        'Checkbox',
      );
      root = await pumpApp(
        tester,
        SizedBox(width: 300, child: Slider(value: 0.5, onChanged: (_) {})),
      );
      expect(targetAt(tester, root, find.byType(Slider))!.component, 'Slider');
      root = await pumpApp(tester, const Switch(value: true, onChanged: null));
      expect(targetAt(tester, root, find.byType(Switch)), isNull);
    });

    testWidgets('names tabs and bar items by their text', (tester) async {
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('root'),
          child: MaterialApp(
            home: DefaultTabController(
              length: 2,
              child: Scaffold(
                appBar: AppBar(
                  bottom: const TabBar(
                    tabs: [
                      Tab(text: 'Orders'),
                      Tab(text: 'Sites'),
                    ],
                  ),
                ),
                bottomNavigationBar: BottomNavigationBar(
                  onTap: (_) {},
                  items: const [
                    BottomNavigationBarItem(
                      icon: Icon(Icons.home),
                      label: 'Home',
                    ),
                    BottomNavigationBarItem(
                      icon: Icon(Icons.settings),
                      label: 'Settings',
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      final root = tester.element(find.byKey(const ValueKey('root')));
      expect(targetAt(tester, root, find.text('Sites'))!.name, 'Tab(Sites)');
      expect(
        targetAt(tester, root, find.text('Settings'))!.name,
        'BottomNavigationBarItem(Settings)',
      );
    });

    testWidgets('names navigation bar destinations', (tester) async {
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('root'),
          child: MaterialApp(
            home: Scaffold(
              bottomNavigationBar: NavigationBar(
                onDestinationSelected: (_) {},
                destinations: const [
                  NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
                  NavigationDestination(icon: Icon(Icons.map), label: 'Routes'),
                ],
              ),
            ),
          ),
        ),
      );
      final root = tester.element(find.byKey(const ValueKey('root')));
      expect(
        targetAt(tester, root, find.byIcon(Icons.map))!.name,
        'NavigationDestination(Routes)',
      );
    });

    testWidgets('names chips', (tester) async {
      final root = await pumpApp(
        tester,
        ActionChip(label: const Text('Filter'), onPressed: noop),
      );
      expect(
        targetAt(tester, root, find.text('Filter'))!.name,
        'ActionChip(Filter)',
      );
    });

    testWidgets('OodleActionName names the tap, also a wrapper above', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        OodleActionName(
          name: 'Open order',
          child: ElevatedButton(onPressed: noop, child: const Text('FW-1042')),
        ),
      );
      final t = targetAt(tester, root, find.text('FW-1042'))!;
      expect(t.name, 'Button(Open order)');
      expect(t.label, 'Open order');
    });

    testWidgets('skips the tooltip when semantics labels are off', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        IconButton(
          onPressed: noop,
          tooltip: 'secret',
          icon: const Icon(Icons.lock),
        ),
      );
      expect(
        targetAt(
          tester,
          root,
          find.byType(IconButton),
          useSemanticsLabel: false,
        )!.name,
        'IconButton(unknown)',
      );
    });
  });

  group('resolveTapTarget privacy', () {
    Future<Element> rowIn(WidgetTester tester, PrivacyLevel? level) {
      final Widget row = ListTile(
        title: const Text(r'John Smith, balance $4,210'),
        onTap: noop,
      );
      return pumpApp(
        tester,
        level == null ? row : OodlePrivacy(level: level, child: row),
      );
    }

    final text = find.text(r'John Smith, balance $4,210');

    testWidgets('sends no text from a tap inside a hidden or masked subtree', (
      tester,
    ) async {
      for (final level in [PrivacyLevel.hidden, PrivacyLevel.mask]) {
        final root = await rowIn(tester, level);
        final t = targetAt(tester, root, text)!;
        expect(t.name, 'ListTile(unknown)');
        expect(t.label, '');
        expect(t.private, isTrue);
      }
    });

    testWidgets('keeps the OodleActionName inside a masked subtree', (
      tester,
    ) async {
      final root = await pumpApp(
        tester,
        OodlePrivacy(
          level: PrivacyLevel.hidden,
          child: OodleActionName(
            name: 'Open account',
            child: ListTile(title: const Text('John'), onTap: noop),
          ),
        ),
      );
      final t = targetAt(tester, root, find.text('John'))!;
      expect(t.name, 'ListTile(Open account)');
      expect(t.private, isTrue);
    });

    testWidgets('masks the label under mask-all, except in an allow subtree', (
      tester,
    ) async {
      var root = await rowIn(tester, null);
      final masked = targetAt(tester, root, text, maskText: true)!;
      expect(masked.label, '');
      expect(masked.private, isFalse);
      root = await rowIn(tester, PrivacyLevel.allow);
      final allowed = targetAt(tester, root, text, maskText: true)!;
      expect(allowed.label, r'John Smith, balance $4,210');
    });

    testWidgets('does not take a label from a hidden or masked child', (
      tester,
    ) async {
      for (final level in [PrivacyLevel.hidden, PrivacyLevel.mask]) {
        final root = await pumpApp(
          tester,
          ListTile(
            leading: const Icon(Icons.person),
            title: OodlePrivacy(
              level: level,
              child: const Text('anna@example.com'),
            ),
            subtitle: const Text('Account'),
            onTap: noop,
          ),
        );
        final t = targetAt(tester, root, find.text('Account'))!;
        expect(t.name, isNot(contains('anna@example.com')));
        expect(t.label, 'Account');
        expect(t.private, isFalse);
      }
      // An allow child gives its text, as before.
      final root = await pumpApp(
        tester,
        ListTile(
          title: const OodlePrivacy(
            level: PrivacyLevel.allow,
            child: Text('Anna'),
          ),
          onTap: noop,
        ),
      );
      expect(targetAt(tester, root, find.text('Anna'))!.label, 'Anna');
    });

    testWidgets('uses the text of the target when nothing masks it', (
      tester,
    ) async {
      final root = await rowIn(tester, null);
      final t = targetAt(tester, root, text)!;
      expect(t.label, r'John Smith, balance $4,210');
      expect(t.private, isFalse);
    });

    test('masks tap text only when the replay is on and masks all text', () {
      // The default privacy is mask-all also when replay is off. Then
      // there is no replay to match, and taps keep their labels.
      expect(masksTapText(SessionReplayConfig.disabled), isFalse);
      expect(masksTapText(const SessionReplayConfig()), isTrue);
      expect(
        masksTapText(
          const SessionReplayConfig(
            textAndInputPrivacy: TextAndInputPrivacy.maskAllInputs,
          ),
        ),
        isFalse,
      );
    });
  });

  group('helpers', () {
    test('clips a long label to one line of 100 characters', () {
      final long = List.filled(60, 'word').join('\n');
      final clipped = clipLabel(long);
      expect(clipped.length, lessThanOrEqualTo(100));
      expect(clipped, isNot(contains('\n')));
      expect(clipped.endsWith('…'), isTrue);
    });
  });
}
