#!/usr/bin/env node
// Compares what Oodle and the reference SDK reported for the same launches of the
// soak scenario, run with PROVIDER=both (scripts/compare/soak.sh). Both
// SDKs saw the same app, so where they differ, one of them is wrong.
// With --reference sentry it compares Oodle with the second reference
// SDK instead, run with PROVIDER=both-sentry. That SDK has no RUM view or
// action events: lib.mjs (readSentry) gives its errors, transactions,
// breadcrumbs and replay segments the same shape. What it does not send
// in each launch (actions and screens go out only with a later event or
// in the replay) is an info check, not a must check (SENTRY_LEVELS).
//
// Each launch is found in each SDK by the session that holds the action
// "scenario:<launch name>". The requests of the app are checked against
// what the stand-in app API got (api-requests.ndjson), so a difference
// shows which SDK is wrong: Oodle must match the API, and a request that
// the reference SDK lost is reported. Each request must also carry at most one
// traceparent, and the trace that Oodle records must be one the API got.
// Each request that reached the API with a sampled traceparent must have
// the trace on Oodle's resource and an Oodle client span with the same
// ids, on the session of the launch (spans.ndjson).
// Checks:
//   must  a difference fails the run, unless parity-allowlist.json lists it
//   info  a difference is reported; with --strict it fails as a must check
//
// parity-allowlist.json lists the differences that are known and
// explained: [{ "check": "views", "platform": "ios", "replay": "on",
// "reference": "sentry", "reason": "..." }], where platform, replay and
// reference are optional. An entry without a reference is for the first
// reference SDK.
//
// Usage: parity.mjs --out <collector dir> --platform android|ios --replay on|off
//   [--reference reference|sentry] [--strict]
// Writes <out>/parity.json and <out>/parity.md (and the GitHub step summary).
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { flag, opt, outDir } from '../ci/collector-lib.mjs';
import {
  groupBy,
  lastViewUpdates,
  median,
  parseTraceparent,
  readApiRequests,
  readEvents,
  readLaunches,
  readReplay,
  readSentry,
  readSpans,
  tally,
  writeReport,
} from './lib.mjs';

const out = outDir();
const platform = opt('platform', 'android');
const replay = opt('replay', 'on');
const strict = flag('strict');
const referenceKind = opt('reference', 'reference');
if (!['reference', 'sentry'].includes(referenceKind)) throw new Error(`--reference must be reference or sentry, not ${referenceKind}`);
const second = referenceKind === 'sentry';
/** The name of the run's reference SDK in the report. */
const refName = second ? 'the second reference SDK' : 'the reference SDK';
const here = path.dirname(fileURLToPath(import.meta.url));
const allowlist = JSON.parse(fs.readFileSync(path.join(here, 'parity-allowlist.json'), 'utf8'));

/** The reason that the allowlist gives for a difference, if it lists it. */
const allowed = (check) =>
  allowlist.find(
    (a) =>
      a.check === check &&
      (a.reference ?? 'reference') === referenceKind &&
      (!a.platform || a.platform === platform) &&
      (!a.replay || a.replay === replay),
  )?.reason;

/**
 * The checks that are info for the second reference SDK. It sends an action, a tap, a screen that replaces another and an HTTP
 * request only as a breadcrumb, with the next error or transaction or in
 * the replay. When no event comes after them, it did not send them, and
 * that does not show that it lost data.
 */
const SENTRY_LEVELS = {
  'walk-done': 'info',
  'custom-actions': 'info',
  screens: 'info',
  // Data that the second reference SDK did not send is a finding about
  // that SDK, not about Oodle: its presence checks are info. The first
  // reference SDK keeps them as must checks.
  'replay (reference)': 'info',
};
const levelOf = (check, level) => (second ? (SENTRY_LEVELS[check] ?? level) : level);

const SDKS = ['oodle', 'reference'];

// A long task of the forced block in the soak walk: at least this long, so
// a short long task near the block does not count for it.
const FORCED_MIN_MS = 300;
// How far its time can be from the action before the block. An SDK gives
// a long task the time of its start or of its end, and the block lasts
// 400 ms.
const FORCED_WINDOW_MS = 2000;
// The durations that each SDK gave the forced block, for the
// forced-long-task-ms measure.
const forcedMs = { oodle: [], reference: [] };

const events = readEvents(out, referenceKind);
const replaySegments = readReplay(out, referenceKind);
const sentry = second ? readSentry(out) : undefined;
const bySession = Object.fromEntries(SDKS.map((sdk) => [sdk, groupBy(events[sdk], (e) => e.session)]));
const replayBySession = Object.fromEntries(SDKS.map((sdk) => [sdk, groupBy(replaySegments[sdk], (s) => s.session)]));

// The launches of PROVIDER=both runs. Without launches.ndjson, the
// launches are the soak scenario actions that either SDK sent.
const bothProvider = second ? 'both-sentry' : 'both';
const bothLaunches = readLaunches(out).filter((l) => l.provider === bothProvider);
const launches = bothLaunches.map((l) => l.name);
// How each launch ran: which SDK started first (soak.sh ORDER) and the
// HTTP client of the app (FETCH: package:http, or a dart:io HttpClient).
// A difference in the launches of one kind only points at its path: the
// SDK that starts second wraps the HTTP client overrides and the error
// handlers of the first.
const variantOf = new Map(
  bothLaunches.filter((l) => l.order || l.fetch).map((l) => [l.name, [l.order, l.fetch && `${l.fetch} fetch`].filter(Boolean).join(' + ')]),
);
// The taps that CI made in each launch (soak.sh TAPS): what the app was
// given, as the stand-in API is for requests.
const tapsOf = new Map(bothLaunches.filter((l) => Array.isArray(l.taps)).map((l) => [l.name, l.taps]));
const tapsMissed = bothLaunches.flatMap((l) => l.taps_missed ?? []);
/**
 * The label of a tap: a name such as `InkWell ("Orders")` or
 * `InkWell(Orders)` gives `Orders`, and a bare label stays as it is.
 */
const tapLabel = (name) => /\("(.*)"\)$/.exec(String(name))?.[1] ?? /\((.+)\)$/.exec(String(name))?.[1] ?? String(name);
if (!launches.length) {
  const names = new Set();
  for (const sdk of SDKS) {
    for (const e of events[sdk]) if (e.type === 'action' && e.name?.startsWith('scenario:soak-')) names.add(e.name.slice(9));
  }
  launches.push(...[...names].sort());
}

/**
 * Results of each check: { level, labels, rows: [{ launch, oodle, reference, same }] }.
 * `labels` names the two values of a check that does not compare Oodle
 * with the reference SDK (for example Oodle with the app API).
 */
const results = new Map();
function compare(check, level, launch, oodle, reference, same = oodle === reference, labels = undefined) {
  if (!results.has(check)) results.set(check, { level: levelOf(check, level), labels, rows: [] });
  results.get(check).rows.push({ launch, oodle, reference, same });
}

// What the app really sent, as the stand-in app API got it. Where the
// two SDKs differ on requests, it shows which one is wrong.
const apiRequests = readApiRequests(out);
const apiByLaunch = groupBy(apiRequests, (r) => r.scenario);
const haveApiLog = apiRequests.length > 0;

/** The label of the run's reference SDK in a row that names its values. */
const refLabel = second ? 'second reference' : 'reference';

// The second reference SDK leaves the port out of the URLs that it
// records, so its requests are found by their path.
const isApiRequest = (e) => e.type === 'resource' && (/:4319\//.test(String(e.url)) || (e.sdk === 'sentry' && /^([a-z]+:\/\/[^/]+)?\/api\//.test(String(e.url))));

// Oodle's client spans, by their ids (trace id and span id).
const spans = readSpans(out);
const spanKey = (traceId, spanId) => `${traceId}-${spanId}`;
const spansById = groupBy(spans, (s) => spanKey(s.traceId, s.spanId));
const path0 = (url) => String(url).replace(/^[a-z]+:\/\/[^/]+/, '').replace(/\?.*$/, '');

/** The views of a launch in the order of their start, each with its last update. */
const viewsInOrder = (ev) => lastViewUpdates(ev).sort((a, b) => (a.start ?? 0) - (b.start ?? 0));
/** A view ends within this time of the start of the next one. */
const CHAIN_MS = 1000;
/**
 * The view at [i] is closed and ends when the next view starts: one
 * screen follows the other. Only the last view of a launch can be open
 * (the app was ended, or went on with it after a return).
 */
const chained = (views, i) =>
  i + 1 < views.length &&
  views[i].active === false &&
  Math.abs((views[i].start ?? 0) + (views[i].time_spent_ms ?? 0) - (views[i + 1].start ?? 0)) <= CHAIN_MS;
/**
 * The screens of a launch in order. A view of the same screen as the one
 * before is the same screen again: the reference SDK starts a new view
 * when the app returns from the background, and Oodle goes on with the
 * view that the app left.
 */
const screenOrder = (views) =>
  views
    .map((v) => v.screen)
    .filter((s, i, all) => i === 0 || s !== all[i - 1])
    .join(' > ');
/**
 * Long tasks, with tasks that start within 100 ms of each other counted
 * once. The reference SDK reports a block of the UI thread twice: from its
 * native code (a duration with a fraction of a millisecond) and from Dart.
 */
const LONG_TASK_SAME_MS = 100;
const longTasksOf = (ev) => {
  const out = [];
  for (const t of ev.filter((e) => e.type === 'long_task').sort((a, b) => a.ts - b.ts)) {
    if (out.length && t.ts - out.at(-1).ts <= LONG_TASK_SAME_MS) continue;
    out.push(t);
  }
  return out;
};

for (const launch of launches) {
  // Each SDK must have sent the action that marks the launch once.
  const session = {};
  const marks = {};
  for (const sdk of SDKS) {
    const found = events[sdk].filter((e) => e.type === 'action' && e.name === `scenario:${launch}`);
    marks[sdk] = found.length;
    session[sdk] = found.length === 1 ? found[0].session : undefined;
  }
  // A launch that the second reference SDK sent no data for is an info
  // finding about that SDK. Oodle's own checks (against the app API, the
  // CI taps and the expected replay) still run for the launch; the checks
  // that compare the two SDKs do not.
  const refMissing = second && marks.reference !== 1;
  if (second) {
    compare('launch-session', 'must', launch, marks.oodle, 1, marks.oodle === 1, ['Oodle', 'expected']);
    compare('launch-session (reference)', 'info', launch, marks.reference, 1, marks.reference === 1, [refLabel, 'expected']);
  } else {
    compare('launch-session', 'must', launch, marks.oodle, marks.reference, marks.oodle === 1 && marks.reference === 1);
  }
  // Without the session of the launch in both SDKs, the rest has nothing to compare.
  if (!session.oodle || (!session.reference && !refMissing)) continue;
  const of = (sdk) => (session[sdk] ? (bySession[sdk].get(session[sdk]) ?? []) : []);
  const per = (fn) => SDKS.map((sdk) => fn(of(sdk), sdk));
  const check = (name, level, fn) => {
    if (refMissing) return;
    const [oodle, reference] = per(fn);
    compare(name, level, launch, oodle, reference);
  };

  check('walk-done', 'must', (ev) => ev.some((e) => e.type === 'action' && e.name === `soak:done:${launch}`));
  check('custom-actions', 'must', (ev) =>
    tally(ev.filter((e) => e.type === 'action' && e.action_type === 'custom').map((e) => e.name)),
  );
  // The first reference SDK's Android plugin sends an error that the app
  // reports with the source `custom` as the source `source`. A soak walk
  // has no Dart error that the app does not catch, so its `source`
  // errors that are not crashes are the handled errors.
  const handled = (e) =>
    e.type === 'error' && (e.error_source === 'custom' || (e.sdk === 'reference' && e.error_source === 'source' && !e.is_crash));
  check('handled-errors', 'must', (ev) => tally(ev.filter(handled).map((e) => e.name)));
  check('crashes', 'must', (ev) => ev.filter((e) => e.type === 'error' && e.is_crash).length);
  const [oodleApi, referenceApi] = per((ev) => tally(ev.filter(isApiRequest).map((e) => path0(e.url))));
  if (haveApiLog) {
    // Each SDK against what the API got. Oodle must match it; a request
    // that the reference SDK lost is reported, and does not fail the run.
    const sent = apiByLaunch.get(launch) ?? [];
    const truth = tally(sent.map((r) => r.path));
    compare('api-requests', 'must', launch, oodleApi, truth, oodleApi === truth, ['Oodle', 'app API']);
    compare('api-requests (reference)', 'info', launch, referenceApi, truth, referenceApi === truth, [refLabel, 'app API']);
    // The trace that Oodle records for a request is the one that reached
    // the API, so the RUM resource links to the backend trace.
    const sentTraces = new Set(sent.flatMap((r) => r.traceparents.map((t) => t.split('-')[1])));
    const traced = of('oodle').filter((e) => isApiRequest(e) && e.trace);
    const unknown = traced.filter((e) => !sentTraces.has(e.trace)).length;
    compare('trace-link', 'must', launch, `${traced.length - unknown} of ${traced.length}`, `${traced.length} of ${traced.length}`, unknown === 0, [
      'Oodle traces that reached the API',
      'expected',
    ]);
    // The other way: each request with a sampled traceparent has its
    // trace on Oodle's resource. Without this check, trace-link passed
    // with "0 of 0" when Oodle recorded no trace at all. Oodle records the
    // trace of a traceparent that is already in the call too, so the
    // reference SDK's headers count.
    const sampled = sent.flatMap((r) => r.traceparents.map(parseTraceparent)).filter((t) => t?.sampled);
    const oodleTraces = new Set(traced.map((e) => e.trace));
    const recorded = sampled.filter((t) => oodleTraces.has(t.traceId)).length;
    compare('traced-requests', 'must', launch, `${recorded} of ${sampled.length}`, `${sampled.length} of ${sampled.length}`, recorded === sampled.length, [
      'sampled API traceparents that Oodle recorded',
      'expected',
    ]);
    // Each of them has an Oodle client span with the ids of the header,
    // so the backend's spans are its children, and with the session of
    // the launch. A trace that the reference SDK started gets a span too:
    // that SDK sends its span to its own backend.
    let withSpan = 0;
    let otherSession = 0;
    for (const t of sampled) {
      const found = spansById.get(spanKey(t.traceId, t.spanId)) ?? [];
      if (found.some((s) => s.session === session.oodle)) withSpan++;
      else if (found.length) otherSession++;
    }
    const spanText = `${withSpan} of ${sampled.length}${otherSession ? `, ${otherSession} on another session` : ''}`;
    compare('client-spans', 'must', launch, spanText, `${sampled.length} of ${sampled.length}`, withSpan === sampled.length, [
      'sampled API traceparents with an Oodle span on the session',
      'expected',
    ]);
  } else {
    compare('api-requests', 'must', launch, oodleApi, referenceApi);
  }
  if (tapsOf.has(launch)) {
    // Each tap reached the app through its touch handling, so Oodle must
    // report each, with the semantics label of the element. The reference
    // SDK (its RumUserActionDetector, example/lib/telemetry/reference.dart)
    // is reported against the same taps, and does not fail the run.
    const truth = tally(tapsOf.get(launch));
    const [oodleTaps, referenceTaps] = per((ev, sdk) =>
      tally(ev.filter((e) => e.type === 'action' && e.action_type === 'tap').map((e) => tapLabel(e.name))),
    );
    compare('taps', 'must', launch, oodleTaps, truth, oodleTaps === truth, ['Oodle', 'CI taps']);
    if (second) {
      // The second reference SDK names a tap by its widget path. It reads
      // a text label only when the app lets it send personal data, which
      // the fixture does not, as is the SDK's default. So only the number
      // of taps compares.
      const count = (t) => (t ? t.split(', ').reduce((n, x) => n + Number(/ x(\d+)$/.exec(x)?.[1] ?? 1), 0) : 0);
      compare('taps (reference)', 'info', launch, count(referenceTaps), count(truth), count(referenceTaps) === count(truth), [
        `${refLabel} taps`,
        'CI taps',
      ]);
    } else {
      compare('taps (reference)', 'info', launch, referenceTaps, truth, referenceTaps === truth, [refLabel, 'CI taps']);
    }
  }
  check('screens', 'must', (ev) => [...new Set(lastViewUpdates(ev).map((v) => v.screen))].sort().join(', '));
  check('views', 'info', (ev) => screenOrder(viewsInOrder(ev)));
  // Oodle closes each view when the next one starts, with the time on its
  // screen: a view that is not closed, or whose time runs past the start
  // of the next one, has a wrong time spent and wrong vitals. A
  // difference in the timestamps of one view also breaks the chain.
  const [oodleBreaks, referenceBreaks] = per((ev) => {
    const views = viewsInOrder(ev);
    const breaks = views.slice(0, -1).filter((_, i) => !chained(views, i));
    return breaks.map((v) => v.screen).join(', ') || 'none';
  });
  compare('view-chain', 'must', launch, oodleBreaks, 'none', oodleBreaks === 'none', [
    'Oodle: views not closed when the next started',
    'expected',
  ]);
  if (second) {
    // ANRs (Android) and app hangs (iOS) of the launch. The walk blocks the
    // UI isolate for less than either SDK's threshold, so both are usually
    // 0; a difference shows a false report.
    check('anr-hangs', 'info', (ev) => ev.filter((e) => e.type === 'error' && (e.error_source === 'anr' || e.error_source === 'app_hang')).length);
  } else {
    // The second reference SDK has no view time, no closed views and no
    // long tasks (it measures slow frames in transactions), so these
    // checks are for the first reference SDK only.
    // The reference SDK leaves about one view of a launch open, or closes
    // it late, with the time of the next screens in it.
    compare('view-chain (reference)', 'info', launch, referenceBreaks, 'none', referenceBreaks === 'none', [
      'reference: views not closed when the next started',
      'expected',
    ]);
    check('long-tasks', 'info', (ev) => longTasksOf(ev).length);
  }

  // The walk blocks the UI isolate for 400 ms just after the action
  // "soak:long-task:<launch>" (example/lib/soak.dart). Each SDK must
  // report a long task for it. Other long tasks do not tell which SDK is
  // right: an SDK can also report the isolate paused in the background,
  // and blocks near the threshold give either result.
  const [oodleForced, referenceForced] = per((ev, sdk) => {
    const mark = ev.find((e) => e.type === 'action' && e.name === `soak:long-task:${launch}`);
    if (!mark) return 'no mark';
    const hit = ev.find(
      (e) => e.type === 'long_task' && (e.duration_ms ?? 0) >= FORCED_MIN_MS && Math.abs(e.ts - mark.ts) <= FORCED_WINDOW_MS,
    );
    if (hit) forcedMs[sdk].push(hit.duration_ms);
    return hit ? 'reported' : 'none';
  });
  compare('forced-long-task', 'must', launch, oodleForced, 'reported', oodleForced === 'reported', ['Oodle', 'expected']);
  if (!second) {
    compare('forced-long-task (reference)', 'info', launch, referenceForced, 'reported', referenceForced === 'reported', [
      'reference',
      'expected',
    ]);
  }

  // Time on each screen. The views of the two SDKs are paired in the order
  // of their start, and a pair counts only when both views are chained
  // (closed when the next view started). A view still open at the end of
  // the launch has the time of the last update that the SDK sent before
  // the app was ended or paused: that time tells when the SDK sent, not
  // how long the screen was on. A view that the reference SDK did not
  // close, or closed late (view-chain (reference)), has no time to compare.
  // Equal when within 1 s or 15%.
  if (!second) {
    const [oodleViews, referenceViews] = per(viewsInOrder);
    const oodleTime = {};
    const referenceTime = {};
    let left = 0;
    for (let i = 0; i < Math.min(oodleViews.length, referenceViews.length); i++) {
      if (oodleViews[i].screen !== referenceViews[i].screen) break;
      if (!chained(oodleViews, i) || !chained(referenceViews, i)) {
        left++;
        continue;
      }
      const screen = oodleViews[i].screen;
      oodleTime[screen] = (oodleTime[screen] ?? 0) + (oodleViews[i].time_spent_ms ?? 0);
      referenceTime[screen] = (referenceTime[screen] ?? 0) + (referenceViews[i].time_spent_ms ?? 0);
    }
    const screens = [...new Set([...Object.keys(oodleTime), ...Object.keys(referenceTime)])].sort();
    const close = screens.every((s) => {
      const a = oodleTime[s] ?? 0;
      const b = referenceTime[s] ?? 0;
      return Math.abs(a - b) <= Math.max(1000, 0.15 * Math.max(a, b));
    });
    const fmt = (t) => screens.map((s) => `${s} ${Math.round((t[s] ?? 0) / 100) / 10}s`).join(', ');
    const note = left ? ` (${left} views left out)` : '';
    compare('time-spent', 'info', launch, fmt(oodleTime) + note, fmt(referenceTime) + note, close);
  }

  const [oodleReplay, referenceReplay] = SDKS.map((sdk) => (session[sdk] ? (replayBySession[sdk].get(session[sdk]) ?? []) : []));
  // Each SDK against what the run expects: a replay with a full snapshot
  // when replay is on, and none when it is off. Each SDK has its own
  // check, so an allowlist entry for one SDK does not hide the other.
  const has = (segs) => (segs.length === 0 ? 'none' : segs.some((s) => s.full) ? 'full snapshot' : 'no full snapshot');
  const expected = replay === 'on' ? 'full snapshot' : 'none';
  compare('replay', 'must', launch, has(oodleReplay), expected, has(oodleReplay) === expected, ['Oodle', 'expected']);
  // The second reference SDK records a video: a segment with its meta
  // event counts as a full snapshot.
  compare('replay (reference)', 'must', launch, has(referenceReplay), expected, has(referenceReplay) === expected, [refLabel, 'expected']);
}

// A tap that CI could not make (no tap tool, or no element with the
// label): the run then checks fewer taps than it should.
if (tapsOf.size) {
  const made = [...tapsOf.values()].reduce((n, t) => n + t.length, 0);
  compare('taps-made', 'must', 'all', `${made} of ${made + tapsMissed.length}`, tally(tapsMissed) || '–', tapsMissed.length === 0, [
    'taps that CI made',
    'not made',
  ]);
}
// Launches whose app process ended before CI measured it (soak.sh
// app_ended): a crash, often one of the device. Each SDK reports a crash
// that it saw at the next start (the crashes check); this row names the
// launches.
const ended = bothLaunches.filter((l) => l.app_ended === true).map((l) => l.name);
compare('app-ended', 'info', 'all', ended.length, 0, ended.length === 0, [ended.join(', ') || 'launches whose app ended', 'expected']);
// Over the whole run: an event that arrives twice counts twice.
const dupes = Object.fromEntries(SDKS.map((sdk) => [sdk, events[sdk].length - new Set(events[sdk].map((e) => e.id)).size]));
// The second reference SDK's rows come from its items: an error or a
// transaction that the collector stored twice.
if (second) dupes.reference = sentry.ids.length - new Set(sentry.ids).size;
compare('no-duplicates', 'must', 'all', dupes.oodle, dupes.reference, dupes.oodle === 0 && dupes.reference === 0);
if (second) {
  // A replay segment number that came twice. The second reference SDK on
  // Android can send segment 0 twice at the start of the app: first a
  // short one, before the app set its tags, then one with a longer time
  // range. That is the SDK's own behavior, so it is reported and does not
  // fail the run.
  const again = sentry.segmentIds.length - new Set(sentry.segmentIds).size;
  compare('replay-segments-again (reference)', 'info', 'all', again, 0, again === 0, [`${refLabel} segments stored twice`, 'expected']);
}
// The reference SDK opens a session at launch for its `ApplicationLaunch`
// view. The sign-in of the fixture stops that session, so each launch
// gives it one more session, with only that view (and its vitals). Oodle
// starts no session before the first activity, so a stop before it ends
// nothing. An app that does not stop the session gets one session per
// launch from each SDK, so these sessions are not counted.
const LAUNCH_VIEW = 'ApplicationLaunch';
const launchOnly = (ev) => ev.every((e) => e.type === 'vital' || (e.type === 'view' && e.screen === LAUNCH_VIEW));
const sessionCount = (sdk) => [...bySession[sdk].values()].filter((ev) => !launchOnly(ev)).length;
// The second reference SDK's sessions are its release health sessions,
// which its native SDK keeps: a session ends after 30 s in the
// background, not at a sign-in, so it gives fewer than Oodle.
compare('sessions', 'info', 'all', sessionCount('oodle'), second ? sentry.sessions.length : sessionCount('reference'));
// Two SDKs that each add a traceparent give a request two of them, which a
// backend can reject or read as the wrong trace. Each request must carry
// at most one.
if (haveApiLog) {
  const ours = new Set(launches);
  const sent = apiRequests.filter((r) => ours.has(r.scenario));
  const doubled = sent.filter((r) => r.traceparents.length > 1);
  const example = doubled[0] ? `${doubled[0].path}: ${doubled[0].traceparents.join(', ')}` : '';
  compare('one-traceparent', 'must', 'all', `${doubled.length} of ${sent.length}`, example || '0', doubled.length === 0, [
    'requests with more than one traceparent',
    'first',
  ]);
  // A span of a request to the API has the ids of a traceparent that the
  // API got. Other ids are a span that no backend span joins.
  const reached = new Set(apiRequests.flatMap((r) => r.traceparents.map(parseTraceparent)).filter(Boolean).map((t) => spanKey(t.traceId, t.spanId)));
  const apiSpans = spans.filter((s) => /:4319\//.test(String(s.url)));
  const stray = apiSpans.filter((s) => !reached.has(spanKey(s.traceId, s.spanId)));
  compare('span-ids', 'must', 'all', `${stray.length} of ${apiSpans.length}`, '0', stray.length === 0, [
    'Oodle spans with ids that did not reach the API',
    'expected',
  ]);
  // The collector stores a trace body again when it comes again (only
  // /v1/rum/ingest is stored once), so a span sent again is a duplicate
  // in the backend. It is reported, and does not fail the run.
  const again = [...spansById.values()].filter((list) => list.length > 1).length;
  compare('spans-sent-again', 'info', 'all', again, 0, again === 0, ['Oodle spans stored more than once', 'expected']);
}
// The durations of the forced block (400 ms) are a measure, not a check:
// the median, then the lowest and highest, in ms. They show how near each
// SDK's long tasks are to the true block.
const spread = (ms) => (ms.length ? `${Math.round(median(ms))} (${Math.round(Math.min(...ms))}…${Math.round(Math.max(...ms))})` : 'none');
compare('forced-long-task-ms', 'info', 'all', spread(forcedMs.oodle), spread(forcedMs.reference), true);
// Replay size is a measure, not a check: cost.mjs compares bytes on the wire.
// The second reference SDK's replay is a video: its size is the recording
// and the video, as it sent them.
const replayKb = (sdk) => Math.round(replaySegments[sdk].reduce((n, s) => n + (s.wire_bytes ?? s.bytes), 0) / 1024);
if (replay === 'on') compare(second ? 'replay-kb (decoded; video)' : 'replay-kb (decoded)', 'info', 'all', replayKb('oodle'), replayKb('reference'), true);

// The report.
const summary = [];
let failed = 0;
const variants = tally([...variantOf.values()]);
const tapCount = [...tapsOf.values()].reduce((n, t) => n + t.length, 0);
const runInfo = [variants, tapsOf.size ? `${tapCount} taps by CI` : ''].filter(Boolean).join('; ');
const lines = [
  `## RUM parity: Oodle and ${refName} (${platform}, replay ${replay}, ${launches.length} launches${runInfo ? `: ${runInfo}` : ''})`,
  '',
  '| Check | Level | Result | Differs in | Example (Oodle / reference, unless named) |',
  '|---|---|---|---|---|',
];
for (const [name, { level, labels, rows }] of results) {
  const differ = rows.filter((r) => !r.same);
  const reason = differ.length ? allowed(name) : undefined;
  const fails = differ.length > 0 && !reason && (level === 'must' || strict);
  if (fails) failed++;
  const result = differ.length === 0 ? 'same' : reason ? `allowed: ${reason}` : fails ? '**FAIL**' : 'differs';
  // The first difference, or for a measure, its values.
  const ex = differ[0] ?? (level === 'info' && rows.length === 1 ? rows[0] : undefined);
  const where = ex && variantOf.has(ex.launch) ? `${ex.launch} (${variantOf.get(ex.launch)})` : ex?.launch;
  const example = !ex
    ? ''
    : labels
      ? `${where}: ${labels[0]} \`${ex.oodle}\` / ${labels[1]} \`${ex.reference}\``
      : `${where}: \`${ex.oodle}\` / \`${ex.reference}\``;
  // The launches that differ, by kind, when the launches had more than one.
  const byOrder = new Set(variantOf.values()).size > 1 && differ.length ? ` (${tally(differ.map((r) => variantOf.get(r.launch) ?? 'unknown'))})` : '';
  lines.push(`| ${name} | ${level} | ${result} | ${differ.length} of ${rows.length}${byOrder} | ${example.replace(/\|/g, '\\|')} |`);
  summary.push({ check: name, level, differ: differ.length, of: rows.length, result, examples: differ.slice(0, 5) });
  console.log(`${fails ? 'FAIL' : differ.length ? 'diff' : 'ok  '} ${name}: differs in ${differ.length} of ${rows.length}${ex ? ` (${example})` : ''}`);
}
if (!launches.length) {
  failed++;
  lines.push('', 'No soak launches found.');
  console.log('FAIL no soak launches found');
}
fs.writeFileSync(path.join(out, 'parity.json'), JSON.stringify({ platform, replay, reference: referenceKind, launches: launches.length, checks: summary }, null, 2));
writeReport(out, 'parity.md', lines.join('\n') + '\n');
if (failed) {
  console.error(`\n${failed} parity check(s) failed`);
  process.exit(1);
}
console.log('\nall parity checks passed');
