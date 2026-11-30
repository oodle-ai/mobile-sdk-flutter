// The rrweb output of the replay. The chains of events that these tests
// make are written to build/rrweb/; `node tool/rrweb-check.mjs build/rrweb`
// replays each one with rrweb's own Replayer and compares the result with a
// fresh full snapshot, as the player would show it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/replay/rrweb.dart';

const double w0 = 400;
const double h0 = 800;

typedef Raw = Map<String, Object?>;

Wireframe wf(Raw raw) => Wireframe.fromJson(raw)!;

WireframeSnapshot snap(
  List<Raw> nodes, {
  double width = w0,
  double height = h0,
  bool truncated = false,
}) => WireframeSnapshot(
  width: width,
  height: height,
  nodes: [for (final n in nodes) wf(n)],
  truncated: truncated,
);

const Raw root = {
  'id': 1,
  'k': 's',
  'x': 0,
  'y': 0,
  'w': w0,
  'h': h0,
  'bg': '#ffffffff',
};
const Raw header = {
  'id': 2,
  'k': 's',
  'x': 0,
  'y': 0,
  'w': w0,
  'h': 60,
  'bg': '#1e3a5fff',
};
const Raw title = {
  'id': 3,
  'k': 't',
  'x': 16,
  'y': 16,
  'w': 200,
  'h': 24,
  'tx': 'Inbox',
  'tc': '#ffffffff',
  'fs': 18,
  'fw': 700,
};
const Raw input = {
  'id': 4,
  'k': 'in',
  'x': 16,
  'y': 100,
  'w': 300,
  'h': 40,
  'tx': 'secret note',
  'bg': '#eeeeeeff',
};
const Raw image = {'id': 5, 'k': 'i', 'x': 16, 'y': 200, 'w': 100, 'h': 100};

const PrivacyOptions maskAllInputs = PrivacyOptions(
  textAndInputPrivacy: TextAndInputPrivacy.maskAllInputs,
);

WireframeRecorder newRecorder([PrivacyOptions p = maskAllInputs]) =>
    WireframeRecorder(p);

List<Map<String, Object?>> json(List<RRWebEvent> events) => [
  for (final e in events) e.toJson(),
];

List<RRWebEvent> fullOnly(List<Raw> nodes) =>
    newRecorder().apply(snap(nodes), 1000, 'app://demo/Home').events;

/// Writes a chain for `tool/rrweb-check.mjs`.
void writeChain(
  String name,
  List<RRWebEvent> events, {
  List<RRWebEvent>? expected,
  List<String>? contains,
  List<String>? notContains,
  int? divs,
  Map<String, int>? counts,
}) {
  final file = File('build/rrweb/rrweb-$name.json');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    jsonEncode({
      'events': json(events),
      'expected': ?(expected == null ? null : json(expected)),
      'contains': ?contains,
      'notContains': ?notContains,
      'divs': ?divs,
      'counts': ?counts,
    }),
  );
}

int fullSnapshots(List<RRWebEvent> events) =>
    events.where((e) => e.type == EventType.fullSnapshot).length;

void main() {
  group('WireframeRecorder', () {
    test('starts with Meta and a full snapshot', () {
      final r = newRecorder();
      final out = r.apply(snap([root, header, title]), 1000, 'app://demo/Home');
      expect(out.full, isTrue);
      expect(out.events.map((e) => e.type), [
        EventType.meta,
        EventType.fullSnapshot,
      ]);
      expect(out.events[0].data, {
        'href': 'app://demo/Home',
        'width': 400,
        'height': 800,
      });
    });

    test('sends nothing when the screen did not change', () {
      final r = newRecorder();
      r.apply(snap([root, header, title]), 1000, 'h');
      expect(r.apply(snap([root, header, title]), 2000, 'h').events, isEmpty);
    });

    test(
      'sends a mutation for added, removed, restyled and retexted views',
      () {
        final r = newRecorder();
        r.apply(snap([root, header, title, image]), 1000, 'h');
        final next = [
          root,
          {...header, 'bg': '#000000ff'},
          {...title, 'tx': 'Orders'},
          {
            'id': 9,
            'k': 's',
            'x': 10,
            'y': 10,
            'w': 5,
            'h': 5,
            'bg': '#ff0000ff',
          },
        ];
        final out = r.apply(snap(next), 2000, 'h');
        expect(out.full, isFalse);
        expect(out.events, hasLength(1));
        final data = out.events[0].data;
        expect(data['source'], IncrementalSource.mutation);
        expect(data['removes'], hasLength(1));
        expect(data['adds'], hasLength(1));
        expect(data['attributes'], hasLength(1));
        final texts = data['texts']! as List<Object?>;
        expect(texts, hasLength(1));
        expect((texts[0]! as Map<String, Object?>)['value'], 'Orders');
        final add =
            (data['adds']! as List<Object?>)[0]! as Map<String, Object?>;
        expect(add['parentId'], bodyId);
      },
    );

    test(
      'replays a mutation chain to the same DOM as a fresh full snapshot',
      () {
        final r = newRecorder();
        final steps = <List<Raw>>[
          [root, header, title, input, image],
          [
            root,
            header,
            {...title, 'tx': 'Orders (2)'},
            input,
          ],
          [
            root,
            {...header, 'bg': '#000000ff'},
            {...title, 'tx': 'Orders (2)'},
            {
              'id': 7,
              'k': 't',
              'x': 16,
              'y': 300,
              'w': 200,
              'h': 20,
              'tx': 'New row',
            },
            input,
            {
              'id': 8,
              'k': 'sw',
              'x': 300,
              'y': 300,
              'w': 50,
              'h': 30,
              'on': true,
            },
          ],
          [
            root,
            header,
            {'id': 10, 'k': 't', 'x': 1, 'y': 1, 'w': 10, 'h': 10},
            {...input, 'tx': '', 'ph': 'Search'},
          ],
        ];
        final events = <RRWebEvent>[];
        for (var i = 0; i < steps.length; i++) {
          events.addAll(r.apply(snap(steps[i]), 1000 + i * 1000, 'h').events);
        }
        expect(fullSnapshots(events), 1);
        writeChain(
          'mutation-chain',
          events,
          expected: fullOnly(steps.last),
          contains: ['Search'],
          divs: 4,
        );
      },
    );

    // rrweb builds an added node without its childNodes.
    test('replays the text of a view added after the full snapshot', () {
      final r = newRecorder();
      const Raw row = {
        'id': 12,
        'k': 't',
        'x': 16,
        'y': 300,
        'w': 200,
        'h': 20,
        'tx': 'New row',
      };
      final events = [
        ...r.apply(snap([root, header, title]), 1000, 'h').events,
        ...r.apply(snap([root, header, row, title]), 2000, 'h').events,
      ];
      writeChain(
        'added-text',
        events,
        expected: fullOnly([root, header, row, title]),
        contains: ['New row'],
      );
    });

    test(
      'sends a moved picture as a small change of its view, and a new picture once',
      () {
        final r = newRecorder();
        final png1 = 'data:image/png;base64,${'A' * 4000}';
        final png2 = 'data:image/png;base64,${'B' * 4000}';
        final Raw icon = {
          'id': 30,
          'k': 'v',
          'x': 10,
          'y': 400,
          'w': 24,
          'h': 24,
          'img': png1,
        };
        final steps = <List<Raw>>[
          [root, header, icon],
          // Moved: only the view's position changes.
          [
            root,
            header,
            {...icon, 'y': 380},
          ],
          // A new picture in the same place.
          [
            root,
            header,
            {...icon, 'y': 380, 'img': png2},
          ],
          // No picture: the placeholder.
          [
            root,
            header,
            {...icon, 'y': 380}..remove('img'),
          ],
          // A picture again, and the view moved.
          [
            root,
            header,
            {...icon, 'y': 360, 'img': png1},
          ],
        ];
        final events = <RRWebEvent>[];
        final sizes = <int>[];
        for (var i = 0; i < steps.length; i++) {
          final out = r.apply(snap(steps[i]), 1000 + i * 1000, 'h').events;
          sizes.add(jsonEncode(json(out)).length);
          events.addAll(out);
          // Each step replays to the same DOM as a fresh full snapshot.
          writeChain(
            'picture-step-$i',
            List.of(events),
            expected: fullOnly(steps[i]),
          );
        }
        expect(fullSnapshots(events), 1);
        // The move does not carry the picture.
        expect(sizes[1], lessThan(500));
        expect(jsonEncode(events[3].toJson()), isNot(contains('AAAA')));
        // The new picture is sent once, as the style of the picture child.
        expect(sizes[2], greaterThan(4000));
        expect(sizes[2], lessThan(5000));
      },
    );

    test('spreads pictures over a budget across captures', () {
      final r = newRecorder();
      String big(String c) => 'data:image/png;base64,${c * 150000}';
      final nodes = <Raw>[
        root,
        {
          'id': 40,
          'k': 'v',
          'x': 0,
          'y': 0,
          'w': 100,
          'h': 100,
          'img': big('A'),
        },
        {
          'id': 41,
          'k': 'v',
          'x': 0,
          'y': 100,
          'w': 100,
          'h': 100,
          'img': big('B'),
        },
        {
          'id': 42,
          'k': 'v',
          'x': 0,
          'y': 200,
          'w': 100,
          'h': 100,
          'img': big('C'),
        },
      ];
      final events = <RRWebEvent>[];
      for (var i = 0; i < 3; i++) {
        final out = r.apply(snap(nodes), 1000 + i * 1000, 'h').events;
        // One picture per event: two would pass the budget.
        expect(jsonEncode(json(out)).length, lessThan(160000));
        expect(r.hasDeferredPictures, i < 2);
        events.addAll(out);
      }
      expect(r.apply(snap(nodes), 4000, 'h').events, isEmpty);
      // A fresh full snapshot would leave pictures for later too, so the
      // check is that all pictures arrived.
      writeChain(
        'picture-budget',
        events,
        contains: ['AAAA', 'BBBB', 'CCCC'],
        counts: {'background-image': 3},
      );
    });

    // A walk that ran out of time returns the first views in draw order
    // only.
    test('keeps the views a truncated walk did not reach', () {
      final r = newRecorder();
      const Raw added = {
        'id': 11,
        'k': 't',
        'x': 16,
        'y': 70,
        'w': 100,
        'h': 20,
        'tx': 'Added',
      };
      final steps = [
        snap([root, header, title, input, image]),
        // Changed views at the start; the rest was not reached.
        snap([
          root,
          {...header, 'bg': '#000000ff'},
        ], truncated: true),
        // A new view before the views that were not reached.
        snap([root, header, added], truncated: true),
        // The walk reached the input: the title before it is gone. The
        // image after it was not reached.
        snap([
          root,
          header,
          added,
          {...input, 'x': 20},
        ], truncated: true),
      ];
      final events = <RRWebEvent>[];
      for (var i = 0; i < steps.length; i++) {
        events.addAll(r.apply(steps[i], 1000 + i * 1000, 'h').events);
      }
      expect(fullSnapshots(events), 1);
      final removes = [
        for (final e in events)
          if (e.type == EventType.incrementalSnapshot)
            (e.data['removes']! as List<Object?>).length,
      ];
      // Only the title is removed, by the last snapshot.
      expect(removes, [0, 0, 1]);
      writeChain(
        'truncated',
        events,
        expected: fullOnly([
          root,
          header,
          added,
          {...input, 'x': 20},
          image,
        ]),
      );
      // A full walk removes what it does not find.
      final out = r.apply(snap([root, header]), 5000, 'h');
      expect(out.events[0].data['removes'], hasLength(3));
    });

    test(
      'takes a new full snapshot when the screen is resized or reordered',
      () {
        final r = newRecorder();
        r.apply(snap([root, header, title]), 1000, 'h');
        final resized = r.apply(
          snap([root, header, title], width: 800, height: 400),
          2000,
          'h',
        );
        expect(resized.full, isTrue);
        expect(
          resized.events[0].data['source'],
          IncrementalSource.viewportResize,
        );
        final reordered = r.apply(
          snap([root, title, header], width: 800, height: 400),
          3000,
          'h',
        );
        expect(reordered.full, isTrue);
      },
    );

    test('a reset makes the next snapshot a full one', () {
      final r = newRecorder();
      r.apply(snap([root, header]), 1000, 'h');
      expect(r.initialized, isTrue);
      r.reset();
      expect(r.initialized, isFalse);
      expect(r.apply(snap([root, header]), 2000, 'h').full, isTrue);
    });

    test('a forced full snapshot has new rrweb ids for every view', () {
      final r = newRecorder();
      final first = r.apply(snap([root, header]), 1000, 'h');
      final again = r.apply(snap([root, header]), 2000, 'h', true);
      expect(again.full, isTrue);
      writeChain('forced-full', [
        ...first.events,
        ...again.events,
      ], expected: fullOnly([root, header]));
    });
  });

  group('privacy', () {
    PrivacyOptions opts(TextAndInputPrivacy level) =>
        PrivacyOptions(textAndInputPrivacy: level);

    test('masks input values by default and text only under mask-all', () {
      expect(
        visibleText(wf(input), opts(TextAndInputPrivacy.maskAllInputs)),
        '***',
      );
      expect(
        visibleText(wf(title), opts(TextAndInputPrivacy.maskAllInputs)),
        'Inbox',
      );
      expect(
        visibleText(wf(title), opts(TextAndInputPrivacy.maskAll)),
        'xxxxx',
      );
      expect(
        visibleText(wf(input), opts(TextAndInputPrivacy.maskSensitiveInputs)),
        'secret note',
      );
    });

    test('always masks sensitive inputs', () {
      expect(
        visibleText(
          wf({...input, 'sen': true}),
          opts(TextAndInputPrivacy.maskSensitiveInputs),
        ),
        '***',
      );
      expect(
        visibleText(
          wf({...input, 'sen': true, 'pv': 'allow'}),
          opts(TextAndInputPrivacy.maskSensitiveInputs),
        ),
        '***',
      );
    });

    test('honours OodlePrivacy overrides', () {
      expect(
        visibleText(
          wf({...title, 'pv': 'allow'}),
          opts(TextAndInputPrivacy.maskAll),
        ),
        'Inbox',
      );
      expect(
        visibleText(
          wf({...title, 'pv': 'mask'}),
          opts(TextAndInputPrivacy.maskSensitiveInputs),
        ),
        'xxxxx',
      );
      expect(
        visibleText(
          wf({...input, 'pv': 'allow'}),
          opts(TextAndInputPrivacy.maskAllInputs),
        ),
        'secret note',
      );
    });

    test(
      'masks a hint under mask-all, and shows placeholders of hidden views',
      () {
        final empty = wf({...input, 'tx': '', 'ph': 'Search'});
        expect(visibleText(empty, opts(TextAndInputPrivacy.maskAll)), 'xxxxxx');
        expect(
          visibleText(empty, opts(TextAndInputPrivacy.maskAllInputs)),
          'Search',
        );
        expect(
          visibleText(
            wf({...image, 'k': 'h'}),
            opts(TextAndInputPrivacy.maskAll),
          ),
          'Hidden',
        );
        expect(
          visibleText(
            wf({...image, 'k': 'wv'}),
            opts(TextAndInputPrivacy.maskAll),
          ),
          'Web view',
        );
      },
    );

    test('never puts masked text into the events', () {
      final r = newRecorder(
        const PrivacyOptions(textAndInputPrivacy: TextAndInputPrivacy.maskAll),
      );
      final out = jsonEncode(
        json(r.apply(snap([root, title, input]), 1, 'h').events),
      );
      expect(out, isNot(contains('Inbox')));
      expect(out, isNot(contains('secret')));
      writeChain(
        'mask-all',
        r.apply(snap([root, title, input]), 1, 'h', true).events,
        contains: ['xxxxx', '***'],
        notContains: ['Inbox', 'secret'],
      );
    });

    test('private areas are hidden views and mask areas', () {
      final s = WireframeSnapshot(
        width: w0,
        height: h0,
        nodes: [
          wf(root),
          wf({
            ...image,
            'k': 'h',
            'c': [10, 0, 0, 5],
          }),
        ],
        masks: [
          [1, 2, 3, 4],
        ],
      );
      expect(privateAreas(s), [
        [21, 210, 95, 90],
        [1, 2, 3, 4],
      ]);
    });
  });

  group('styleFor', () {
    const Raw base = {'id': 1, 'x': 0, 'y': 0, 'w': 40, 'h': 20};

    test(
      'draws the device lines of a text without wrapping or clipping them',
      () {
        final style = styleFor(
          wf({
            ...base,
            'k': 't',
            'tx': 'Office',
            'ln': true,
            'lh': 21,
            'ls': -0.8,
            'fw': 600,
          }),
        );
        expect(style, contains('white-space:pre'));
        expect(style, contains('overflow:visible'));
        expect(style, contains('line-height:21px'));
        expect(style, contains('letter-spacing:-0.8px'));
        expect(style, contains('font-weight:600'));
        expect(style, isNot(contains('pre-wrap')));
      },
    );

    test(
      'wraps a text without device lines when its box holds more than one line',
      () {
        final style = styleFor(
          wf({...base, 'h': 40, 'k': 't', 'tx': 'Office hours and notes'}),
        );
        expect(style, contains('white-space:pre-wrap'));
        expect(style, contains('overflow:hidden'));
        expect(style, contains('line-height:1.2'));
      },
    );

    test(
      'draws a one-line text without device lines on one line, unclipped',
      () {
        // A header title: its box is as wide as the device's font drew it,
        // and the browser's font is wider. Wrapped, its last word went to a
        // second line below the box.
        final Raw t = {
          ...base,
          'w': 61,
          'h': 19.3,
          'k': 't',
          'tx': 'My shift',
          'fs': 16,
          'fw': 600,
        };
        final style = styleFor(wf(t));
        expect(style, contains('white-space:pre'));
        expect(style, contains('overflow:visible'));
        expect(style, isNot(contains('pre-wrap')));
        // A text with a line break of its own keeps its lines.
        expect(styleFor(wf({...t, 'tx': 'My\nshift'})), contains('pre-wrap'));
      },
    );

    test(
      'draws the picture of a vector drawing in a child, and only a PNG data URL',
      () {
        const png = 'data:image/png;base64,iVBORw0KGgo=';
        // The picture is not in the view's own style: a move would send it
        // again.
        expect(
          styleFor(wf({...base, 'k': 'v', 'img': png})),
          isNot(contains('background')),
        );
        expect(
          styleFor(wf({...base, 'k': 'v', 'img': 'https://example.com/x.png'})),
          contains('background-color:rgba(127,127,127,0.25)'),
        );
        expect(
          styleFor(wf({...base, 'k': 'v'})),
          contains('background-color:rgba(127,127,127,0.25)'),
        );
        writeChain(
          'picture-child',
          fullOnly([
            root,
            {...base, 'id': 20, 'k': 'v', 'img': png},
            {...base, 'id': 21, 'k': 'v', 'img': 'https://example.com/x.png'},
          ]),
          counts: {'background-image': 1, 'url($png)': 1},
        );
      },
    );

    // The Oodle player reads the style strings of both SDKs. Numbers are
    // written as JavaScript writes them.
    test('writes numbers as the React Native SDK does', () {
      expect(
        styleFor(wf(title)),
        'position:absolute;left:16px;top:16px;width:200px;height:24px;'
        'box-sizing:border-box;margin:0;color:#ffffffff;font-size:18px;'
        'font-weight:700;font-family:-apple-system,BlinkMacSystemFont,'
        "'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif;"
        'text-align:left;line-height:1.2;white-space:pre;overflow:visible',
      );
      expect(
        styleFor(
          wf({
            ...base,
            'k': 's',
            'x': 0.25,
            'y': -0.25,
            'o': 0.505,
            'r': 4,
            'c': [1, 0, 0, 2.45],
          }),
        ),
        'position:absolute;left:0.3px;top:-0.2px;width:40px;height:20px;'
        'box-sizing:border-box;margin:0;opacity:0.51;border-radius:4px;'
        'clip-path:inset(1px 0px 0px 2.5px)',
      );
      expect(jsNumber(-0.0), '0');
      expect(jsNumber(12.0), '12');
      expect(jsNumber(0.1 + 0.2), '0.30000000000000004');
      expect(bodyStyle(390, 844.5), contains('width:390px;height:844.5px'));
    });
  });
}
