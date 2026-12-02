import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/native.dart';
import 'package:oodle_flutter/src/core/storage.dart';
import 'package:oodle_flutter/src/core/transport.dart';
import 'package:oodle_flutter/src/events/lifecycle.dart';
import 'package:oodle_flutter/src/events/vitals.dart' as vitals;
import 'package:oodle_flutter/src/rum.dart';

import 'support/fake_core.dart';
import 'support/rum_harness.dart';

late RumHarness h;

List<Map<String, Object?>> viewsOf(String name) => [
  for (final v in h.events('view'))
    if (v['app_screen_name'] == name) v,
];

List<Object?> visibility() =>
    h.events('visibility').map((e) => e['android_app_state']).toList();

void main() {
  setUp(() async {
    h = await startRum();
  });
  tearDown(() => h.dispose());

  test('writes an ANR that is drained on the way to the background to the '
      'outbox', () async {
    h.collector.status = 0; // Offline: bodies stay in the outbox.
    OodleRum.startView('a', name: 'A');
    await h.settle();
    h.native.pendingEvents = [
      const NativeEvent(
        type: 'anr',
        timestamp: 1767225600000,
        durationMs: 6000,
      ),
    ];
    onAppLifecycleState(AppLifecycleState.paused);
    // The drain answers after the outbox write of the way out. The OS can
    // end the app before the 5 s write of the queue.
    await settleAsync();
    await storageIdle();
    final outbox = File('${h.dir.path}/outbox').readAsStringSync();
    expect(outbox, contains('Application Not Responding'));
  });

  test('gives a view that the app left no vitals of the time away', () async {
    vitals.startVitalsForTest();
    OodleRum.startView('a', name: 'A');
    await h.time.advance(100);
    for (var i = 0; i < 60; i++) {
      vitals.addFrame(16667);
    }
    await h.time.advance(1000);
    onAppLifecycleState(AppLifecycleState.paused);
    // Long enough for the session to end while the app is away.
    await h.time.advance(16 * 60000);
    onAppLifecycleState(AppLifecycleState.resumed);
    await h.settle();
    final closing = viewsOf('A').singleWhere((v) => v['view_is_active'] == 0);
    expect(closing['refresh_rate_avg'], greaterThan(50));
  });

  test('pairs background and foreground, and goes on with the same '
      'view', () async {
    OodleRum.startView('notif-key', name: 'Notifications');
    await h.settle();
    onAppLifecycleState(AppLifecycleState.paused);
    expect(isForeground(), isFalse);
    await h.time.advance(0);
    expect(visibility(), ['background']);
    // The update sent on the way out keeps the view open: a view closed
    // here and again later would count twice in the vitals.
    final out = viewsOf('Notifications').last;
    expect(out['view_is_active'], 1);
    await h.time.advance(60000);
    onAppLifecycleState(AppLifecycleState.resumed);
    await h.settle();
    expect(visibility(), ['background', 'foreground']);
    final notif = viewsOf('Notifications');
    expect(notif.map((v) => v['view_id']).toSet(), hasLength(1));
    final last = notif.last;
    expect(last['view_is_active'], 1);
    expect(last['view_start'], out['view_start']);
    expect(
      last['view_update_seq']! as int,
      greaterThan(out['view_update_seq']! as int),
    );
    // The time away is not time on the screen: the time spent goes on
    // from where it stopped.
    final outMs = out['view_time_spent_ms']! as int;
    expect(last['view_time_spent_ms']! as int, greaterThanOrEqualTo(outMs));
    expect(last['view_time_spent_ms']! as int, lessThan(outMs + 60000));
  });

  test('gives a view no time for each trip to the background', () async {
    OodleRum.startView('trips-key', name: 'Trips');
    await h.time.advance(1000);
    for (var i = 0; i < 2; i++) {
      onAppLifecycleState(AppLifecycleState.paused);
      await h.time.advance(60000);
      onAppLifecycleState(AppLifecycleState.resumed);
      await h.time.advance(1000);
    }
    // A new screen closes the view: 3 s on the screen, 2 min away.
    OodleRum.startView('next-key', name: 'Next');
    await h.settle();
    final closing = viewsOf(
      'Trips',
    ).singleWhere((v) => v['view_is_active'] == 0);
    expect(closing['view_time_spent_ms'], 3000);
  });

  test('closes a view that the app left with the time before it '
      'left', () async {
    OodleRum.startView('left-key', name: 'Left');
    await h.time.advance(2000);
    onAppLifecycleState(AppLifecycleState.paused);
    await h.time.advance(60000);
    // A screen that starts while the app is away closes the view.
    OodleRum.startView('next-key', name: 'Next');
    await h.settle();
    final closing = viewsOf(
      'Left',
    ).singleWhere((v) => v['view_is_active'] == 0);
    expect(closing['view_time_spent_ms'], 2000);
  });

  test('ignores inactive and hidden', () async {
    onAppLifecycleState(AppLifecycleState.inactive);
    onAppLifecycleState(AppLifecycleState.hidden);
    expect(isForeground(), isTrue);
  });

  // Away longer than the session timeout: the session ended, so the
  // return starts a new one, with a new view of the same screen.
  test('starts a new session and view after a long time in the '
      'background', () async {
    OodleRum.startView('away-key', name: 'Away');
    await h.settle();
    final before = OodleRum.getSessionId();
    final viewBefore = viewsOf('Away').last['view_id'];
    onAppLifecycleState(AppLifecycleState.paused);
    await h.time.advance(16 * 60000);
    h.collector.clear();
    onAppLifecycleState(AppLifecycleState.resumed);
    await h.settle();
    final after = OodleRum.getSessionId();
    expect(after, isNot(before));
    final away = viewsOf('Away').where((v) => v['session_id'] == after);
    expect(away, isNotEmpty);
    expect(away.first['view_id'], isNot(viewBefore));
    expect(
      h.events().firstWhere(
        (e) => e['session_id'] == after && e['session_is_new'] == 1,
      )['session_previous_id'],
      before,
    );
    // No foreground event in the new session: its hide was in the old one.
    expect(visibility(), isEmpty);
    // The view that the app left closes, in its own session.
    final closed = viewsOf('Away').where((v) => v['view_id'] == viewBefore);
    expect(closed.last['session_id'], before);
    expect(closed.last['view_is_active'], 0);
    // Its time stops where the app left it.
    expect(closed.last['view_time_spent_ms'], lessThan(16 * 60000));
  });

  test('writes the outbox, the session and the context at once on the way '
      'to the background', () async {
    OodleRum.startView('bg-key', name: 'BgWrite');
    await h.settle();
    // The collector does not answer before the app is ended.
    setPoster(
      (url, headers, body) => Future<PostResult>.delayed(
        const Duration(days: 1),
        () => const PostResult(status: 202),
      ),
    );
    for (final name in ['outbox', 'session', 'last_context']) {
      final f = File('${h.dir.path}/$name');
      if (f.existsSync()) f.deleteSync();
    }
    onAppLifecycleState(AppLifecycleState.paused);
    // No await: the files are on disk before any queued work runs.
    final box = File('${h.dir.path}/outbox').readAsStringSync();
    expect(box, contains(r'\"android_app_state\":\"background\"'));
    expect(File('${h.dir.path}/session').existsSync(), isTrue);
    expect(
      File('${h.dir.path}/last_context').readAsStringSync(),
      contains('BgWrite'),
    );
    resetTransport();
  });

  test('keeps the app running in the background until the sends end', () async {
    h.native.backgroundTaskId = 7;
    OodleRum.startView('a', name: 'A');
    onAppLifecycleState(AppLifecycleState.paused);
    await h.time.advance(0);
    expect(h.native.calls, contains('beginBackgroundTask'));
    expect(h.native.calls, contains('endBackgroundTask:7'));
  });

  test('ends the background task after 25 s when a send has no '
      'answer', () async {
    h.native.backgroundTaskId = 9;
    setPoster(
      (url, headers, body) => Future<PostResult>.delayed(
        const Duration(days: 1),
        () => const PostResult(status: 202),
      ),
    );
    OodleRum.startView('a', name: 'A');
    onAppLifecycleState(AppLifecycleState.paused);
    await h.time.advance(24000);
    expect(h.native.calls, isNot(contains('endBackgroundTask:9')));
    await h.time.advance(1000);
    expect(h.native.calls, contains('endBackgroundTask:9'));
    resetTransport();
  });

  test(
    'records nothing in the background when consent is not granted',
    () async {
      OodleRum.setTrackingConsent(TrackingConsent.notGranted);
      onAppLifecycleState(AppLifecycleState.paused);
      expect(isForeground(), isTrue);
    },
  );
}
