// The replay recorder: when it records, its segments, and touches. The
// rest of the SDK is replaced by a fake host (`replayHost`).
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/clock.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/privacy.dart';
import 'package:oodle_flutter/src/core/session.dart';
import 'package:oodle_flutter/src/replay/recorder.dart';
import 'package:oodle_flutter/src/replay/rrweb.dart';
import 'package:oodle_flutter/src/widgets/oodle_privacy.dart';
import 'package:oodle_flutter/src/widgets/oodle_rum_app.dart';

const rootKey = Key('replay-root');

ResolvedConfig makeConfig({
  bool enabled = true,
  TouchPrivacy touchPrivacy = TouchPrivacy.show,
  bool startImmediately = true,
}) => resolveConfig(
  OodleRumConfig(
    instanceId: 'inst',
    apiKey: 'key',
    endpoint: 'https://inst-rum.collector.oodle.ai',
    service: 'demo',
    sessionReplay: SessionReplayConfig(
      enabled: enabled,
      sampleRate: 100,
      textAndInputPrivacy: TextAndInputPrivacy.maskSensitiveInputs,
      touchPrivacy: touchPrivacy,
      startRecordingImmediately: startImmediately,
    ),
  ),
).config!;

SessionData makeSession(String id, {bool replaySampled = true}) => SessionData(
  id: id,
  startMs: 0,
  lastActivityMs: 0,
  sampled: true,
  replaySampled: replaySampled,
);

class FakeHost extends ReplayHost {
  FakeHost();

  ResolvedConfig? cfg = makeConfig();
  TrackingConsent granted = TrackingConsent.granted;
  SessionData? session = makeSession('s1');
  bool expired = false;
  final List<Map<String, Object?>> queued = [];

  @override
  ResolvedConfig? config() => cfg;
  @override
  TrackingConsent trackingConsent() => granted;
  @override
  SessionData? peekSession() => session;
  @override
  bool isSessionExpired() => expired;
  @override
  String sessionId() => session!.id;
  @override
  int nextSegmentIndex() => session!.replaySegmentSeq++;
  @override
  void enqueue(Map<String, Object?> item, int bytes) => queued.add(item);
  @override
  int jsonBytes(Object? value) => jsonEncode(value).length;
  @override
  String href() => 'app://demo/Home';

  /// The events of all queued segments, in order.
  List<Map<String, Object?>> get events => [
    for (final s in queued)
      for (final e in s['events']! as List<Object?>) e! as Map<String, Object?>,
  ];
}

late FakeHost host;
int now = 1000000;

Future<void> pumpScreen(WidgetTester tester, Widget body) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyedSubtree(
      key: rootKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(body: body),
      ),
    ),
  );
  // The first frame schedules one more. A capture waits for a frame that
  // is due, so the tests let it pass and capture at once.
  await tester.pump();
  setReplayRoot(tester.element(find.byKey(rootKey)));
}

List<int> types(List<Map<String, Object?>> events) => [
  for (final e in events) e['type']! as int,
];

Map<String, Object?> dataOf(Map<String, Object?> e) =>
    e['data']! as Map<String, Object?>;

void main() {
  late int Function() realNow;

  setUp(() {
    resetReplay();
    host = FakeHost();
    replayHost = host;
    // The slices of a walk and the diff after it run at once.
    replayLater = (fn) => fn();
    realNow = nowMs;
    now = 1000000;
    nowMs = () => now;
  });

  tearDown(() {
    resetReplay();
    nowMs = realNow;
  });

  test('records only when replay is on, consent is granted and the session '
      'is sampled for replay', () {
    initReplay();
    expect(isRecording(), isTrue);
    stopRecording();
    expect(isRecording(), isFalse);
    startRecording();
    expect(isRecording(), isTrue);

    host.granted = TrackingConsent.pending;
    syncRecording();
    expect(isRecording(), isFalse);
    host.granted = TrackingConsent.granted;
    host.session = makeSession('s2', replaySampled: false);
    syncRecording();
    expect(isRecording(), isFalse);
    host.session = makeSession('s3');
    syncRecording();
    expect(isRecording(), isTrue);

    resetReplay();
    replayHost = host;
    host.cfg = makeConfig(enabled: false);
    initReplay();
    expect(isRecording(), isFalse);

    resetReplay();
    replayHost = host;
    host.cfg = makeConfig(startImmediately: false);
    initReplay();
    expect(isRecording(), isFalse);
    startRecording();
    expect(isRecording(), isTrue);
  });

  testWidgets('sends a full snapshot first, then only changes', (tester) async {
    await pumpScreen(tester, const Center(child: Text('Hello')));
    initReplay();
    expect(replayIdForEvents(), '');
    flushReplay();
    expect(host.queued, hasLength(1));
    final segment = host.queued.single;
    expect(segment['session_id'], 's1');
    expect(segment['segment_index'], 0);
    expect(types(host.events), [EventType.meta, EventType.fullSnapshot]);
    expect(dataOf(host.events.first)['href'], 'app://demo/Home');
    // Events get `replay_id` once part of the replay is queued.
    expect(replayIdForEvents(), 's1');

    // Nothing was drawn: the loop skips the walk.
    captureNow();
    flushReplay();
    expect(host.queued, hasLength(1));

    await pumpScreen(tester, const Center(child: Text('World')));
    captureNow();
    flushReplay();
    expect(host.queued, hasLength(2));
    expect(host.queued.last['segment_index'], 1);
    final mutation = host.events.last;
    expect(mutation['type'], EventType.incrementalSnapshot);
    expect(dataOf(mutation)['source'], IncrementalSource.mutation);
    expect(jsonEncode(mutation), contains('World'));
  });

  testWidgets('a view change asks for a full snapshot', (tester) async {
    await pumpScreen(tester, const Text('A'));
    initReplay();
    onViewChanged();
    await pumpScreen(tester, const Text('B'));
    captureNow();
    flushReplay();
    expect(
      types(host.events).where((t) => t == EventType.fullSnapshot),
      hasLength(2),
    );
  });

  testWidgets('records touches and taps', (tester) async {
    await pumpScreen(tester, const Text('Touch'));
    initReplay();
    recordTouchStart(10, 20);
    now += 10;
    recordTouchMove(15, 20);
    // Moves are kept at most every touchMoveThrottleMs.
    now += 10;
    recordTouchMove(16, 20);
    now += touchMoveThrottleMs;
    recordTouchMove(18, 20);
    recordTouchEnd(18, 20, tap: true);
    flushReplay();
    final touches = host.events.skip(2).toList();
    expect(types(touches), everyElement(EventType.incrementalSnapshot));
    expect(
      [for (final e in touches) (dataOf(e)['source'], dataOf(e)['type'])],
      [
        (IncrementalSource.mouseInteraction, MouseInteraction.touchStart),
        (IncrementalSource.touchMove, null),
        (IncrementalSource.touchMove, null),
        (IncrementalSource.mouseInteraction, MouseInteraction.touchEnd),
        (IncrementalSource.mouseInteraction, MouseInteraction.click),
      ],
    );
    expect(dataOf(touches.first), {
      'source': IncrementalSource.mouseInteraction,
      'type': MouseInteraction.touchStart,
      'id': bodyId,
      'x': 10.0,
      'y': 20.0,
    });
    expect(dataOf(touches[1])['positions'], [
      {'x': 15.0, 'y': 20.0, 'id': bodyId, 'timeOffset': 0},
    ]);
    // A drag is not a tap.
    recordTouchStart(10, 20);
    recordTouchEnd(100, 20, tap: false);
    flushReplay();
    expect(
      host.events.where(
        (e) =>
            dataOf(e)['source'] == IncrementalSource.mouseInteraction &&
            dataOf(e)['type'] == MouseInteraction.click,
      ),
      hasLength(1),
    );

    final file = File('build/rrweb/recorder-touches.json');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(
      jsonEncode({
        'events': host.events,
        'contains': ['Touch'],
      }),
    );
  });

  testWidgets('does not record touches on private areas', (tester) async {
    await pumpScreen(
      tester,
      const Align(
        alignment: Alignment.topLeft,
        child: OodlePrivacy(
          level: PrivacyLevel.hidden,
          child: SizedBox(width: 100, height: 100),
        ),
      ),
    );
    initReplay();
    expect(isOverPrivateArea(50, 50), isTrue);
    expect(isOverPrivateArea(150, 150), isFalse);
    recordTouchStart(50, 50);
    recordTouchEnd(50, 50, tap: true);
    recordTouchStart(150, 150);
    recordTouchEnd(150, 150, tap: true);
    flushReplay();
    final touches = host.events.skip(2).toList();
    expect(touches, hasLength(3));
    expect(touches.every((e) => dataOf(e)['x'] == 150.0), isTrue);
  });

  testWidgets('touch privacy hide records no touches', (tester) async {
    host.cfg = makeConfig(touchPrivacy: TouchPrivacy.hide);
    await pumpScreen(tester, const Text('x'));
    initReplay();
    recordTouchStart(10, 10);
    recordTouchEnd(10, 10, tap: true);
    flushReplay();
    expect(types(host.events), [EventType.meta, EventType.fullSnapshot]);
  });

  testWidgets('flushes a segment when it is full', (tester) async {
    await pumpScreen(tester, const Text('x'));
    initReplay();
    // Two events for the snapshot, then three per tap.
    for (var i = 0; i < 66; i++) {
      recordTouchStart(1, 1);
      recordTouchEnd(1, 1, tap: true);
    }
    expect(host.queued, hasLength(1));
    expect(
      (host.queued.single['events']! as List<Object?>).length,
      segmentMaxEvents,
    );
    recordTouchStart(1, 1);
    flushReplay();
    expect(host.queued, hasLength(2));
    expect(host.queued.last['segment_index'], 1);
  });

  testWidgets('a dropped segment makes the next capture a full snapshot', (
    tester,
  ) async {
    await pumpScreen(tester, const Text('x'));
    initReplay();
    onSegmentDropped();
    await tester.pump();
    captureNow();
    flushReplay();
    expect(
      types(host.events).where((t) => t == EventType.fullSnapshot),
      hasLength(2),
    );
  });

  testWidgets('the end of a session flushes with its own segment counter', (
    tester,
  ) async {
    await pumpScreen(tester, const Text('x'));
    initReplay();
    final old = host.session!..replaySegmentSeq = 3;
    host.session = makeSession('s2');
    onReplaySessionRenew(old);
    expect(host.queued.first['session_id'], 's1');
    expect(host.queued.first['segment_index'], 3);
    expect(old.replaySegmentSeq, 4);
    // The new session starts with a full snapshot of its own.
    expect(isRecording(), isTrue);
    flushReplay();
    expect(host.queued.last['session_id'], 's2');
    expect(host.queued.last['segment_index'], 0);
    expect(types(host.queued.last['events']! as List<Map<String, Object?>>), [
      EventType.meta,
      EventType.fullSnapshot,
    ]);
  });

  testWidgets('drops what was recorded when consent is withdrawn', (
    tester,
  ) async {
    await pumpScreen(tester, const Text('x'));
    initReplay();
    host.granted = TrackingConsent.notGranted;
    syncRecording();
    expect(isRecording(), isFalse);
    expect(host.queued, isEmpty);
  });

  testWidgets('an expired session records nothing', (tester) async {
    await pumpScreen(tester, const Text('x'));
    host.expired = true;
    initReplay();
    recordTouchStart(1, 1);
    flushReplay();
    expect(host.queued, isEmpty);
  });

  testWidgets('stops in the background, and starts with a full snapshot', (
    tester,
  ) async {
    await pumpScreen(tester, const Text('x'));
    initReplay();
    onReplayBackground();
    expect(isRecording(), isFalse);
    expect(host.queued, hasLength(1));
    onReplayForeground();
    expect(isRecording(), isTrue);
    flushReplay();
    expect(types(host.events), [
      EventType.meta,
      EventType.fullSnapshot,
      EventType.meta,
      EventType.fullSnapshot,
    ]);
  });

  testWidgets('the diff runs in a later turn, and a stop drops it', (
    tester,
  ) async {
    final later = <void Function()>[];
    replayLater = later.add;
    // A slice ends after `walkSliceMs` of real time, so a slow machine can
    // need more than one slice for this walk. Run each turn until no turn
    // is left.
    void runLater() {
      while (later.isNotEmpty) {
        later.removeAt(0)();
      }
    }

    await pumpScreen(tester, const Text('Sliced'));
    initReplay();
    // The walk waits for a later turn: for its next slice or for the diff.
    flushReplay();
    expect(host.queued, isEmpty);
    expect(later, hasLength(1));
    // A capture while one runs does not start a second walk.
    captureNow();
    expect(later, hasLength(1));
    runLater();
    flushReplay();
    expect(types(host.events), [EventType.meta, EventType.fullSnapshot]);
    expect(jsonEncode(host.events), contains('Sliced'));

    await pumpScreen(tester, const Text('Gone'));
    captureNow();
    expect(later, hasLength(1));
    // The app goes to the background before the diff: it sends nothing.
    onReplayBackground();
    runLater();
    flushReplay();
    expect(jsonEncode(host.events), isNot(contains('Gone')));
  });

  // A new widget type above OodleRumApp mounts a new OodleRumApp before
  // the old one goes. The old one must not clear the new root.
  testWidgets('replay goes on when the widget above OodleRumApp changes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    Widget appWith(String text) => OodleRumApp(
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(body: Text(text)),
      ),
    );
    await tester.pumpWidget(
      Padding(padding: EdgeInsets.zero, child: appWith('Before')),
    );
    await tester.pump();
    initReplay();
    flushReplay();
    expect(jsonEncode(host.events), contains('Before'));

    await tester.pumpWidget(Align(child: appWith('After')));
    await tester.pump();
    captureNow();
    flushReplay();
    expect(jsonEncode(host.events), contains('After'));
  });

  test('the href is the view URL, or the app before the first view', () {
    setConfig(makeConfig());
    addTearDown(() => setConfig(null));
    expect(const ReplayHost().href(), 'app://demo');
  });
}
