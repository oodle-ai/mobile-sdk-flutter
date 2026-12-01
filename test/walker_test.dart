// The wireframe walker on real Material screens. The capture chains of
// these tests are written to build/rrweb/; `node tool/rrweb-check.mjs
// build/rrweb` replays each one with rrweb's own Replayer and compares the
// result with a fresh full snapshot of the last screen.
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/privacy.dart';
import 'package:oodle_flutter/src/replay/rrweb.dart';
import 'package:oodle_flutter/src/replay/walker.dart';
import 'package:oodle_flutter/src/widgets/oodle_privacy.dart';

const rootKey = Key('replay-root');

/// A phone screen of 360 x 780 logical pixels.
Future<void> pumpApp(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyedSubtree(
      key: rootKey,
      child: MaterialApp(debugShowCheckedModeBanner: false, home: home),
    ),
  );
}

/// The time budget of a walk is wall time. A test that checks what a walk
/// gives must not depend on the speed of the machine (a cold JIT, a busy
/// CI runner), so it walks with this budget. The tests of the budget set
/// their own.
const int testBudgetMs = 60000;

WireframeSnapshot capture(
  WidgetTester tester, {
  int maxNodes = 2000,
  int budgetMs = testBudgetMs,
}) => captureWireframes(
  tester.element(find.byKey(rootKey)),
  maxNodes: maxNodes,
  budgetMs: budgetMs,
)!;

/// A capture in the real event loop, so the pictures of icons and
/// drawings can be encoded; the second capture has them.
Future<WireframeSnapshot> captureWithPictures(WidgetTester tester) async {
  await tester.runAsync(() async {
    capture(tester);
    for (var i = 0; i < 50 && !screenChangedSinceWalk(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  });
  return capture(tester);
}

Iterable<Wireframe> ofKind(WireframeSnapshot s, String k) =>
    s.nodes.where((n) => n.k == k);

Wireframe textNode(WireframeSnapshot s, String text) =>
    ofKind(s, WireframeKind.text).firstWhere((n) => n.tx == text);

bool hasText(WireframeSnapshot s, String text) =>
    ofKind(s, WireframeKind.text).any((n) => (n.tx ?? '').contains(text));

const PrivacyOptions showAll = PrivacyOptions(
  textAndInputPrivacy: TextAndInputPrivacy.maskSensitiveInputs,
);

/// Turns snapshots into one rrweb chain, as the recorder does, and writes
/// it with a fresh full snapshot of the last one, or of [screen]: what the
/// replay must show at the end.
List<RRWebEvent> writeChain(
  String name,
  List<WireframeSnapshot> snapshots, {
  PrivacyOptions privacy = showAll,
  List<String>? contains,
  List<String>? notContains,
  WireframeSnapshot? screen,
}) {
  final recorder = WireframeRecorder(privacy);
  final events = <RRWebEvent>[];
  for (var i = 0; i < snapshots.length; i++) {
    events.addAll(
      recorder.apply(snapshots[i], 1000 + i * 1000, 'app://demo/Home').events,
    );
  }
  final expected = WireframeRecorder(
    privacy,
  ).apply(screen ?? snapshots.last, 1000, 'app://demo/Home').events;
  final file = File('build/rrweb/walker-$name.json');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    jsonEncode({
      'events': [for (final e in events) e.toJson()],
      'expected': [for (final e in expected) e.toJson()],
      'contains': ?contains,
      'notContains': ?notContains,
      'snapshots': [for (final s in snapshots) s.toJson()],
    }),
  );
  return events;
}

/// A drawing of the app that can show what the user entered.
class SignaturePainter extends CustomPainter {
  const SignaturePainter();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawLine(
      Offset.zero,
      Offset(size.width, size.height),
      Paint()..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(SignaturePainter oldDelegate) => false;
}

class Counter extends StatefulWidget {
  const Counter({super.key});
  @override
  State<Counter> createState() => CounterState();
}

class CounterState extends State<Counter> {
  int count = 0;
  bool on = false;
  final controller = TextEditingController();

  void bump() => setState(() {
    count++;
    on = !on;
  });

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('Orders ($count)')),
      body: Column(
        children: [
          for (var i = 0; i < count; i++) ListTile(title: Text('Row $i')),
          TextField(
            controller: controller,
            decoration: const InputDecoration(hintText: 'Search'),
          ),
          Row(
            children: [
              Switch(value: on, onChanged: (_) {}),
              const Icon(Icons.star, color: Colors.orange),
              ElevatedButton(onPressed: bump, child: const Text('Add')),
            ],
          ),
        ],
      ),
    );
  }
}

void main() {
  setUp(resetWalker);

  testWidgets('describes text, boxes, inputs, switches and icons', (
    tester,
  ) async {
    await pumpApp(
      tester,
      Scaffold(
        appBar: AppBar(title: const Text('Inbox')),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const TextField(decoration: InputDecoration(hintText: 'Search')),
            Row(
              children: [
                Switch(value: true, onChanged: (_) {}),
                Checkbox(value: false, onChanged: (_) {}),
                const Icon(Icons.home),
              ],
            ),
            Container(
              width: 100,
              height: 40,
              decoration: BoxDecoration(
                color: const Color(0xFFFF0000),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF0000FF), width: 2),
              ),
            ),
            const SizedBox(
              width: 80,
              height: 20,
              child: ColoredBox(color: Color(0x8000FF00)),
            ),
            const RawImage(width: 50, height: 30),
            const Divider(),
          ],
        ),
      ),
    );
    final s = capture(tester);
    expect(s.width, 360);
    expect(s.height, 780);
    expect(s.truncated, isFalse);

    final title = textNode(s, 'Inbox');
    expect(title.fs, 22);
    expect(title.ln, isTrue);
    expect(title.tc, startsWith('#'));
    expect(title.y, lessThan(56));

    final field = ofKind(s, WireframeKind.input).single;
    expect(field.tx, '');
    expect(field.ph, 'Search');
    // The hint is the input's, not a text of its own.
    expect(hasText(s, 'Search'), isFalse);

    final toggles = ofKind(s, WireframeKind.toggle).toList();
    expect(toggles.map((t) => t.on), [true, false]);
    expect(toggles.first.w, 52);
    expect(toggles.first.h, 32);
    expect(toggles.last.w, 18);

    expect(ofKind(s, WireframeKind.vector), hasLength(1));
    expect(ofKind(s, WireframeKind.image).single.w, 50);

    final red = s.nodes.firstWhere((n) => n.bg == '#ff0000ff');
    expect(red.w, 100);
    expect(red.r, 8);
    expect(red.bw, 2);
    expect(red.bc, '#0000ffff');
    expect(s.nodes.any((n) => n.bg == '#00ff0080' && n.w == 80), isTrue);
    // The divider is a line of its own, 1 logical pixel high.
    expect(s.nodes.any((n) => n.k == WireframeKind.box && n.h == 1), isTrue);
    // The app bar is drawn after the body: the replay keeps that order.
    expect(s.nodes.indexOf(title), greaterThan(s.nodes.indexOf(field)));
  });

  testWidgets('ids are stable while the render objects live', (tester) async {
    await pumpApp(tester, const Counter());
    final first = capture(tester);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    final second = capture(tester);
    final before = {for (final n in first.nodes) n.id};
    final after = {for (final n in second.nodes) n.id};
    expect(after.containsAll(before), isTrue);
    expect(after.length, greaterThan(before.length));
    expect(hasText(second, 'Orders (1)'), isTrue);
    expect(hasText(second, 'Row 0'), isTrue);
    expect(ofKind(second, WireframeKind.toggle).single.on, isTrue);
  });

  testWidgets('gives the device lines of a text that wraps', (tester) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: SizedBox(
          width: 120,
          child: Text(
            'One two three four five six seven eight nine ten',
            style: TextStyle(fontSize: 14, height: 1.5, letterSpacing: 0.5),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
    final s = capture(tester);
    final t = ofKind(s, WireframeKind.text).single;
    expect(t.ln, isTrue);
    final lines = t.tx!.split('\n');
    expect(lines, hasLength(3));
    expect(lines.first, startsWith('One two'));
    expect(lines.last, endsWith('…'));
    expect(t.lh, 21);
    expect(t.ls, 0.5);
  });

  testWidgets('a rule for a widget type acts as an OodlePrivacy', (
    tester,
  ) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: Column(
          children: [
            _CardField(),
            _BalanceLine(
              child: OodlePrivacy(
                level: PrivacyLevel.allow,
                child: Text('Public'),
              ),
            ),
            Text('Free'),
          ],
        ),
      ),
    );
    final s = captureWireframes(
      tester.element(find.byKey(rootKey)),
      budgetMs: testBudgetMs,
      privacyRules: const {
        _CardField: PrivacyLevel.hidden,
        _BalanceLine: PrivacyLevel.mask,
      },
    )!;
    final hidden = ofKind(s, WireframeKind.hidden).single;
    expect(hidden.w, 200);
    expect(hasText(s, '4242'), isFalse);
    expect(textNode(s, 'Balance').pv, 'mask');
    // An OodlePrivacy inside the widget sets the level of its subtree.
    expect(textNode(s, 'Public').pv, 'allow');
    expect(textNode(s, 'Free').pv, isNull);
    expect(s.masks, hasLength(1));
    // Without the rules, the widgets are not private.
    expect(hasText(capture(tester), '4242'), isTrue);
  });

  testWidgets('OodlePrivacy hides, masks and allows', (tester) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: Column(
          children: [
            OodlePrivacy(
              level: PrivacyLevel.hidden,
              child: SizedBox(width: 200, height: 50, child: Text('Card 4242')),
            ),
            OodlePrivacy(
              level: PrivacyLevel.mask,
              child: Column(
                children: [
                  Text('Balance'),
                  OodlePrivacy(
                    level: PrivacyLevel.allow,
                    child: Text('Public'),
                  ),
                ],
              ),
            ),
            Text('Free'),
          ],
        ),
      ),
    );
    final s = capture(tester);
    final hidden = ofKind(s, WireframeKind.hidden).single;
    expect(hidden.w, 200);
    expect(hidden.h, 50);
    expect(hasText(s, '4242'), isFalse);
    expect(textNode(s, 'Balance').pv, 'mask');
    expect(textNode(s, 'Public').pv, 'allow');
    expect(textNode(s, 'Free').pv, isNull);
    expect(s.masks, hasLength(1));
    final areas = privateAreas(s);
    expect(areas, hasLength(2));
    expect(areas.first, [hidden.x, hidden.y, 200, 50]);

    final events = writeChain(
      'privacy',
      [s],
      privacy: const PrivacyOptions(
        textAndInputPrivacy: TextAndInputPrivacy.maskSensitiveInputs,
      ),
      contains: ['Hidden', 'xxxxxxx', 'Public', 'Free'],
      notContains: ['Balance', '4242'],
    );
    expect(events.first.type, EventType.meta);
  });

  testWidgets('masks sensitive inputs', (tester) async {
    await pumpApp(
      tester,
      Scaffold(
        body: Column(
          children: [
            TextField(controller: TextEditingController(text: 'plain')),
            TextField(
              obscureText: true,
              controller: TextEditingController(text: 'hunter2'),
            ),
            TextField(
              keyboardType: TextInputType.emailAddress,
              controller: TextEditingController(text: 'a@b.c'),
            ),
            TextField(
              autofillHints: const [AutofillHints.oneTimeCode],
              controller: TextEditingController(text: '123456'),
            ),
          ],
        ),
      ),
    );
    final s = capture(tester);
    final inputs = ofKind(s, WireframeKind.input).toList();
    expect(inputs.map((i) => i.sen ?? false), [false, true, true, true]);
    expect(inputs.first.tx, 'plain');
    final events = writeChain(
      'inputs',
      [s],
      contains: ['plain', '***'],
      notContains: ['hunter2', 'a@b.c', '123456'],
    );
    expect(events, isNotEmpty);
  });

  testWidgets('leaves out what does not draw', (tester) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: Column(
          children: [
            Opacity(opacity: 0, child: Text('Transparent')),
            Opacity(opacity: 0.5, child: Text('Half')),
            Offstage(child: Text('Offstage')),
            Visibility(
              visible: false,
              maintainState: true,
              child: Text('Invisible'),
            ),
            SizedBox(width: 0, height: 0, child: Text('Zero')),
            SizedBox(
              height: 40,
              child: IndexedStack(
                index: 1,
                children: [Text('Tab A'), Text('Tab B')],
              ),
            ),
          ],
        ),
      ),
    );
    final s = capture(tester);
    expect(hasText(s, 'Transparent'), isFalse);
    expect(textNode(s, 'Half').o, 0.5);
    expect(hasText(s, 'Offstage'), isFalse);
    expect(hasText(s, 'Invisible'), isFalse);
    expect(hasText(s, 'Zero'), isFalse);
    expect(hasText(s, 'Tab A'), isFalse);
    expect(hasText(s, 'Tab B'), isTrue);
  });

  testWidgets('clips views to their scroll view', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await pumpApp(
      tester,
      Scaffold(
        body: Column(
          children: [
            SizedBox(
              height: 100,
              child: ListView(
                controller: controller,
                children: [
                  for (var i = 0; i < 20; i++)
                    SizedBox(height: 30, child: Text('Item $i')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    controller.jumpTo(15);
    await tester.pump();
    final s = capture(tester);
    final first = textNode(s, 'Item 0');
    // Half of the first row is above the list: its top is cut.
    expect(first.c, isNotNull);
    expect(first.c![0], greaterThan(0));
    expect(hasText(s, 'Item 10'), isFalse);
  });

  testWidgets('keeps only the top route after a navigation', (tester) async {
    await pumpApp(
      tester,
      Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('Home')),
          body: ElevatedButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    Scaffold(appBar: AppBar(title: const Text('Details'))),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    final home = capture(tester);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final details = capture(tester);
    expect(hasText(details, 'Details'), isTrue);
    expect(hasText(details, 'Home'), isFalse);
    writeChain(
      'navigation',
      [home, details],
      contains: ['Details'],
      notContains: ['Open'],
    );
  });

  testWidgets('a dialog is drawn over the screen', (tester) async {
    await pumpApp(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(
                  title: Text('Delete?'),
                  content: Text('This cannot be undone.'),
                ),
              ),
              child: const Text('Delete'),
            ),
          ),
        ),
      ),
    );
    final before = capture(tester);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    final after = capture(tester);
    final title = textNode(after, 'Delete?');
    final button = textNode(after, 'Delete');
    // The dialog comes after the screen below it, so it draws on top.
    expect(
      after.nodes.indexOf(title),
      greaterThan(after.nodes.indexOf(button)),
    );
    writeChain('dialog', [before, after], contains: ['Delete?', 'Delete']);
  });

  testWidgets('sends icons and drawings as pictures, at a later capture', (
    tester,
  ) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: Column(
          children: [
            Icon(Icons.favorite, color: Color(0xFFE91E63), size: 32),
            SizedBox(
              width: 40,
              height: 40,
              child: CircularProgressIndicator(value: 0.6),
            ),
          ],
        ),
      ),
    );
    final first = capture(tester);
    expect(ofKind(first, WireframeKind.vector), hasLength(2));
    expect(
      ofKind(first, WireframeKind.vector).every((v) => v.img == null),
      isTrue,
    );
    final later = await captureWithPictures(tester);
    final vectors = ofKind(later, WireframeKind.vector).toList();
    expect(vectors, hasLength(2));
    for (final v in vectors) {
      expect(v.img, startsWith('data:image/png;base64,'));
    }
    // An icon picture is at most twice its size in logical pixels.
    final png = base64Decode(vectors.first.img!.split(',').last);
    expect(png.sublist(1, 4), utf8.encode('PNG'));
    writeChain(
      'pictures',
      [first, later],
      contains: ['data:image/png;base64,'],
    );
    // The picture of an unchanged icon is not drawn again.
    expect(screenChangedSinceWalk(), isFalse);
  });

  testWidgets('a masked drawing has no picture', (tester) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: OodlePrivacy(level: PrivacyLevel.mask, child: Icon(Icons.lock)),
      ),
    );
    final later = await captureWithPictures(tester);
    expect(ofKind(later, WireframeKind.vector).single.img, isNull);
  });

  testWidgets('a masking replay sends no picture of an app drawing', (
    tester,
  ) async {
    await pumpApp(
      tester,
      const Scaffold(
        body: Column(
          children: [
            CustomPaint(size: Size(80, 40), painter: SignaturePainter()),
            OodlePrivacy(
              level: PrivacyLevel.allow,
              child: CustomPaint(
                size: Size(80, 40),
                painter: SignaturePainter(),
              ),
            ),
            SizedBox(
              width: 40,
              height: 40,
              child: CircularProgressIndicator(value: 0.6),
            ),
            Icon(Icons.favorite),
          ],
        ),
      ),
    );
    WireframeSnapshot masked() => captureWireframes(
      tester.element(find.byKey(rootKey)),
      budgetMs: testBudgetMs,
      maskDrawings: true,
    )!;
    await tester.runAsync(() async {
      masked();
      for (var i = 0; i < 50 && !screenChangedSinceWalk(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    final later = masked();
    final vectors = ofKind(later, WireframeKind.vector).toList();
    expect(vectors, hasLength(4));
    // The app's drawing is a placeholder, unless an allow subtree is above.
    expect(vectors[0].img, isNull);
    expect(vectors[1].img, startsWith('data:image/png;base64,'));
    // A framework painter and an icon show no user data.
    expect(vectors[2].img, startsWith('data:image/png;base64,'));
    expect(vectors[3].img, startsWith('data:image/png;base64,'));
    writeChain(
      'masked-drawings',
      [later],
      privacy: const PrivacyOptions(
        textAndInputPrivacy: TextAndInputPrivacy.maskAll,
      ),
    );
  });

  testWidgets('one walk draws a limited number of drawings', (tester) async {
    const icons = [
      Icons.favorite, Icons.home, Icons.star, Icons.lock, Icons.mail,
      Icons.phone, Icons.map, Icons.alarm, Icons.camera, Icons.cloud,
      Icons.delete, Icons.edit, //
    ];
    await pumpApp(
      tester,
      Scaffold(body: Wrap(children: [for (final i in icons) Icon(i)])),
    );
    Future<WireframeSnapshot> walkAndWait() async {
      late WireframeSnapshot s;
      await tester.runAsync(() async {
        s = capture(tester);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      return s;
    }

    int pictures(WireframeSnapshot s) =>
        ofKind(s, WireframeKind.vector).where((v) => v.img != null).length;

    expect(pictures(await walkAndWait()), 0);
    // The drawings after the limit wait: the next capture must walk.
    expect(screenChangedSinceWalk(), isTrue);
    expect(pictures(await walkAndWait()), maxVectorPaintsPerWalk);
    final last = await walkAndWait();
    expect(pictures(last), icons.length);
  });

  testWidgets('a walk in slices gives the screen as it is after a frame', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await pumpApp(
      tester,
      Scaffold(
        body: ListView(
          controller: controller,
          children: [
            for (var i = 0; i < 40; i++)
              SizedBox(height: 50, child: Text('Row $i')),
          ],
        ),
      ),
    );
    final root = tester.element(find.byKey(rootKey));
    // In one slice or in many, a walk with no frame gives one snapshot.
    final sliced = startWireframeWalk(
      root,
      sliceMs: 0,
      budgetMs: testBudgetMs,
    )!;
    var slices = 1;
    while (!sliced.step()) {
      slices++;
    }
    expect(slices, greaterThan(10));
    expect(
      jsonEncode(sliced.finish()!.toJson()),
      jsonEncode(capture(tester).toJson()),
    );
    // A scroll between two slices: the rows that the walk reads after it
    // are where the screen shows them.
    var checked = 0;
    for (var before = 1; before < slices; before++) {
      controller.jumpTo(0);
      await tester.pump();
      final walk = startWireframeWalk(
        root,
        sliceMs: 0,
        budgetMs: testBudgetMs,
      )!;
      var done = false;
      for (var i = 0; i < before && !done; i++) {
        done = walk.step();
      }
      final readBefore = walk.nodeCount;
      controller.jumpTo(120);
      await tester.pump();
      while (!done) {
        done = walk.step();
      }
      final snapshot = walk.finish()!;
      final fresh = {for (final n in capture(tester).nodes) n.id: n};
      for (final n in snapshot.nodes.skip(readBefore)) {
        if (!(n.tx ?? '').startsWith('Row')) continue;
        final now = fresh[n.id];
        if (now == null) continue;
        checked++;
        expect(n.y, now.y, reason: '${n.tx} after $before slices');
      }
    }
    expect(checked, greaterThan(0));
  });

  testWidgets('a walk stops at the node limit and is truncated', (
    tester,
  ) async {
    await pumpApp(
      tester,
      Scaffold(
        body: Column(children: [for (var i = 0; i < 10; i++) Text('Line $i')]),
      ),
    );
    final cut = capture(tester, maxNodes: 4);
    expect(cut.truncated, isTrue);
    expect(cut.nodes, hasLength(4));
    final none = capture(tester, budgetMs: 0);
    expect(none.truncated, isTrue);
    final all = capture(tester);
    expect(all.truncated, isFalse);
    // The views that the cut walk did not reach stay in the replay.
    writeChain('truncated', [all, cut], screen: all, contains: ['Line 9']);
  });

  testWidgets('knows when nothing was drawn since the last walk', (
    tester,
  ) async {
    await pumpApp(tester, const Counter());
    expect(screenChangedSinceWalk(), isTrue);
    capture(tester);
    // No frame was drawn since the walk: the screen is the same.
    expect(screenChangedSinceWalk(), isFalse);
    tester.state<CounterState>(find.byType(Counter)).bump();
    expect(screenChangedSinceWalk(), isFalse);
    await tester.pump();
    expect(screenChangedSinceWalk(), isTrue);
    capture(tester);
    expect(screenChangedSinceWalk(), isFalse);
  });

  testWidgets('a chain of real screens replays to the last screen', (
    tester,
  ) async {
    await pumpApp(tester, const Counter());
    final snapshots = [await captureWithPictures(tester)];
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      snapshots.add(capture(tester));
    }
    await tester.enterText(find.byType(TextField), 'shoes');
    await tester.pumpAndSettle();
    snapshots.add(capture(tester));
    final events = writeChain(
      'counter',
      snapshots,
      contains: ['Orders (3)', 'Row 2', 'shoes'],
      notContains: ['Search'],
    );
    expect(events.where((e) => e.type == EventType.fullSnapshot), hasLength(1));
  });

  testWidgets('a scroll replays as moves of the rows', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await pumpApp(
      tester,
      Scaffold(
        appBar: AppBar(title: const Text('Feed')),
        body: ListView.builder(
          controller: controller,
          itemCount: 100,
          itemBuilder: (_, i) => ListTile(
            leading: const Icon(Icons.person),
            title: Text('Post $i'),
            subtitle: const Text('Subtitle'),
            trailing: Checkbox(value: i.isEven, onChanged: (_) {}),
          ),
        ),
      ),
    );
    final snapshots = [capture(tester)];
    for (final offset in [120.0, 900.0, 2000.0, 40.0]) {
      controller.jumpTo(offset);
      await tester.pump();
      snapshots.add(capture(tester));
    }
    writeChain('scroll', snapshots, contains: ['Post 1', 'Feed']);
  });
}

class _CardField extends StatelessWidget {
  const _CardField();

  @override
  Widget build(BuildContext context) =>
      const SizedBox(width: 200, height: 50, child: Text('Card 4242'));
}

class _BalanceLine extends StatelessWidget {
  const _BalanceLine({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Column(children: [const Text('Balance'), child]);
}
