import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/privacy.dart';
import 'package:oodle_flutter/src/widgets/oodle_privacy.dart';

Element elementOf(WidgetTester tester, Key key) =>
    tester.element(find.byKey(key));

void main() {
  testWidgets('OodlePrivacy does not change the layout of its child', (
    tester,
  ) async {
    const box = Key('box');
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: OodlePrivacy(
            level: PrivacyLevel.hidden,
            child: SizedBox(key: box, width: 120, height: 40),
          ),
        ),
      ),
    );
    expect(tester.getSize(find.byKey(box)), const Size(120, 40));
    expect(find.byType(OodlePrivacy), findsOneWidget);
  });

  testWidgets('the nearest OodlePrivacy sets the level', (tester) async {
    const outer = Key('outer');
    const inner = Key('inner');
    const free = Key('free');
    const self = Key('self');
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            const SizedBox(key: free, height: 10),
            OodlePrivacy(
              level: PrivacyLevel.mask,
              child: Column(
                children: [
                  const SizedBox(key: outer, height: 10),
                  const OodlePrivacy(
                    level: PrivacyLevel.allow,
                    child: SizedBox(key: inner, height: 10),
                  ),
                  OodlePrivacy(
                    key: self,
                    level: PrivacyLevel.hidden,
                    child: Container(height: 10),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    expect(privacyLevelOf(elementOf(tester, free)), isNull);
    expect(privacyLevelOf(elementOf(tester, outer)), PrivacyLevel.mask);
    expect(privacyLevelOf(elementOf(tester, inner)), PrivacyLevel.allow);
    // The element of the OodlePrivacy itself has its own level.
    expect(privacyLevelOf(elementOf(tester, self)), PrivacyLevel.hidden);
  });

  testWidgets('a rule for a widget type sets the level of its subtree', (
    tester,
  ) async {
    const inside = Key('inside');
    const rules = {_Secret: PrivacyLevel.hidden};
    await tester.pumpWidget(const _Secret(child: SizedBox(key: inside)));
    final element = elementOf(tester, inside);
    expect(privacyLevelOf(element), isNull);
    expect(
      widgetPrivacyLevel(const _Secret(child: SizedBox()), rules),
      PrivacyLevel.hidden,
    );
    expect(widgetPrivacyLevel(const SizedBox(), rules), isNull);
    expect(
      widgetPrivacyLevel(
        const OodlePrivacy(level: PrivacyLevel.allow, child: SizedBox()),
        rules,
      ),
      PrivacyLevel.allow,
    );
  });

  testWidgets('a lookup never throws, also for an element that left the tree', (
    tester,
  ) async {
    const box = Key('box');
    await tester.pumpWidget(
      const OodlePrivacy(
        level: PrivacyLevel.mask,
        child: SizedBox(key: box),
      ),
    );
    final element = elementOf(tester, box);
    await tester.pumpWidget(const SizedBox());
    // A defunct element cannot look up; the guard gives null.
    expect(() => privacyLevelOf(element), returnsNormally);
  });

  test('the wire names of the levels', () {
    expect(privacyLevelName(PrivacyLevel.hidden), 'hidden');
    expect(privacyLevelName(PrivacyLevel.mask), 'mask');
    expect(privacyLevelName(PrivacyLevel.allow), 'allow');
  });
}

class _Secret extends StatelessWidget {
  const _Secret({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}
