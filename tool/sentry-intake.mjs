// Parsers for the uploads of the second reference SDK, which the
// Fieldwork example (example/lib/telemetry/sentry.dart) sends to the mock
// collector (mock-collector.mjs) on /api/<project>/envelope/. This file is
// only in this repository: the React Native SDK's copy of the mock
// collector does not take these uploads.
//
// An envelope is a header line, then items. Each item is a header line
// and a payload. The payload has the `length` of its header in bytes, or,
// without a `length`, it ends at the next newline.
// sentry-intake.test.mjs covers the parsers.
import crypto from 'node:crypto';
import zlib from 'node:zlib';

/** The header and items of an envelope: { header, items: [{ header, payload }] }, payloads as Buffers. */
export function parseEnvelope(body) {
  let pos = 0;
  const line = () => {
    const end = body.indexOf(0x0a, pos);
    const stop = end < 0 ? body.length : end;
    const out = body.subarray(pos, stop);
    pos = end < 0 ? body.length : end + 1;
    return out;
  };
  const header = JSON.parse(line().toString('utf8') || '{}');
  const items = [];
  while (pos < body.length) {
    const text = line().toString('utf8');
    if (!text.trim()) continue;
    const head = JSON.parse(text);
    let payload;
    if (typeof head.length === 'number') {
      if (pos + head.length > body.length) throw new Error(`item ${head.type}: length ${head.length} past the end of the body`);
      payload = body.subarray(pos, pos + head.length);
      pos += head.length;
      // The newline after a payload is optional.
      if (body[pos] === 0x0a) pos++;
    } else {
      payload = line();
    }
    items.push({ header: head, payload });
  }
  return { header, items };
}

/**
 * The key that tells a second copy of an envelope from a new one. The
 * SDK sends an envelope again from its disk cache when it lost the
 * answer; the copy can have a new `sent_at` in its header, so the key
 * leaves it out.
 */
export function envelopeKey(body) {
  const end = body.indexOf(0x0a);
  const head = end < 0 ? body : body.subarray(0, end);
  let header = {};
  try {
    header = JSON.parse(head.toString('utf8'));
  } catch {
    // The digest of the whole body then.
  }
  delete header.sent_at;
  return crypto
    .createHash('sha256')
    .update(JSON.stringify(header))
    .update(end < 0 ? Buffer.alloc(0) : body.subarray(end))
    .digest('hex');
}

const tryJson = (buf) => {
  try {
    return JSON.parse(buf.toString('utf8'));
  } catch {
    return undefined;
  }
};

/** zlib data, with or without its header, or the bytes as they are. */
function inflateOrRaw(buf) {
  for (const fn of [zlib.inflateSync, zlib.inflateRawSync, zlib.gunzipSync]) {
    try {
      return fn(buf);
    } catch {
      // The next form.
    }
  }
  return buf;
}

/**
 * A replay recording: a header line ({"segment_id": n}), then the rrweb
 * events as JSON, zlib-compressed or not.
 */
export function parseRecording(payload) {
  const end = payload.indexOf(0x0a);
  const head = end < 0 ? undefined : tryJson(payload.subarray(0, end));
  const data = end < 0 ? payload : payload.subarray(end + 1);
  const decoded = inflateOrRaw(data);
  const events = tryJson(decoded);
  const list = Array.isArray(events) ? events : [];
  return {
    segment_id: head?.segment_id,
    compressed_bytes: data.length,
    decoded_bytes: decoded.length,
    records_count: list.length,
    // rrweb: 2 is a full snapshot, 4 the meta event, 5 a custom event.
    // A mobile replay is a video with a meta event and custom events.
    has_meta: list.some((e) => e?.type === 4),
    has_full_snapshot: list.some((e) => e?.type === 2),
    video_events: list.filter((e) => e?.type === 5 && e?.data?.tag === 'video').length,
    // The replay carries the SDK's breadcrumbs (taps, navigation) and
    // network spans as custom events, also when no error or transaction
    // carries them.
    breadcrumbs: list
      .filter((e) => e?.type === 5 && e?.data?.tag === 'breadcrumb')
      .map((e) => ({ timestamp: e.data.payload?.timestamp, category: e.data.payload?.category, message: e.data.payload?.message, data: e.data.payload?.data })),
    spans: list
      .filter((e) => e?.type === 5 && e?.data?.tag === 'performanceSpan')
      .map((e) => ({ op: e.data.payload?.op, description: e.data.payload?.description, start: e.data.payload?.startTimestamp })),
  };
}

/**
 * A MessagePack map of byte strings, or undefined when the payload is not
 * one. The Android SDK sends a replay segment as one `replay_video` item
 * whose payload is such a map: `replay_event`, `replay_recording` and
 * `replay_video`, each as bytes.
 */
export function parseMsgpackMap(buf) {
  let pos = 0;
  const need = (n) => {
    if (pos + n > buf.length) throw new Error('msgpack past the end');
  };
  const uint = (n) => {
    need(n);
    const v = n === 1 ? buf[pos] : n === 2 ? buf.readUInt16BE(pos) : buf.readUInt32BE(pos);
    pos += n;
    return v;
  };
  const bytes = (n) => {
    need(n);
    const out = buf.subarray(pos, pos + n);
    pos += n;
    return out;
  };
  /** A string or bin value as a Buffer. */
  const value = () => {
    const b = uint(1);
    if (b >= 0xa0 && b <= 0xbf) return bytes(b & 0x1f);
    if (b === 0xd9 || b === 0xc4) return bytes(uint(1));
    if (b === 0xda || b === 0xc5) return bytes(uint(2));
    if (b === 0xdb || b === 0xc6) return bytes(uint(4));
    throw new Error(`msgpack type 0x${b.toString(16)} is not a string or bin`);
  };
  try {
    const b = uint(1);
    const size = b >= 0x80 && b <= 0x8f ? b & 0x0f : b === 0xde ? uint(2) : b === 0xdf ? uint(4) : -1;
    if (size < 0) return undefined;
    const map = {};
    for (let i = 0; i < size; i++) {
      const key = value().toString('utf8');
      map[key] = value();
    }
    return pos === buf.length ? map : undefined;
  } catch {
    return undefined;
  }
}

const REPLAY_TYPES = new Set(['replay_event', 'replay_recording', 'replay_video']);
/** Item types whose payload is JSON that the checks read. */
const JSON_TYPES = new Set(['event', 'transaction', 'session', 'sessions', 'client_report', 'user_report', 'check_in', 'log', 'feedback']);

/** The time of an item's payload in ms, or undefined. */
export function itemTime(type, p) {
  const t = type === 'session' ? (p?.timestamp ?? p?.started) : p?.timestamp;
  if (typeof t === 'number') return t * 1000;
  if (typeof t === 'string') {
    const ms = Date.parse(t);
    return Number.isFinite(ms) ? ms : undefined;
  }
  return undefined;
}

/**
 * The rows that the mock collector stores for one envelope:
 *   events   one row per item that is not replay (sentry-events.ndjson):
 *            { type, event_id, sdk, bytes, payload } with the parsed payload
 *            of the JSON types, and the item header of the others
 *            (attachments, profiles)
 *   replay   one row per replay segment (sentry-replay.ndjson): the
 *            replay_event fields that the checks read, and a summary of the
 *            recording and of the video
 *   bytes    the payload bytes of each item type, so a report can split
 *            the bytes of one body between events and replay
 *   times    the time of each event, for the delivery lag
 */
export function envelopeRows(body) {
  const { header, items } = parseEnvelope(body);
  const sdk = header.sdk?.name;
  const bytes = {};
  const events = [];
  const times = [];
  let replayEvent;
  let recording;
  let videoBytes = 0;
  for (const { header: head, payload } of items) {
    const type = head.type ?? 'unknown';
    bytes[type] = (bytes[type] ?? 0) + payload.length;
    if (REPLAY_TYPES.has(type)) {
      const packed = type === 'replay_video' ? parseMsgpackMap(payload) : undefined;
      if (packed) {
        if (packed.replay_event) replayEvent = tryJson(packed.replay_event) ?? {};
        if (packed.replay_recording) recording = parseRecording(packed.replay_recording);
        videoBytes += packed.replay_video?.length ?? 0;
      } else if (type === 'replay_event') replayEvent = tryJson(payload) ?? {};
      else if (type === 'replay_recording') recording = parseRecording(payload);
      else videoBytes += payload.length;
      continue;
    }
    const parsed = JSON_TYPES.has(type) ? tryJson(payload) : undefined;
    const t = itemTime(type, parsed);
    if (t !== undefined && type !== 'client_report') times.push(t);
    events.push({
      type,
      event_id: parsed?.event_id ?? header.event_id,
      sdk,
      bytes: payload.length,
      ...(parsed !== undefined ? { payload: parsed } : { item: head }),
    });
  }
  const replay = [];
  if (replayEvent || recording) {
    const r = replayEvent ?? {};
    replay.push({
      replay_id: r.replay_id ?? header.event_id,
      segment_id: r.segment_id ?? recording?.segment_id,
      replay_type: r.replay_type,
      timestamp: r.timestamp,
      replay_start_timestamp: r.replay_start_timestamp,
      urls: r.urls,
      trace_ids: r.trace_ids,
      error_ids: r.error_ids,
      tags: r.tags,
      sdk,
      ...(recording ?? {}),
      video_bytes: videoBytes,
    });
  }
  return { header, events, replay, bytes, times };
}

/** The rows of the store endpoint (/api/<project>/store/): one event as JSON. */
export function storeRows(body) {
  const payload = tryJson(body);
  if (!payload || typeof payload !== 'object') throw new Error('store body is not a JSON event');
  const t = itemTime('event', payload);
  return {
    header: {},
    events: [{ type: payload.type ?? 'event', event_id: payload.event_id, sdk: payload.sdk?.name, bytes: body.length, payload }],
    replay: [],
    bytes: { event: body.length },
    times: t === undefined ? [] : [t],
  };
}
