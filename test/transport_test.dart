import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/clock.dart';
import 'package:oodle_flutter/src/core/config.dart';
import 'package:oodle_flutter/src/core/internal.dart';
import 'package:oodle_flutter/src/core/otlp.dart';
import 'package:oodle_flutter/src/core/storage.dart';
import 'package:oodle_flutter/src/core/telemetry.dart';
import 'package:oodle_flutter/src/core/transport.dart';
import 'package:oodle_flutter/src/version.dart';

import 'support/fake_core.dart';

late FakeTime time;
late FakeCollector collector;
late Directory dir;

ResolvedConfig _config({int flushIntervalMs = defaultFlushIntervalMs}) =>
    resolveConfig(
      OodleRumConfig(
        instanceId: 'inst',
        apiKey: 'key',
        endpoint: 'https://c.oodle.ai',
        service: 'app',
        flushIntervalMs: flushIntervalMs,
      ),
    ).config!;

/// How many times the collector accepted the item `{"n": 1}`.
int delivered() => collector.accepted
    .expand((s) => s.items)
    .where((i) => jsonEncode(i) == '{"n":1}')
    .length;

/// A new start of the app: memory is gone, the device storage stays.
Future<void> restart() async {
  await storageIdle();
  resetTransport();
  resetStorage();
  setPoster(collector.post);
}

Map<String, Object?> outbox() =>
    jsonDecode(storage.get('outbox')!) as Map<String, Object?>;

List<Map<String, Object?>> outboxRetry() =>
    (outbox()['retry']! as List<Object?>).cast<Map<String, Object?>>();

/// The first item of the events section of a stored body.
Map<String, Object?> firstItemOf(String body) =>
    ((jsonDecode(body.split('\n')[2]) as List<Object?>).first!
        as Map<String, Object?>);

/// A poster that never answers, as in a process that ends while it waits.
void neverAnswer() {
  setPoster((url, headers, body) => Completer<PostResult>().future);
}

void main() {
  setUp(() async {
    time = FakeTime()..install();
    dir = useTempStorage();
    collector = FakeCollector();
    resetTelemetry();
    resetClock();
    setConfig(_config());
    await restart();
    // Bodies in these tests are small; the isolate path has its own test.
    setIsolateCompressBytes(1 << 30);
  });

  tearDown(() async {
    resetTransport();
    await storageIdle();
    setConfig(null);
    time.uninstall();
    removeTempStorage(dir);
  });

  test('sends a gzip NDJSON envelope with auth headers', () async {
    enqueue('events', {'session_id': 's1', 'event_type': 'view'});
    enqueue('replay', {
      'session_id': 's1',
      'segment_index': 0,
      'events': <Object?>[],
    });
    flush();
    await time.runAll();
    expect(collector.sent, hasLength(1));
    final s = collector.sent.single;
    expect(s.url, 'https://c.oodle.ai/v1/rum/ingest');
    expect(s.headers, containsPair('X-OODLE-INSTANCE', 'inst'));
    expect(s.headers, containsPair('X-API-KEY', 'key'));
    expect(s.headers, containsPair('Content-Type', 'application/json'));
    expect(s.headers, containsPair('Content-Encoding', 'gzip'));
    // The resource tracker skips the SDK's own uploads by this header.
    expect(s.headers.containsKey(internalRequestHeader), isTrue);
    final lines = s.lines;
    expect(lines[0], {
      'session_id': 's1',
      'sdk_name': 'flutter',
      'sdk_version': sdkVersion,
    });
    expect(lines[1], {'type': 'events', 'count': 1});
    expect(lines[2], [
      {'session_id': 's1', 'event_type': 'view'},
    ]);
    expect(lines[3], {'type': 'replay', 'count': 1});
  });

  test('compresses a large body on another isolate', () async {
    setIsolateCompressBytes(1000);
    enqueue('events', {'text': 'x' * 5000});
    flush();
    for (var i = 0; i < 200 && collector.sent.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(collector.sent, hasLength(1));
    expect(collector.sent.single.items.single['text'], 'x' * 5000);
  });

  test('flushes on the interval and at 50 items', () async {
    for (var i = 0; i < 50; i++) {
      enqueue('events', {'i': i});
    }
    await time.advance(0);
    expect(collector.sent, hasLength(1));
    enqueue('events', {'i': 51});
    await time.advance(14999);
    expect(collector.sent, hasLength(1));
    await time.advance(1);
    expect(collector.sent, hasLength(2));
  });

  // An item waits up to 15 s for the next flush. An app that ends in the
  // foreground without warning (a native crash, the OS) must not lose
  // more than the last 5 s of it.
  test('writes a waiting queue to the outbox after 5 s, and the next start '
      'sends it once', () async {
    enqueue('events', {'n': 1});
    await time.advance(4999);
    expect(storage.get('outbox'), isNull);
    await time.advance(1);
    expect(storage.get('outbox'), contains('"n":1'));
    expect(collector.sent, isEmpty);

    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
  });

  test('sends a queue that the outbox holds once, also when the app ends '
      'after the flush', () async {
    enqueue('events', {'n': 1});
    await time.advance(5000);
    expect(storage.get('outbox'), contains('"n":1'));
    // The flush writes the outbox again with the body and its id; the
    // answer removes it.
    await time.advance(10000);
    expect(delivered(), 1);
    expect(storage.get('outbox'), isNull);

    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
  });

  test(
    'does not write the queue when the flush interval is 5 s or less',
    () async {
      setConfig(_config(flushIntervalMs: 2000));
      enqueue('events', {'n': 1});
      await time.advance(10000);
      expect(delivered(), 1);
      expect(storage.get('outbox'), isNull);
    },
  );

  // A capped measure let a "500 KB" batch hold megabytes of replay.
  test('counts the full size of a replay item toward the batch size', () async {
    enqueue('replay', {
      'session_id': 's1',
      'segment_index': 0,
      'events': [
        {'data': 'x' * 600000},
      ],
    });
    await time.advance(0);
    expect(collector.sent, hasLength(1));
  });

  test('drops an event item over the size limit', () async {
    enqueue('events', {'text': 'x' * 300000});
    flush();
    await time.runAll();
    expect(collector.sent, isEmpty);
    expect(takeTelemetry()!['transport_drops'], 1);
  });

  test('upserts by key', () async {
    upsert('events', 'view:1', {'v': 1});
    upsert('events', 'view:1', {'v': 2});
    flush();
    await time.runAll();
    expect(collector.sent.single.lines[2], [
      {'v': 2},
    ]);
  });

  test('retries 5xx with backoff and keeps order', () async {
    retryRandom = () => 1;
    collector.status = 503;
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    expect(collector.sent, hasLength(1));
    collector.status = 202;
    await time.advance(999);
    expect(collector.sent, hasLength(1));
    await time.advance(1);
    expect(collector.sent, hasLength(2));
    expect(pendingCounts().retries, 0);
  });

  test('waits for the Retry-After of the answer when it is longer', () async {
    retryRandom = () => 1;
    collector.status = 503;
    collector.retryAfter = '30';
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    expect(collector.sent, hasLength(1));
    collector.status = 202;
    collector.retryAfter = null;
    await time.advance(29999);
    expect(collector.sent, hasLength(1));
    await time.advance(1);
    expect(collector.sent, hasLength(2));
    expect(pendingCounts().retries, 0);
  });

  test('reads Retry-After as seconds or a date, within a limit', () {
    const now = 1700000000000;
    expect(retryAfterMs('5', now), 5000);
    expect(retryAfterMs(' 5 ', now), 5000);
    expect(retryAfterMs('Tue, 14 Nov 2023 22:13:30 GMT', now), 10000);
    // A wrong header must not stop the sends for hours.
    expect(retryAfterMs('86400', now), 10 * 60 * 1000);
    for (final bad in [null, '', '0', '-3', 'soon', 'Tue, 14 Nov 2023']) {
      expect(retryAfterMs(bad, now), isNull, reason: '$bad');
    }
  });

  test('spreads retry delays between half and all of the exponential step', () {
    expect(retryDelayMs(1, () => 0), 500);
    expect(retryDelayMs(1, () => 1), 1000);
    expect(retryDelayMs(3, () => 0.5), 3000);
    // The step stops growing at 60 s.
    expect(retryDelayMs(20, () => 0), 30000);
    expect(retryDelayMs(20, () => 1), 60000);
    final delays = {for (var i = 0; i < 50; i++) retryDelayMs(4)};
    expect(delays.length, greaterThan(10));
    for (final d in delays) {
      expect(d, inInclusiveRange(4000, 8000));
    }
  });

  test('keeps sending while offline, and gives up on collector errors '
      'only', () async {
    retryRandom = () => 1;
    // Offline for twenty minutes: far more than eight failed sends.
    setPoster((url, headers, body) async => const PostResult(status: 0));
    enqueue('events', {'n': 1});
    flush();
    await time.advance(20 * 60000);
    expect(pendingCounts().retries, 1);
    // Back online.
    setPoster(collector.post);
    await time.advance(60000);
    expect(delivered(), 1);

    // A collector that answers with errors is given up on after eight.
    collector.status = 503;
    enqueue('events', {'n': 2});
    flush();
    await time.advance(20 * 60000);
    expect(collector.sent.where((s) => s.text.contains('"n":2')), hasLength(9));
    expect(pendingCounts().retries, 0);
  });

  test('keeps sending when the poster throws (no network)', () async {
    retryRandom = () => 1;
    setPoster((url, headers, body) async => throw const SocketException('x'));
    enqueue('events', {'n': 1});
    flush();
    await time.advance(30 * 60000);
    expect(pendingCounts().retries, 1);
    expect(takeTelemetry()!['send_failures'], greaterThan(8));
    setPoster(collector.post);
    await time.advance(60000);
    expect(delivered(), 1);
  });

  test('backs off while offline', () async {
    retryRandom = () => 1;
    var tries = 0;
    setPoster((url, headers, body) async {
      tries++;
      return const PostResult(status: 0);
    });
    enqueue('events', {'n': 1});
    flush();
    await time.advance(10 * 60000);
    // 1 + 2 + 4 + ... s, then once a minute: about 15 sends, not 600.
    expect(tries, greaterThan(8));
    expect(tries, lessThan(20));
  });

  test('drops a body that it could not send for eighteen hours', () async {
    setPoster((url, headers, body) async => const PostResult(status: 0));
    enqueue('events', {'n': 1});
    flush();
    await time.advance(17 * 3600000);
    expect(pendingCounts().retries, 1);
    await time.advance(2 * 3600000);
    expect(pendingCounts().retries, 0);
  });

  test('sends a body with the same batch id every time', () async {
    retryRandom = () => 1;
    collector.status = 503;
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    collector.status = 202;
    await time.advance(1000);
    enqueue('events', {'n': 2});
    flush();
    await time.advance(0);
    final ids = collector.sent.map((s) => s.headers[batchIdHeader]).toList();
    expect(ids, hasLength(3));
    expect(ids[0], matches(RegExp(r'^[0-9a-f-]{36}$')));
    expect(ids[1], ids[0]);
    expect(ids[2], isNot(ids[0]));
  });

  test('keeps the batch id of a body in the outbox', () async {
    neverAnswer();
    enqueue('events', {'n': 1});
    flush();
    persistOutbox();
    final id = outboxRetry().first['id'];
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(collector.accepted.first.headers[batchIdHeader], id);
  });

  test('sends client spans in an OTLP body of their own to the trace '
      'path', () async {
    final span = {
      'traceId': 'a' * 32,
      'spanId': 'b' * 16,
      'name': 'GET',
      'kind': 3,
    };
    final item = {
      'resource': {'service.name': 'app'},
      'span': span,
    };
    enqueue('events', {'n': 1});
    enqueue(spansBatchKey, item);
    flush();
    await time.advance(0);
    expect(collector.sent.map((s) => s.url), [
      'https://c.oodle.ai/v1/rum/ingest',
      'https://c.oodle.ai/v1/rum/traces',
    ]);
    // The envelope has no spans section.
    expect(collector.sent[0].text, isNot(contains('"type":"spans"')));
    expect(
      collector.sent[1].text,
      buildTraceBody([item], name: 'oodle_flutter', version: sdkVersion),
    );
    expect(
      collector.sent[1].headers[batchIdHeader],
      isNot(collector.sent[0].headers[batchIdHeader]),
    );
  });

  test('keeps the path of a span body in the outbox', () async {
    neverAnswer();
    enqueue(spansBatchKey, {
      'resource': <String, Object?>{},
      'span': {'traceId': 'a' * 32, 'spanId': 'b' * 16},
    });
    flush();
    persistOutbox();
    final id = outboxRetry().first['id'];
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(collector.accepted.map((s) => s.url), [
      'https://c.oodle.ai/v1/rum/traces',
    ]);
    expect(collector.accepted.first.headers[batchIdHeader], id);
  });

  test('gives a body from an older outbox an id', () async {
    storage.set(
      'outbox',
      jsonEncode({
        'retry': [
          {
            'body': buildEnvelope([
              (
                type: 'events',
                items: [
                  {'n': 1},
                ],
              ),
            ]),
            'attempts': 3,
            'carriesReplay': false,
            'notBefore': 0,
          },
        ],
        'held': <String, Object?>{},
      }),
    );
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
    expect(
      collector.accepted.first.headers[batchIdHeader],
      matches(RegExp(r'^[0-9a-f-]{36}$')),
    );
  });

  test('keeps a restored outbox on disk until it is sent', () async {
    setCanSend(() => false);
    enqueue('events', {'n': 1});
    persistOutbox();
    await restart();
    // The app ends again before it can send (offline at start).
    setPoster((url, headers, body) async => const PostResult(status: 0));
    restoreOutbox();
    await time.advance(0);
    expect(storage.get('outbox'), contains('n'));
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
    expect(storage.get('outbox'), isNull);
  });

  // Native code removes its crash file when Dart reads it. Until that
  // crash is sent, the outbox is its only copy.
  test('writes a crash queued at start to the outbox', () {
    enqueue('events', {'crash': 1});
    restoreOutbox();
    expect(storage.get('outbox'), contains('crash'));
  });

  // Reading a 4 MB outbox at start delayed the first frame.
  test('reads the outbox later, and first when it is written before '
      'then', () async {
    setCanSend(() => false);
    enqueue('events', {'old': 1});
    persistOutbox();
    await restart();
    setCanSend(() => false);
    void Function()? later;
    deferRestoreOutbox((fn) => later = fn);
    expect(pendingCounts().queues['events'] ?? 0, 0);
    // A write before the read (the app goes to the background) keeps the
    // old outbox: it is read first.
    enqueue('events', {'now': 1});
    persistOutbox(sync: true);
    final held = (outbox()['held']! as Map<String, Object?>)['events']!;
    expect(held, hasLength(2));
    expect(
      held,
      containsAll([
        {'old': 1},
        {'now': 1},
      ]),
    );
    // The scheduled read does not add it again.
    later!();
    expect(pendingCounts().queues['events'], 2);
    setCanSend(() => true);
    flush();
    await time.runAll();
    final items = collector.sent.expand((s) => s.items).toList();
    expect(items, hasLength(2));
    expect(
      items,
      containsAll([
        {'old': 1},
        {'now': 1},
      ]),
    );
  });

  test('sends a deferred outbox when the read runs', () async {
    setCanSend(() => false);
    enqueue('events', {'n': 1});
    persistOutbox();
    await restart();
    void Function()? later;
    deferRestoreOutbox((fn) => later = fn);
    await time.advance(10000);
    expect(collector.sent, isEmpty);
    later!();
    await time.runAll();
    expect(delivered(), 1);
    expect(storage.get('outbox'), isNull);
  });

  test('deletes a deferred outbox unread when consent is withdrawn', () async {
    setCanSend(() => false);
    enqueue('events', {'n': 1});
    persistOutbox();
    await restart();
    void Function()? later;
    deferRestoreOutbox((fn) => later = fn);
    clearAll();
    later!();
    expect(storage.get('outbox'), isNull);
    expect(pendingCounts().queues['events'] ?? 0, 0);
  });

  // JSON escapes the quotes and line breaks of a body, so a trim by raw
  // length was short.
  test('trims the outbox to its limit by the serialized size, oldest '
      'first', () async {
    retryRandom = () => 1;
    collector.status = 503;
    // About 5.5 MB of bodies full of quotes.
    for (var i = 0; i < 1100; i++) {
      enqueue('events', {'i': i, 'text': '"' * 2500});
      flush();
    }
    await time.advance(0);
    persistOutbox(sync: true);
    final raw = storage.get('outbox')!;
    expect(raw.length, lessThanOrEqualTo(4000000));
    expect(raw.length, greaterThan(3900000));
    final box = jsonDecode(raw) as Map<String, Object?>;
    // The same text as one encode of what is kept.
    expect(jsonEncode(box), raw);
    // The newest body is kept, and the order is oldest first.
    final ids = outboxRetry()
        .map((r) => firstItemOf(r['body']! as String)['i']! as int)
        .toList();
    expect(ids.reduce((a, b) => a > b ? a : b), 1099);
    expect(ids, [...ids]..sort());
    expect(takeTelemetry()!['outbox_drops'], greaterThan(0));
  });

  test('drops 4xx without retrying', () async {
    collector.status = 400;
    enqueue('events', {'n': 1});
    flush();
    await time.runAll();
    expect(collector.sent, hasLength(1));
    expect(pendingCounts().retries, 0);
  });

  test('drops a body on a redirect, and counts the drop', () async {
    // The SDK does not follow a redirect: a POST that follows one can
    // lose its body. A body that is sent again gets the same answer.
    collector.status = 308;
    enqueue('events', {'n': 1});
    flush();
    await time.runAll();
    expect(collector.sent, hasLength(1));
    expect(pendingCounts().retries, 0);
    expect(takeTelemetry()!['transport_drops'], 1);
  });

  test('holds events while consent is pending and sends them later', () async {
    var granted = false;
    setCanSend(() => granted);
    enqueue('events', {'n': 1});
    flush();
    await time.advance(10000);
    expect(collector.sent, isEmpty);
    granted = true;
    flush();
    await time.runAll();
    expect(collector.sent, hasLength(1));
  });

  test('keeps at most 1000 items per queue while consent is pending', () {
    setCanSend(() => false);
    for (var i = 0; i < 1005; i++) {
      enqueue('events', {'i': i});
    }
    expect(pendingCounts().queues['events'], 1000);
    expect(takeTelemetry()!['events_should_send_dropped'], 5);
  });

  test('persists the outbox and restores it on the next start', () async {
    setCanSend(() => false);
    enqueue('events', {'n': 1});
    persistOutbox();
    expect(storage.get('outbox'), contains('"n":1'));
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(collector.sent, hasLength(1));
    expect(collector.sent.single.lines[2], [
      {'n': 1},
    ]);
    expect(storage.get('outbox'), isNull);
  });

  // The app can end before its next background without warning (a crash,
  // the OS, a force stop). The next start must not send again what the
  // collector already has.
  test('does not send a retried body again after a restart', () async {
    retryRandom = () => 1;
    collector.status = 503;
    enqueue('events', {'n': 1});
    flush();
    // Two failures (at 0 s and 1 s), and the outbox is written at 2 s.
    await time.advance(2000);
    expect(storage.get('outbox'), contains(r'\"n\":1'));
    // The second retry, at 3 s, gets through.
    collector.status = 202;
    await time.advance(1000);
    expect(delivered(), 1);
    await time.advance(5000);

    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
  });

  test('keeps a body that is in flight when the app goes to the '
      'background', () async {
    neverAnswer();
    enqueue('events', {'n': 1});
    flush();
    // The background handler saves while the send has no answer yet, and
    // then the OS ends the app.
    persistOutbox();
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
  });

  // The collector drops a body whose batch id it already has. Queued
  // items on disk (a crash read at start) must be sent again in the same
  // body, with the same id, or the collector stores them twice.
  test('sends queued items from the outbox again with the same batch '
      'id', () async {
    final ids = <String?>[];
    setPoster((url, headers, body) {
      if (bodyText(headers, body).contains('"n":1')) {
        ids.add(headers[batchIdHeader]);
      }
      // The process ends before the answer comes.
      return Completer<PostResult>().future;
    });
    enqueue('events', {'n': 1});
    restoreOutbox();
    flush();
    await time.advance(0);
    await restart();
    setPoster((url, headers, body) {
      if (bodyText(headers, body).contains('"n":1')) {
        ids.add(headers[batchIdHeader]);
      }
      return collector.post(url, headers, body);
    });
    restoreOutbox();
    await time.runAll();
    expect(ids, hasLength(2));
    expect(ids[1], ids[0]);
    expect(storage.get('outbox'), isNull);
  });

  test('keeps queued items on disk when another body is answered', () async {
    final answer = Completer<PostResult>();
    setPoster((url, headers, body) async {
      final r = await answer.future;
      await collector.post(url, headers, body);
      return r;
    });
    enqueue('events', {'other': true});
    flush();
    // The way to the background saves the crash, which is still queued.
    enqueue('events', {'n': 1});
    persistOutbox(sync: true);
    // The earlier send is answered before the process ends.
    answer.complete(const PostResult(status: 202));
    await time.advance(0);
    expect(storage.get('outbox'), contains('"n":1'));
    await restart();
    restoreOutbox();
    await time.runAll();
    expect(delivered(), 1);
  });

  test('clears everything when consent is withdrawn', () {
    setCanSend(() => false);
    enqueue('events', {'n': 1});
    persistOutbox();
    clearAll();
    expect(pendingCounts().queues['events'], 0);
    expect(storage.get('outbox'), isNull);
  });

  test('does not queue again a body in flight when consent is '
      'withdrawn', () async {
    final answer = Completer<PostResult>();
    setPoster((url, headers, body) => answer.future);
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    expect(pendingCounts().inFlight, 1);
    clearAll();
    answer.complete(const PostResult(status: 503));
    await time.advance(0);
    expect(pendingCounts().retries, 0);
    expect(pendingCounts().inFlight, 0);
    persistOutbox(sync: true);
    expect(storage.get('outbox'), isNull);
  });

  test('sends nothing new while a failed body backs off, and keeps the '
      'order', () async {
    retryRandom = () => 1;
    var online = false;
    final order = <int>[];
    setPoster((url, headers, body) async {
      if (!online) return const PostResult(status: 0);
      for (final item in Sent(url, headers, bodyText(headers, body)).items) {
        order.add(item['n']! as int);
      }
      return const PostResult(status: 202);
    });
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    // Three more flushes while the first body backs off.
    for (var n = 2; n <= 4; n++) {
      enqueue('events', {'n': n});
      flush();
      await time.advance(300);
    }
    expect(pendingCounts().retries, 4);
    expect(pendingCounts().inFlight, 0);
    online = true;
    await time.advance(60000);
    expect(order, [1, 2, 3, 4]);
  });

  test('puts bodies that fail together back in the order they were '
      'built', () async {
    retryRandom = () => 1;
    final answers = <Completer<PostResult>>[];
    setPoster((url, headers, body) {
      final c = Completer<PostResult>();
      answers.add(c);
      return c.future;
    });
    for (var n = 1; n <= 3; n++) {
      enqueue('events', {'n': n});
      flush();
    }
    await time.advance(0);
    expect(answers, hasLength(3));
    // The answers come back in reverse order.
    for (final c in answers.reversed) {
      c.complete(const PostResult(status: 0));
    }
    await time.advance(0);
    persistOutbox(sync: true);
    final ns = outboxRetry()
        .map((r) => firstItemOf(r['body']! as String)['n'])
        .toList();
    expect(ns, [1, 2, 3]);
  });

  test('writes the same outbox text on each write', () async {
    collector.status = 503;
    enqueue('events', {'text': '"' * 1000});
    flush();
    await time.advance(0);
    persistOutbox(sync: true);
    final first = storage.get('outbox');
    persistOutbox(sync: true);
    expect(storage.get('outbox'), first);
  });

  test('reads a damaged outbox without throwing', () async {
    storage.set(
      'outbox',
      jsonEncode({
        'retry': [
          null,
          5,
          {'body': 'x'},
        ],
        'held': 'nope',
      }),
    );
    expect(restoreOutbox, returnsNormally);
    expect(pendingCounts().retries + pendingCounts().inFlight, 1);
    storage.set('outbox', jsonEncode({'retry': 'nope'}));
    await restart();
    expect(restoreOutbox, returnsNormally);
    storage.set('outbox', '{not json');
    await restart();
    expect(restoreOutbox, returnsNormally);
  });

  test('names the SDK in the envelope header', () {
    final header = jsonDecode(
      buildEnvelope([
        (
          type: 'events',
          items: [
            {'session_id': 's'},
          ],
        ),
      ]).split('\n')[0],
    );
    expect(header, {
      'session_id': 's',
      'sdk_name': 'flutter',
      'sdk_version': sdkVersion,
    });
  });

  test('puts the first session id in the envelope header', () {
    final env = buildEnvelope([
      (
        type: 'events',
        items: [
          {'x': 1},
          {'session_id': 'abc'},
        ],
      ),
    ]);
    expect(
      (jsonDecode(env.split('\n')[0]) as Map<String, Object?>)['session_id'],
      '',
    );
    final env2 = buildEnvelope([
      (
        type: 'events',
        items: [
          {'session_id': 'abc'},
        ],
      ),
    ]);
    expect(
      (jsonDecode(env2.split('\n')[0]) as Map<String, Object?>)['session_id'],
      'abc',
    );
  });

  test('reads the rate limit header of an answer', () async {
    collector.rateLimits = 'events:60, replay:10';
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    expect(isServerRateLimited('events'), isTrue);
    expect(isServerRateLimited('replay'), isTrue);
    expect(isServerRateLimited('action'), isFalse);
    await time.advance(10000);
    expect(isServerRateLimited('replay'), isFalse);
    expect(isServerRateLimited('events'), isTrue);
    await time.advance(50000);
    expect(isServerRateLimited('events'), isFalse);
  });

  test('sets the clock offset from the Date header of an answer', () async {
    collector.date = HttpDate.format(
      DateTime.fromMillisecondsSinceEpoch(time.now + 10 * 60000, isUtc: true),
    );
    enqueue('events', {'n': 1});
    flush();
    await time.advance(0);
    expect((clockOffset() - 10 * 60000).abs(), lessThanOrEqualTo(1000));
  });

  test('asks the replay recorder for a full snapshot when a replay body is '
      'lost', () async {
    var drops = 0;
    setReplayDropHandler(() => drops++);
    collector.status = 400;
    enqueue('replay', {'session_id': 's', 'segment_index': 0});
    flush();
    await time.runAll();
    expect(drops, 1);
  });

  test('tells when no body waits for an answer', () async {
    final answer = Completer<PostResult>();
    setPoster((url, headers, body) => answer.future);
    enqueue('events', {'n': 1});
    flush();
    var settled = false;
    unawaited(whenSendsSettled().then((_) => settled = true));
    await time.advance(0);
    expect(settled, isFalse);
    answer.complete(const PostResult(status: 202));
    await time.advance(0);
    expect(settled, isTrue);
  });

  test('posts with the HTTP client: gzip, headers, and the answer', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final got = Completer<(HttpHeaders, String)>();
    server.listen((req) async {
      final bytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      got.complete((req.headers, utf8.decode(gzip.decode(bytes))));
      req.response
        ..statusCode = 202
        ..headers.set('X-Oodle-Rate-Limits', 'replay:30');
      await req.response.close();
    });
    setConfig(
      resolveConfig(
        OodleRumConfig(
          instanceId: 'inst',
          apiKey: 'key',
          endpoint: 'http://127.0.0.1:${server.port}',
          service: 'app',
        ),
      ).config,
    );
    setPoster(null);
    enqueue('events', {'n': 1});
    flush();
    final (headers, text) = await got.future;
    expect(headers.value('content-encoding'), 'gzip');
    expect(headers.value('x-oodle-instance'), 'inst');
    expect(headers.value('x-api-key'), 'key');
    expect(headers.value(batchIdHeader), isNotNull);
    expect(text, contains('"n":1'));
    for (var i = 0; i < 100 && !isServerRateLimited('replay'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(isServerRateLimited('replay'), isTrue);
  });
}
