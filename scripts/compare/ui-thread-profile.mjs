#!/usr/bin/env node
// Summarizes the time on the thread that runs Dart from macOS `sample`
// files of the iOS app (scripts/compare/soak.sh SAMPLE_DIR), per SDK: the
// Flutter UI thread (io.flutter.1.ui), or the main thread when the engine
// runs Dart there (the default of recent Flutter versions). The cost run
// gives only the CPU time of the thread; this shows which native code
// runs on it. The Dart VM runs the Dart code itself, so its frames do not
// name the Dart functions, but a call to native code (an SDK's plugin, a
// file write) shows with its name.
//
// Usage: ui-thread-profile.mjs --dir <sample dir> [--top 12]
// The files are named <scenario name>.txt, as soak-<provider>-<replay>-r<round>-<n>.txt.
// Prints a Markdown section.
import fs from 'node:fs';
import path from 'node:path';

const UI_THREAD = /: io\.flutter\.\d+\.ui\s*$/;
const MAIN_THREAD = /DispatchQueue_1: com\.apple\.main-thread/;
const THREAD = /^\s{4}\d+ Thread_/;
// "    +   ! 1718 __CFRunLoopServiceMachPort  (in CoreFoundation) + 156  [0x...]"
const NODE = /^(\s{4}[ +!:|]*)(\d+) (.+?)  \(in ([^)]+)\)/;
// The thread waits for work here.
const IDLE = new Set(['__CFRunLoopServiceMachPort']);

/** The nodes of the thread that runs Dart in one sample file: {depth, count, symbol, image}. */
export function uiThreadNodes(text) {
  const lines = text.split('\n');
  let start = lines.findIndex((l) => THREAD.test(l) && UI_THREAD.test(l));
  if (start < 0) start = lines.findIndex((l) => THREAD.test(l) && MAIN_THREAD.test(l));
  if (start < 0) return null;
  const total = Number(lines[start].trim().split(' ')[0]);
  const nodes = [];
  for (let i = start + 1; i < lines.length && !THREAD.test(lines[i]); i++) {
    const m = NODE.exec(lines[i]);
    if (m) nodes.push({ depth: m[1].length, count: Number(m[2]), symbol: m[3].trim(), image: m[4] });
  }
  return { total, nodes };
}

/**
 * Busy samples and the samples of each frame, a frame counted once on a
 * path (recursion). A frame's samples include the frames it calls.
 */
export function summarize({ total, nodes }) {
  let idle = 0;
  const frames = new Map();
  const stack = [];
  for (const n of nodes) {
    while (stack.length && stack[stack.length - 1].depth >= n.depth) stack.pop();
    const onPath = stack.some((s) => s.symbol === n.symbol);
    stack.push(n);
    if (IDLE.has(n.symbol)) idle += n.count;
    if (onPath) continue;
    const key = `${n.symbol} (${n.image})`;
    frames.set(key, (frames.get(key) ?? 0) + n.count);
  }
  return { total, busy: total - idle, frames };
}

/**
 * The names of the images in the app bundle (Runner.app), from the
 * "Binary Images" list of a sample file: the app binary, the Dart code
 * (App), the Flutter engine and the frameworks of the plugins, the SDKs
 * too. Plugins can be linked into the app binary or come as frameworks
 * of their own, so the bundle path tells them from the system images.
 */
export function appImages(text) {
  const names = new Set();
  const at = text.indexOf('Binary Images:');
  if (at < 0) return names;
  for (const line of text.slice(at).split('\n')) {
    const m = /\s(\/\S+\.app\/\S+)\s*$/.exec(line);
    if (m) names.add(path.basename(m[1]));
  }
  return names;
}

function providerOf(file) {
  return /^soak-(both-sentry|[a-z]+)-/.exec(path.basename(file))?.[1] ?? 'unknown';
}

export function report(dir, top = 12) {
  const files = fs.existsSync(dir) ? fs.readdirSync(dir).filter((f) => f.endsWith('.txt')).sort() : [];
  const byProvider = new Map();
  const images = new Set();
  for (const f of files) {
    const text = fs.readFileSync(path.join(dir, f), 'utf8');
    for (const name of appImages(text)) images.add(name);
    const parsed = uiThreadNodes(text);
    if (!parsed) continue;
    const s = summarize(parsed);
    if (s.busy <= 0) continue;
    const p = byProvider.get(providerOf(f)) ?? { files: 0, shares: new Map() };
    p.files += 1;
    // The share of each frame in the busy samples of this launch. The
    // real rate of `sample` changes (in one run, 8378 and 135081 samples
    // in the same 19 s), so a launch gives shares, not times, and each
    // launch has the same weight.
    for (const [k, v] of s.frames) {
      if (v >= s.total) continue;
      p.shares.set(k, (p.shares.get(k) ?? 0) + Math.min(v, s.busy) / s.busy);
    }
    byProvider.set(providerOf(f), p);
  }
  const out = ['### UI thread samples (iOS)', ''];
  if (byProvider.size === 0) {
    out.push('No sample of the thread that runs Dart.');
    return out.join('\n') + '\n';
  }
  out.push(
    'From macOS `sample` during the walk, in a pass of its own after the cost rounds: the sampler slows the app, so these launches are not in the table above. The real rate of `sample` changes from launch to launch, so this section names the native code on the thread that runs Dart (the UI thread, or the main thread when the engine runs Dart there) but does not measure its time: the CPU time of the threads is in the table above. Each row gives the mean share of a frame in the busy samples of a launch (samples not waiting for work); a frame includes the frames that it calls. Only frames of the images in the app bundle are listed: they include the native code of the SDKs. The walk blocks the UI isolate for 400 ms in a busy loop for the forced long task, with each SDK.',
  );
  const app = { test: (image) => images.has(image) };
  for (const [p, s] of byProvider) {
    const rows = [...s.shares]
      .filter(([k, v]) => v > 0 && app.test(/\(([^()]+)\)$/.exec(k)?.[1] ?? ''))
      .map(([k, v]) => [k, v / s.files])
      .sort((a, b) => b[1] - a[1])
      .slice(0, top);
    out.push('', `**${p}** (${s.files} launches): the frames of the app bundle with the most samples`, '');
    if (rows.length === 0) {
      out.push('None.');
      continue;
    }
    out.push('| Share of busy | Frame |', '|---|---|');
    for (const [k, v] of rows) {
      const share = v * 100 >= 0.1 ? `${(v * 100).toFixed(1)}%` : '<0.1%';
      out.push(`| ${share} | \`${k.replace(/ \([^()]+\)$/, '').replace(/\|/g, '\\|').slice(0, 160)}\` |`);
    }
  }
  return out.join('\n') + '\n';
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const arg = (name, fallback) => {
    const i = process.argv.indexOf(`--${name}`);
    return i > 0 ? process.argv[i + 1] : fallback;
  };
  process.stdout.write(report(arg('dir', '.'), Number(arg('top', 12))));
}
