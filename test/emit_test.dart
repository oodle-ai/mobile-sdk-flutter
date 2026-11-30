import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/consent.dart';
import 'package:oodle_rum_flutter/src/core/session.dart';
import 'package:oodle_rum_flutter/src/core/telemetry.dart';
import 'package:oodle_rum_flutter/src/core/transport.dart';
import 'package:oodle_rum_flutter/src/events/emit.dart';

import 'support/rum_harness.dart';

late RumHarness h;

void useConfig({BeforeSend? beforeSend, num sessionSampleRate = 100}) {
  final config = resolveConfig(
    OodleRumConfig(
      instanceId: 'inst',
      apiKey: 'key',
      endpoint: 'https://c.oodle.ai',
      service: 'app',
      beforeSend: beforeSend,
      sessionSampleRate: sessionSampleRate,
    ),
  ).config!;
  setConfig(config);
  setSampleRates(config.sessionSampleRate, 100);
}

void main() {
  setUp(() async {
    h = await startRum(init: false);
  });
  tearDown(() => h.dispose());

  test('marks the next event as the session start when beforeSend drops '
      'the first', () async {
    var dropFirst = true;
    useConfig(
      beforeSend: (e) {
        if (dropFirst) {
          dropFirst = false;
          return null;
        }
        return e;
      },
    );
    getSession(true);
    emit({'event_type': 'action', 'action_name': 'dropped'});
    emit({'event_type': 'action', 'action_name': 'kept'});
    emit({'event_type': 'action', 'action_name': 'later'});
    flush();
    await h.time.advance(0);
    final items = h.events();
    expect(items.map((e) => e['action_name']), ['kept', 'later']);
    expect(items[0]['session_is_new'], 1);
    expect(items[1].containsKey('session_is_new'), isFalse);
  });

  test('keeps the identity fields that beforeSend changes', () async {
    useConfig(
      beforeSend: (e) => {
        ...e,
        'session_id': 'x',
        'view_id': 'y',
        'action_name': 'renamed',
      },
    );
    emit({'event_type': 'action', 'action_name': 'tap'});
    flush();
    await h.time.advance(0);
    final e = h.events().single;
    expect(e['session_id'], getSessionId());
    expect(e['view_id'], '');
    expect(e['action_name'], 'renamed');
    expect(e['log_record_uid'], isA<String>());
  });

  test('drops an event whose beforeSend throws', () async {
    useConfig(beforeSend: (e) => throw StateError('app bug'));
    emit({'event_type': 'action', 'action_name': 'tap'});
    flush();
    await h.time.advance(0);
    expect(h.collector.sent, isEmpty);
  });

  test('rate limits a storm of errors, but never a crash', () async {
    useConfig();
    for (var i = 0; i < 250; i++) {
      emit({'event_type': 'error', 'n': i});
    }
    emit({'event_type': 'error', 'error_is_crash': 1});
    flush();
    await h.time.runAll();
    final errors = h.events('error');
    expect(errors.where((e) => e['error_is_crash'] != 1), hasLength(200));
    expect(errors.where((e) => e['error_is_crash'] == 1), hasLength(1));
    expect(takeTelemetry()!['events_rate_limited'], 50);
  });

  test('starts no session for background work, and drops its event', () {
    useConfig();
    emit({'event_type': 'long_task'}, activity: false);
    expect(peekSession(), isNull);
    expect(pendingCounts().queues['events'] ?? 0, 0);
  });

  test('records nothing in a session that is not sampled', () {
    useConfig(sessionSampleRate: 0);
    emit({'event_type': 'action'});
    expect(pendingCounts().queues['events'] ?? 0, 0);
  });

  test('records nothing when consent is not granted', () {
    useConfig();
    setConsentState(TrackingConsent.notGranted);
    expect(canRecord(), isFalse);
    emit({'event_type': 'action'});
    emitRaw({'event_type': 'error', 'session_id': 'old'});
    expect(pendingCounts().queues['events'] ?? 0, 0);
  });

  test('collapses unsent updates of a view and keeps its flags', () async {
    useConfig();
    final s = getSession(true);
    final owner = ViewOwner(sessionId: s.id, sampled: true, closing: false);
    emitViewUpdate({
      'event_type': 'view',
      'view_id': 'v1',
      'view_update_seq': 1,
    }, owner);
    emitViewUpdate({
      'event_type': 'view',
      'view_id': 'v1',
      'view_update_seq': 2,
    }, owner);
    flush();
    await h.time.advance(0);
    final v = h.events('view').single;
    expect(v['view_update_seq'], 2);
    expect(v['view_is_new'], 1);
    expect(v['session_is_new'], 1);
  });

  test('sends only the closing update of a view of an ended session', () {
    useConfig();
    final s = getSession(true);
    stopSession();
    emitViewUpdate({
      'event_type': 'view',
      'view_id': 'v1',
      'view_update_seq': 3,
    }, ViewOwner(sessionId: s.id, sampled: true, closing: false));
    expect(pendingCounts().queues['events'] ?? 0, 0);
    emitViewUpdate({
      'event_type': 'view',
      'view_id': 'v1',
      'view_update_seq': 4,
    }, ViewOwner(sessionId: s.id, sampled: true, closing: true));
    expect(pendingCounts().queues['events'], 1);
    // The closing update is not activity: the session stays ended.
    expect(isSessionExpired(), isTrue);
  });

  test('gives attributes as one JSON string', () {
    expect(attributesJson(null), '');
    expect(attributesJson({}), '');
    expect(
      attributesJson({'a': 1, 'b': DateTime.utc(2026)}),
      '{"a":1,"b":"2026-01-01 00:00:00.000Z"}',
    );
  });
}
