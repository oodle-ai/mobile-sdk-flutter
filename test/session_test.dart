import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/context.dart';
import 'package:oodle_rum_flutter/src/core/native.dart';
import 'package:oodle_rum_flutter/src/core/session.dart';
import 'package:oodle_rum_flutter/src/core/storage.dart';

import 'support/fake_core.dart';

late FakeTime time;
late Directory dir;

void main() {
  setUp(() {
    time = FakeTime()..install();
    dir = useTempStorage();
    native = FakeNative();
    resetSessionState();
    resetContext();
    setConfig(
      resolveConfig(
        const OodleRumConfig(
          instanceId: 'inst',
          apiKey: 'key',
          endpoint: 'https://c.oodle.ai',
          service: 'app',
        ),
      ).config,
    );
  });

  tearDown(() async {
    await storageIdle();
    resetSessionState();
    setConfig(null);
    time.uninstall();
    removeTempStorage(dir);
  });

  // As other mobile RUM SDKs: each launch is a session of its own, so
  // the crashes of several runs are not one session.
  test('starts a new session at the first activity of a launch', () {
    storage.setJson('session', {
      'id': 'last-run',
      'createdAt': time.now - 60000,
      'lastActivity': time.now - 1000,
      'sampled': true,
    });
    expect(peekSession()?.id, 'last-run');
    expect(isSessionExpired(), isTrue);
    // Background work does not start it.
    expect(getSession(false).id, 'last-run');
    final renewed = <String?>[];
    onSessionRenew((previous, next) => renewed.add(previous?.id));
    final s = getSession(true);
    expect(s.id, isNot('last-run'));
    expect(s.previousId, 'last-run');
    expect(renewed, ['last-run']);
    expect(isSessionExpired(), isFalse);
  });

  test(
    'starts no session when the context is saved on a first launch',
    () async {
      saveLastContext();
      expect(peekSession(), isNull);
      await storageIdle();
      expect(loadLastContext()!.sessionId, '');
    },
  );

  test('starts a session on a first launch, and keeps it while the app is '
      'used', () async {
    final s = getSession(true);
    await time.advance(10 * 60000);
    expect(getSession(true).id, s.id);
    // Fifteen minutes with background work only end it.
    await time.advance(16 * 60000);
    expect(getSession(false).id, s.id);
    expect(isSessionExpired(), isTrue);
    expect(getSession(true).id, isNot(s.id));
  });

  test('ends a session after four hours, also with activity', () async {
    final s = getSession(true);
    for (var i = 0; i < 25; i++) {
      await time.advance(10 * 60000);
      getSession(true);
    }
    expect(getSession(true).id, isNot(s.id));
  });

  test('starts a new session after stopSession', () {
    final s = getSession(true);
    stopSession();
    expect(isSessionExpired(), isTrue);
    expect(getSessionId(), '');
    final next = getSession(true);
    expect(next.id, isNot(s.id));
    expect(next.previousId, s.id);
  });

  test('claims the session start once', () {
    final s = getSession(true);
    expect(claimSessionStart('other'), isFalse);
    expect(claimSessionStart(s.id), isTrue);
    expect(claimSessionStart(s.id), isFalse);
  });

  test(
    'never gives a replay segment index twice, also after a reload',
    () async {
      getSession(true);
      expect(nextReplaySegmentIndex(), 0);
      expect(nextReplaySegmentIndex(), 1);
      await storageIdle();
      final stored = storage.getJson('session')! as Map<String, Object?>;
      expect(stored['replaySegmentSeq'], 2);
    },
  );

  test('samples sessions and replay by the rates', () {
    setSampleRates(0, 100);
    final s = getSession(true);
    expect(s.sampled, isFalse);
    expect(s.replaySampled, isFalse);
    expect(isSessionSampled(), isFalse);
    stopSession();
    setSampleRates(100, 0);
    final t = getSession(true);
    expect(t.sampled, isTrue);
    expect(t.replaySampled, isFalse);
  });

  test('writes the counts after a short delay, and at once on the way to '
      'the background', () async {
    getSession(true);
    await time.advance(2000);
    await storageIdle();
    incrementSessionCount('view');
    incrementSessionCount('error');
    incrementSessionCount('action');
    flushSession();
    final stored = storage.getJson('session')! as Map<String, Object?>;
    expect(stored['viewCount'], 1);
    expect(stored['errorCount'], 1);
    expect(stored['actionCount'], 1);
  });

  test('reads a damaged session file as no session', () {
    storage.set('session', '{not json');
    expect(peekSession(), isNull);
    resetSessionState();
    storage.setJson('session', {'id': 5});
    expect(peekSession(), isNull);
  });
}
