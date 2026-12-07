#!/usr/bin/env node
// Line charts of CPU and memory over time, from the series.ndjson that
// soak.sh writes with SERIES_S.
//
// Usage: series.mjs --out series.html [--reference-name <name>]
//          [--second-name <name>] <series.ndjson> ...
// CPU is the share of one core between two readings (it can be over 100%).
// series.hbs is the page. Handlebars comes from tool/ (npm ci there first).
import fs from 'node:fs';
import { createRequire } from 'node:module';

const Handlebars = createRequire(new URL('../../tool/package.json', import.meta.url))('handlebars');
const page = Handlebars.compile(fs.readFileSync(new URL('series.hbs', import.meta.url), 'utf8'));

const args = process.argv.slice(2);
const take = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i < 0 ? fallback : args.splice(i, 2)[1];
};
const out = take('out', 'series.html');
const reference = take('reference-name', 'Reference SDK');
const second = take('second-name', 'Second reference SDK');
const samples = args.flatMap((f) => fs.readFileSync(f, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)));
if (!samples.length) throw new Error('No readings given');

const SDKS = [
  ['none', 'No SDK', '#9aa0a6'],
  ['reference', reference, '#7b4fc9'],
  ['both', `${reference} + Oodle`, '#d97706'],
  ['oodle', 'Oodle only', '#1f6feb'],
  ['sentry', second, '#0f9d8a'],
  ['both-sentry', `${second} + Oodle`, '#c2415b'],
];
const rate = (get) => (s, prev) => {
  if (!prev || typeof get(s) !== 'number' || typeof get(prev) !== 'number' || s.t_s <= prev.t_s) return null;
  return (get(s) - get(prev)) / (s.t_s - prev.t_s) / 10;
};
const SIGNALS = [
  ['CPU, all threads (% of one core)', rate((s) => s.cpu_ms)],
  // Empty when the engine runs Dart on the main thread.
  ['UI thread CPU (% of one core)', rate((s) => s.threads?.ui)],
  ['Main thread CPU (% of one core)', rate((s) => s.threads?.main)],
  ['Memory (MB)', (s) => (typeof s.mem_kb === 'number' ? s.mem_kb / 1024 : null)],
];
const [W, H, LEFT, BOTTOM] = [720, 240, 44, 28];

/** What series.hbs draws for one signal, or null with no readings of it. */
function chart(title, value, rows) {
  const series = SDKS.map(([id, name, color]) => {
    const own = rows.filter((r) => r.provider === id).sort((a, b) => a.t_s - b.t_s);
    const points = own.map((s, i) => [s.t_s, value(s, own[i - 1])]).filter(([, v]) => v !== null);
    return { name, color, points };
  }).filter((l) => l.points.length);
  if (!series.length) return null;
  const end = Math.max(...series.flatMap((l) => l.points.map(([t]) => t)));
  const max = Math.max(...series.flatMap((l) => l.points.map(([, v]) => v)), 1) * 1.05;
  const x = (t) => LEFT + (t / end) * (W - LEFT - 8);
  const y = (v) => H - BOTTOM - (v / max) * (H - BOTTOM - 8);
  const ticks = [0, 1, 2, 3, 4].map((i) => {
    const v = (max * i) / 4;
    const t = (end * i) / 4;
    return {
      y: y(v),
      valueY: y(v) + 4,
      value: max < 10 ? v.toFixed(1) : Math.round(v),
      x: x(t),
      minutes: Math.round(t / 6) / 10,
      anchor: i === 4 ? 'end' : 'middle',
    };
  });
  const lines = series.map((l) => ({ ...l, points: l.points.map(([t, v]) => `${x(t).toFixed(1)},${y(v).toFixed(1)}`).join(' ') }));
  return { title, ticks, lines };
}

const platforms = [...new Set(samples.map((s) => s.platform))].map((p) => {
  const rows = samples.filter((s) => s.platform === p);
  return { name: p === 'ios' ? 'iOS' : 'Android', charts: SIGNALS.map(([title, value]) => chart(title, value, rows)).filter(Boolean) };
});
fs.writeFileSync(
  out,
  page({ platforms, width: W, height: H, left: LEFT, right: W - 8, valueX: LEFT - 6, timeY: H - 8 }),
);
