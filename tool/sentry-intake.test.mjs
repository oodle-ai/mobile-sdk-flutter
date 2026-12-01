// Tests of sentry-intake.mjs: node --test tool/sentry-intake.test.mjs
// The envelopes have the form that the second reference SDK sends from
// Android and iOS: items with and without `length`, a replay segment with
// a zlib recording and a video, and a cached copy with a new `sent_at`.
import assert from 'node:assert/strict';
import test from 'node:test';
import zlib from 'node:zlib';
import { envelopeKey, envelopeRows, parseEnvelope, parseRecording, storeRows } from './sentry-intake.mjs';

const json = (o) => Buffer.from(JSON.stringify(o));

/** An envelope body: the header, then each item with its payload. */
function envelope(header, items, { lengths = true } = {}) {
  const parts = [json(header)];
  for (const [head, payload] of items) {
    parts.push(json(lengths ? { ...head, length: payload.length } : head), payload);
  }
  return Buffer.concat(parts.flatMap((p) => [p, Buffer.from('\n')]));
}

const sdk = { name: 'sentry.java.android.flutter', version: '8.0.0' };

test('reads items with a length, also when a payload holds a newline', () => {
  const event = json({ event_id: 'e1', timestamp: '2026-12-01T00:00:00.000Z', message: { formatted: 'a\nb' } });
  const binary = Buffer.from([0x0a, 0x00, 0x0a, 0xff]);
  const body = envelope({ event_id: 'e1', sdk }, [
    [{ type: 'event' }, event],
    [{ type: 'attachment', filename: 'x.bin' }, binary],
  ]);
  const { header, items } = parseEnvelope(body);
  assert.equal(header.event_id, 'e1');
  assert.deepEqual(
    items.map((i) => i.header.type),
    ['event', 'attachment'],
  );
  assert.deepEqual(items[1].payload, binary);
});

test('reads items without a length up to the newline', () => {
  const body = envelope(
    { sdk },
    [
      [{ type: 'session' }, json({ sid: 's1', init: true, started: '2026-12-01T00:00:00Z', timestamp: '2026-12-01T00:00:01Z' })],
      [{ type: 'client_report' }, json({ timestamp: 1764547200, discarded_events: [] })],
    ],
    { lengths: false },
  );
  const rows = envelopeRows(body);
  assert.deepEqual(
    rows.events.map((e) => e.type),
    ['session', 'client_report'],
  );
  assert.equal(rows.events[0].payload.sid, 's1');
  // A client report is about the SDK, not an event of the app: no lag.
  assert.deepEqual(rows.times, [Date.parse('2026-12-01T00:00:01Z')]);
});

test('an item past the end of the body is an error', () => {
  const body = Buffer.concat([json({}), Buffer.from('\n'), json({ type: 'event', length: 100 }), Buffer.from('\n{}')]);
  assert.throws(() => parseEnvelope(body), /past the end/);
});

test('a replay segment gives one replay row and no event rows', () => {
  const rrweb = [
    { type: 4, timestamp: 1, data: { href: '', width: 1080, height: 2400 } },
    { type: 5, timestamp: 1, data: { tag: 'video', payload: { segmentId: 0 } } },
    { type: 5, timestamp: 2, data: { tag: 'breadcrumb', payload: { category: 'ui.click' } } },
  ];
  const recording = Buffer.concat([json({ segment_id: 0 }), Buffer.from('\n'), zlib.deflateSync(json(rrweb))]);
  const video = Buffer.alloc(5000, 1);
  const body = envelope({ event_id: 'r1', sdk }, [
    [{ type: 'replay_event' }, json({ type: 'replay_event', replay_id: 'r1', segment_id: 0, replay_type: 'session', urls: ['Home'], timestamp: 1764547200 })],
    [{ type: 'replay_recording' }, recording],
    [{ type: 'replay_video' }, video],
  ]);
  const rows = envelopeRows(body);
  assert.equal(rows.events.length, 0);
  assert.equal(rows.replay.length, 1);
  const r = rows.replay[0];
  assert.equal(r.replay_id, 'r1');
  assert.equal(r.segment_id, 0);
  assert.equal(r.records_count, 3);
  assert.equal(r.has_meta, true);
  assert.equal(r.has_full_snapshot, false);
  assert.equal(r.video_events, 1);
  assert.equal(r.video_bytes, 5000);
  assert.deepEqual(r.urls, ['Home']);
  assert.equal(rows.bytes.replay_video, 5000);
});

/** A MessagePack map of bin values, as the Android SDK writes it. */
function msgpack(map) {
  const parts = [Buffer.from([0x80 | Object.keys(map).length])];
  for (const [k, v] of Object.entries(map)) {
    parts.push(Buffer.from([0xa0 | k.length]), Buffer.from(k));
    const len = Buffer.alloc(4);
    len.writeUInt32BE(v.length);
    parts.push(Buffer.from([0xc6]), len, v);
  }
  return Buffer.concat(parts);
}

test('a replay segment packed in one replay_video item is read', () => {
  const recording = Buffer.concat([json({ segment_id: 1 }), Buffer.from('\n'), json([{ type: 4, data: {} }, { type: 5, data: { tag: 'video' } }])]);
  const packed = msgpack({
    replay_event: json({ type: 'replay_event', replay_id: 'r2', segment_id: 1, urls: [] }),
    replay_recording: recording,
    replay_video: Buffer.alloc(700, 2),
  });
  const rows = envelopeRows(envelope({ event_id: 'r2', sdk }, [[{ type: 'replay_video' }, packed]]));
  assert.equal(rows.events.length, 0);
  assert.equal(rows.replay.length, 1);
  const r = rows.replay[0];
  assert.equal(r.replay_id, 'r2');
  assert.equal(r.segment_id, 1);
  assert.equal(r.has_meta, true);
  assert.equal(r.video_events, 1);
  assert.equal(r.video_bytes, 700);
});

test('a recording that is not compressed is read too', () => {
  const payload = Buffer.concat([json({ segment_id: 3 }), Buffer.from('\n'), json([{ type: 2, data: {} }])]);
  const r = parseRecording(payload);
  assert.equal(r.segment_id, 3);
  assert.equal(r.has_full_snapshot, true);
});

test('a copy with a new sent_at has the same key, other items another key', () => {
  const items = [[{ type: 'event' }, json({ event_id: 'e2' })]];
  const a = envelope({ event_id: 'e2', sent_at: '2026-12-01T00:00:00Z', sdk }, items);
  const b = envelope({ event_id: 'e2', sent_at: '2026-12-01T00:05:00Z', sdk }, items);
  const c = envelope({ event_id: 'e3', sent_at: '2026-12-01T00:00:00Z', sdk }, [[{ type: 'event' }, json({ event_id: 'e3' })]]);
  assert.equal(envelopeKey(a), envelopeKey(b));
  assert.notEqual(envelopeKey(a), envelopeKey(c));
});

test('the store endpoint takes one event', () => {
  const rows = storeRows(json({ event_id: 'e4', timestamp: 1764547200.5, sdk: { name: 'sentry.dart.flutter' } }));
  assert.equal(rows.events[0].event_id, 'e4');
  assert.equal(rows.events[0].sdk, 'sentry.dart.flutter');
  assert.deepEqual(rows.times, [1764547200500]);
});
