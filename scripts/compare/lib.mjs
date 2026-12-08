// Reads what the mock collector stored from each SDK, in one shape, so
// parity.mjs and cost.mjs compare Oodle and the reference SDK field by field.
import fs from 'node:fs';
import path from 'node:path';
import { readNdjson } from '../ci/collector-lib.mjs';

/**
 * One event of either SDK:
 *   sdk, id (unique per event; a view update is one event), type
 *   (view|action|error|resource|long_task|...), session, view, screen,
 *   seq and active (view updates), action_type, name (action name or error
 *   message), error_source, is_crash, url, time_spent_ms, duration_ms
 *   (long tasks), ts (ms), start (ms, the start of a view).
 */
export function fromOodle(e) {
  const type = e.event_type;
  return {
    sdk: 'oodle',
    id: e.log_record_uid,
    type,
    session: e.session_id,
    view: e.view_id,
    screen: e.app_screen_name,
    seq: e.view_update_seq,
    active: e.view_is_active === undefined ? undefined : e.view_is_active !== 0,
    action_type: e.action_type,
    name: type === 'action' ? e.action_name : type === 'error' ? e.exception_message : undefined,
    error_source: e.error_source,
    is_crash: e.error_is_crash === 1,
    url: e.url_full,
    trace: e.trace_id,
    time_spent_ms: e.view_time_spent_ms,
    duration_ms: e.long_task_duration_ms,
    ts: Date.parse(e.timestamp),
    start: type === 'view' && e.view_start ? Date.parse(e.view_start) : undefined,
  };
}

export function fromReference(e) {
  // The reference Android SDK also sends `view_update`: a partial update of a
  // view, with only the fields that changed. It is an update of the view.
  const type = e.type === 'view_update' ? 'view' : e.type;
  const ownId = { action: e.action?.id, error: e.error?.id, resource: e.resource?.id, long_task: e.long_task?.id }[type];
  return {
    sdk: 'reference',
    // A view is sent as numbered updates of one view id. The Android SDK
    // can send one update both as a `view_update` and as a full `view`, so
    // the form is part of the id; a second copy of one form is a duplicate.
    id: type === 'view' ? `${e.view?.id}:${e._dd?.document_version}:${e.type}` : (ownId ?? `${type}:${e.date}:${e.view?.id}`),
    type,
    session: e.session?.id,
    view: e.view?.id,
    screen: e.view?.name,
    seq: e._dd?.document_version,
    // A `view_update` has only the fields that changed (lastViewUpdates).
    partial: e.type === 'view_update' ? true : undefined,
    active: e.view?.is_active,
    action_type: e.action?.type,
    name: type === 'action' ? e.action?.target?.name : type === 'error' ? e.error?.message : undefined,
    error_source: e.error?.source,
    is_crash: e.error?.is_crash === true,
    url: e.resource?.url,
    // The reference SDK sends durations in nanoseconds.
    time_spent_ms: typeof e.view?.time_spent === 'number' ? e.view.time_spent / 1e6 : undefined,
    duration_ms: typeof e.long_task?.duration === 'number' ? e.long_task.duration / 1e6 : undefined,
    ts: Number(e.date),
    // The date of a full view event is the start of the view. A partial
    // update has only the fields that changed.
    start: e.type === 'view' ? Number(e.date) : undefined,
  };
}

// The second reference SDK (example/lib/telemetry/sentry.dart) keeps
// these names in the tags of its events and replay segments.
const LAUNCH_TAG = 'fixture.scenario';
const PROCESS_TAG = 'fixture.process';

/** Milliseconds from an ISO time or from seconds. */
const toMs = (t) => (typeof t === 'number' ? t * 1000 : typeof t === 'string' ? Date.parse(t) : undefined);

/**
 * The data of the second reference SDK, in the shape of the events
 * above, read from sentry-events.ndjson and sentry-replay.ndjson.
 *
 * The SDK has no RUM session in its events, so `session` is the process
 * of the app: the adapter tags each event and replay segment with an id
 * of its process, before the app runs. The launch of a process is the
 * launch tag (the adapter sets it from the action `scenario:<launch>`)
 * of any of its rows. A process with no such row, because it sent nothing
 * after the action, takes the scenario of its first row at the mock
 * collector. Each process gives one `scenario:<launch>` action, so
 * parity.mjs finds the launch as it does in the other SDKs.
 *
 * The SDK sends actions, taps, screens (a route that replaces another
 * gives only a breadcrumb, not a transaction) and HTTP requests as
 * breadcrumbs. They reach
 * the server with the next error or transaction, and in the replay
 * recording. The rows here are the breadcrumbs of all of them, each once.
 */
export function readSentry(out) {
  const items = readNdjson(path.join(out, 'sentry-events.ndjson'));
  const segments = readNdjson(path.join(out, 'sentry-replay.ndjson'));
  const tagsOf = (r) => r.payload?.tags ?? r.tags ?? {};
  // The launch of each process.
  const launchOf = new Map();
  const firstSeen = new Map();
  for (const r of [...items, ...segments].sort((a, b) => a.received_ms - b.received_ms)) {
    const tags = tagsOf(r);
    const proc = tags[PROCESS_TAG];
    if (!proc) continue;
    if (tags[LAUNCH_TAG]) launchOf.set(proc, tags[LAUNCH_TAG]);
    if (!firstSeen.has(proc)) firstSeen.set(proc, r.scenario);
  }
  for (const [proc, scenario] of firstSeen) if (!launchOf.has(proc)) launchOf.set(proc, scenario);

  const events = [];
  // Breadcrumbs of each process: the same breadcrumb comes with each
  // later event, and again in the replay.
  const crumbs = new Map();
  const addCrumb = (proc, b, source) => {
    if (!proc || !b) return;
    // The replay names a tap ui.tap; an event names it ui.click.
    const category = b.category === 'ui.tap' ? 'ui.click' : b.category;
    if (!crumbs.has(proc)) crumbs.set(proc, []);
    crumbs.get(proc).push({ ...b, category, ts: toMs(b.timestamp), source });
  };
  const httpSpans = new Map();
  for (const r of items) {
    const p = r.payload;
    const proc = tagsOf(r)[PROCESS_TAG];
    if (r.type === 'transaction' && p) {
      // A transaction of a pushed route carries the navigation breadcrumb
      // of the push, so the screens come from the breadcrumbs only.
      for (const b of p.breadcrumbs ?? []) addCrumb(proc, b, 'event');
      continue;
    }
    if (r.type !== 'event' || !p) continue;
    for (const b of p.breadcrumbs ?? []) addCrumb(proc, b, 'event');
    const ex = p.exception?.values?.at(-1) ?? {};
    const mechanism = ex.mechanism ?? {};
    const native = !String(p.sdk?.name ?? r.sdk ?? '').includes('dart');
    const anr = /anr|appexitinfo/i.test(mechanism.type ?? '') || ex.type === 'ApplicationNotResponding';
    const hang = /app.?hang/i.test(`${mechanism.type ?? ''} ${ex.type ?? ''}`);
    const crash = native && !anr && !hang && (p.level === 'fatal' || mechanism.handled === false);
    events.push({
      sdk: 'sentry',
      id: p.event_id,
      type: 'error',
      session: proc,
      name: ex.value ?? p.message?.formatted ?? p.message,
      error_source: anr ? 'anr' : hang ? 'app_hang' : native ? 'native' : mechanism.handled === false ? 'source' : 'custom',
      is_crash: crash,
      ts: toMs(p.timestamp),
    });
  }
  for (const s of segments) {
    const proc = s.tags?.[PROCESS_TAG];
    for (const b of s.breadcrumbs ?? []) addCrumb(proc, b, 'replay');
    for (const sp of s.spans ?? []) {
      if (sp.op !== 'resource.http') continue;
      if (!httpSpans.has(proc)) httpSpans.set(proc, []);
      httpSpans.get(proc).push(sp);
    }
  }
  for (const [proc, list] of crumbs) {
    list.sort((a, b) => (a.ts ?? 0) - (b.ts ?? 0));
    // One breadcrumb as two sources give it: the same kind and target
    // within 5 ms. The replay can round the time.
    const key = (b) => `${b.category}|${b.category === 'ui.click' ? '' : (b.message ?? '')}|${b.data?.to ?? ''}|${b.data?.url ?? ''}`;
    const kept = [];
    for (const b of list) {
      const k = key(b);
      if (kept.some((x) => x.k === k && Math.abs((x.ts ?? 0) - (b.ts ?? 0)) <= 5)) continue;
      kept.push({ ...b, k });
    }
    let n = 0;
    for (const b of kept) {
      const base = { sdk: 'sentry', id: `${proc}:crumb:${n++}`, session: proc, ts: b.ts };
      if (b.category === 'action') {
        // The launch action comes from the tags below, once per process.
        if (!String(b.message).startsWith('scenario:')) events.push({ ...base, type: 'action', action_type: 'custom', name: b.message });
      } else if (b.category === 'ui.click') {
        events.push({ ...base, type: 'action', action_type: 'tap', name: b.data?.label ?? b.data?.['view.id'] ?? b.message ?? '' });
      } else if (b.category === 'navigation' && b.data?.to) {
        events.push({ ...base, type: 'view', view: `${proc}:${n}`, screen: b.data.to, active: false });
      } else if (b.category === 'http' && b.data?.url) {
        events.push({ ...base, type: 'resource', url: b.data.url, source: 'breadcrumb' });
      }
    }
  }
  // The replay's network spans have each request of a recorded session;
  // the breadcrumbs have those before the last event. Each path counts
  // with the higher of the two numbers.
  for (const [proc, spans] of httpSpans) {
    const fromCrumbs = events.filter((e) => e.session === proc && e.type === 'resource');
    const count = (list, url) => list.filter((x) => pathOf(x) === url).length;
    const pathOf = (x) => String(x.url ?? x.description).replace(/^[a-z]+:\/\/[^/]+/, '').replace(/\?.*$/, '');
    for (const url of new Set(spans.map(pathOf))) {
      for (let i = count(fromCrumbs, url); i < count(spans, url); i++) {
        events.push({ sdk: 'sentry', id: `${proc}:span:${url}:${i}`, type: 'resource', session: proc, url, source: 'replay' });
      }
    }
  }
  for (const [proc, launch] of launchOf) {
    events.push({ sdk: 'sentry', id: `${proc}:launch`, type: 'action', action_type: 'custom', name: `scenario:${launch}`, session: proc });
  }
  return {
    events,
    replay: segments.map((s) => ({
      session: s.tags?.[PROCESS_TAG],
      bytes: s.decoded_bytes ?? 0,
      wire_bytes: (s.compressed_bytes ?? 0) + (s.video_bytes ?? 0),
      full: Boolean(s.has_meta || s.has_full_snapshot),
    })),
    // The ids of the errors and transactions, and of the replay segments,
    // that the SDK sent, to count duplicates.
    ids: items.filter((r) => r.type === 'event' || r.type === 'transaction').map((r) => r.event_id),
    segmentIds: segments.map((s) => `${s.replay_id}:${s.segment_id}`),
    // The release health sessions: each with its first row.
    sessions: [...groupBy(items.filter((r) => r.type === 'session' && r.payload?.sid), (r) => r.payload.sid).values()].map((rows) => rows[0]),
  };
}

/**
 * The events of Oodle and of the reference SDK of the run (`reference`:
 * the first, or `sentry`, the second), in the shape above.
 */
export function readEvents(out, reference = 'reference') {
  return {
    oodle: readNdjson(path.join(out, 'events.ndjson')).map(fromOodle),
    reference:
      reference === 'sentry' ? readSentry(out).events : readNdjson(path.join(out, 'reference-events.ndjson')).map(fromReference),
  };
}

/** Replay segments of each SDK: { session, bytes, full } per segment. */
export function readReplay(out, kind = 'reference') {
  const oodle = [];
  const dir = path.join(out, 'replay');
  if (fs.existsSync(dir)) {
    for (const session of fs.readdirSync(dir)) {
      for (const f of fs.readdirSync(path.join(dir, session))) {
        const text = fs.readFileSync(path.join(dir, session, f), 'utf8');
        const events = JSON.parse(text);
        oodle.push({ session, bytes: Buffer.byteLength(text), full: events.some((e) => e.type === 2) });
      }
    }
  }
  const reference =
    kind === 'sentry'
      ? readSentry(out).replay
      : readNdjson(path.join(out, 'reference-replay.ndjson')).map((s) => ({
          session: s.session_id,
          bytes: s.decoded_bytes,
          full: s.has_full_snapshot,
        }));
  return { oodle, reference };
}

export const readLaunches = (out) => readNdjson(path.join(out, 'launches.ndjson'));

/**
 * The start times of each launch, by the clock of the mock collector
 * (fixture.ndjson), as a map from the scenario name: from the time that
 * CI set the scenario to the app's read of it (dart_ms: the Dart code of the app
 * runs) and to the app's ready call (ready_ms: the SDKs and the first
 * view started).
 */
export function readLaunchTimes(out) {
  const times = new Map();
  for (const r of readNdjson(path.join(out, 'fixture.ndjson'))) {
    if (r.kind === 'set') {
      times.set(r.scenario, { set: r.received_ms });
      continue;
    }
    const t = times.get(r.scenario);
    const key = { read: 'dart_ms', ready: 'ready_ms' }[r.kind];
    if (t && key && t[key] === undefined) t[key] = r.received_ms - t.set;
  }
  return times;
}
export const readRequests = (out) => readNdjson(path.join(out, 'requests.ndjson'));

/**
 * The client spans that Oodle sent (spans.ndjson): { traceId, spanId,
 * session, url } per span. A body that came again is stored again, so a
 * span can be in the list more than once.
 */
export function readSpans(out) {
  return readNdjson(path.join(out, 'spans.ndjson')).map(({ span }) => {
    const attr = Object.fromEntries((span?.attributes ?? []).map((a) => [a.key, Object.values(a.value ?? {})[0]]));
    return { traceId: span?.traceId, spanId: span?.spanId, session: attr['session.id'], url: attr['url.full'] };
  });
}

/** The parts of a W3C traceparent value, or undefined when it is not one. */
export function parseTraceparent(value) {
  const m = /^([0-9a-f]{2})-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})$/.exec(String(value).trim());
  return m ? { traceId: m[2], spanId: m[3], sampled: (parseInt(m[4], 16) & 1) === 1 } : undefined;
}
/** The requests that the stand-in app API got: { scenario, method, path, traceparents }. */
export const readApiRequests = (out) => readNdjson(path.join(out, 'api-requests.ndjson'));

/** Groups a list by a key. */
export function groupBy(list, key) {
  const map = new Map();
  for (const item of list) {
    const k = key(item);
    if (!map.has(k)) map.set(k, []);
    map.get(k).push(item);
  }
  return map;
}

/**
 * The last state of each view: each field has its value from the highest
 * update that has the field. A partial `view_update` has only the fields
 * that changed, so a field that it does not have keeps its value from a
 * lower update. The reference Android SDK can send one update in both
 * forms. Then the partial form comes last, because it has only the values
 * that changed.
 *
 * The updates are applied in order of their number, not in the order in
 * which they arrived. A merge in the order of arrival let the value of a
 * lower update replace the value of a full update with the same number
 * that arrived after it.
 */
export function lastViewUpdates(events) {
  const byView = groupBy(
    events.filter((e) => e.type === 'view'),
    (e) => e.view,
  );
  return [...byView.values()].map((updates) => {
    const ordered = [...updates].sort((a, b) => (a.seq ?? 0) - (b.seq ?? 0) || Number(Boolean(a.partial)) - Number(Boolean(b.partial)));
    const merged = {};
    for (const u of ordered) for (const [k, v] of Object.entries(u)) if (v !== undefined) merged[k] = v;
    return merged;
  });
}

/** The p-th percentile (0 to 100) of a list of numbers. */
export function percentile(values, p) {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))];
}

export const median = (values) => percentile(values, 50);

/** A list of names as a sorted "name x count" text, to compare two lists. */
export function tally(names) {
  const counts = new Map();
  for (const n of names) counts.set(n, (counts.get(n) ?? 0) + 1);
  return [...counts.entries()]
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([n, c]) => (c > 1 ? `${n} x${c}` : n))
    .join(', ');
}

/** Writes a markdown report to the out dir and to the GitHub step summary. */
export function writeReport(out, file, markdown) {
  fs.writeFileSync(path.join(out, file), markdown);
  if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${markdown}\n`);
}

/**
 * The value after `--<name>` in `args`, or `fallback`. It removes the two
 * from `args`, so what stays are the files.
 */
export function take(args, name, fallback) {
  const i = args.indexOf(`--${name}`);
  return i < 0 ? fallback : args.splice(i, 2)[1];
}

// The providers with both SDKs in one app, each with the provider that it
// adds Oodle to.
export const WITHOUT_OODLE = { both: 'reference', 'both-sentry': 'sentry' };

/** The SDKs that record replay in an app of this provider, as requests.ndjson names them. */
export const recordersOf = (provider) =>
  provider === 'none' ? [] : provider in WITHOUT_OODLE ? ['oodle', WITHOUT_OODLE[provider]] : [provider];

/** [provider, name, color] of each setup in the charts (report.mjs, series.mjs). */
export const sdks = (args) => {
  const reference = take(args, 'reference-name', 'Reference SDK');
  const second = take(args, 'second-name', 'Second reference SDK');
  return [
    ['none', 'No SDK', '#9aa0a6'],
    ['reference', reference, '#7b4fc9'],
    ['both', `${reference} + Oodle`, '#d97706'],
    ['sentry', second, '#0f9d8a'],
    ['both-sentry', `${second} + Oodle`, '#c2415b'],
    ['oodle', 'Oodle only', '#1f6feb'],
  ];
};
