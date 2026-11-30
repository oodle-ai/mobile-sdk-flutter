#!/usr/bin/env node
// Replays the rrweb event streams that the Dart replay tests write, with
// rrweb's own Replayer, and checks the DOM that results. The Oodle player
// is rrweb, so a stream that rrweb replays to the wrong DOM is a replay
// that the player shows wrong.
//
// Usage: node rrweb-check.mjs <directory>
//
// Each *.json file in the directory is one of:
// - an array of rrweb events: it must replay without an error;
// - an object with these fields:
//   - events: the rrweb events of a capture chain (a full snapshot, then
//     mutations);
//   - expected (optional): the events of a fresh full snapshot of the last
//     screen of the chain. The chain must replay to the same DOM, without
//     the rrweb ids;
//   - contains, notContains (optional): strings that the replayed body
//     must or must not hold;
//   - divs (optional): the number of <div> elements in the replayed body;
//   - counts (optional): { "<string>": n } occurrences in the body.
//
// The pinned rrweb-snapshot is the version of the Oodle frontend
// (package.json overrides).
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { JSDOM } from 'jsdom';

const dir = process.argv[2];
if (!dir) {
  console.error('usage: node rrweb-check.mjs <directory of *.json>');
  process.exit(2);
}

// rrweb reads the browser globals at load and at replay. jsdom gives them;
// they must be in place before rrweb loads.
const dom = new JSDOM('<!doctype html><html><head></head><body></body></html>', {
  pretendToBeVisual: true,
  url: 'http://localhost/',
});
const { window } = dom;
for (const key of Object.getOwnPropertyNames(window)) {
  if (key in globalThis) continue;
  try {
    globalThis[key] = window[key];
  } catch {
    // A read-only global of Node stays as it is.
  }
}
globalThis.window = window;
globalThis.document = window.document;

const { Replayer } = await import('rrweb');

/** Plays the events with rrweb's own replayer and returns the body markup. */
function play(events) {
  // jsdom does not implement scrolling, and rrweb scrolls the replay
  // iframe on every full snapshot; jsdom reports that through
  // console.error. rrweb's own warnings go to console.warn.
  const quiet = console.error;
  const warn = console.warn;
  const warnings = [];
  console.error = () => {};
  console.warn = (...args) => warnings.push(args.map(String).join(' '));
  const container = document.createElement('div');
  document.body.appendChild(container);
  try {
    // jsdom has no iframe.sandbox, so rrweb's sandbox check cannot pass
    // here. UNSAFE_replayCanvas turns that check off; a browser does not
    // need it.
    const replayer = new Replayer(events, {
      root: container,
      showWarning: true,
      mouseTail: false,
      UNSAFE_replayCanvas: true,
    });
    replayer.pause(events[events.length - 1].timestamp - events[0].timestamp + 1);
    const html = replayer.iframe.contentDocument.body.innerHTML;
    replayer.destroy();
    return { html, warnings };
  } finally {
    container.remove();
    console.error = quiet;
    console.warn = warn;
  }
}

/** Strips rrweb ids so two renders of the same screen compare equal. */
function normalize(html) {
  return html.replace(/\s*rr_\w+="[^"]*"/g, '');
}

function count(haystack, needle) {
  let n = 0;
  for (let i = haystack.indexOf(needle); i >= 0; i = haystack.indexOf(needle, i + needle.length)) n++;
  return n;
}

function check(name, fixture) {
  const errors = [];
  const spec = Array.isArray(fixture) ? { events: fixture } : fixture;
  const events = spec.events;
  if (!Array.isArray(events) || events.length === 0) return ['no events'];
  if (events[0].type !== 4 || events[1]?.type !== 2) {
    errors.push('the stream does not start with Meta and a full snapshot');
  }
  const { html, warnings } = play(events);
  for (const w of warnings) errors.push(`rrweb warning: ${w}`);
  const replayed = normalize(html);
  if (spec.expected) {
    const expected = normalize(play(spec.expected).html);
    if (replayed !== expected) {
      let at = 0;
      while (at < replayed.length && replayed[at] === expected[at]) at++;
      const from = Math.max(0, at - 120);
      errors.push(
        `replayed DOM differs from a fresh full snapshot at character ${at}\n` +
          `  replayed: …${replayed.slice(from, at + 200)}\n` +
          `  expected: …${expected.slice(from, at + 200)}`,
      );
    }
  }
  for (const s of spec.contains ?? []) {
    if (!html.includes(s)) errors.push(`body does not contain ${JSON.stringify(s.slice(0, 80))}`);
  }
  for (const s of spec.notContains ?? []) {
    if (html.includes(s)) errors.push(`body contains ${JSON.stringify(s.slice(0, 80))}`);
  }
  if (typeof spec.divs === 'number') {
    const divs = count(replayed, '<div');
    if (divs !== spec.divs) errors.push(`body has ${divs} divs, expected ${spec.divs}`);
  }
  for (const [needle, n] of Object.entries(spec.counts ?? {})) {
    const found = count(html, needle);
    if (found !== n) errors.push(`body has ${found} of ${JSON.stringify(needle)}, expected ${n}`);
  }
  return errors;
}

const files = readdirSync(dir)
  .filter((f) => f.endsWith('.json') && statSync(join(dir, f)).isFile())
  .sort();
if (files.length === 0) {
  console.error(`no *.json files in ${dir}; run the Dart replay tests first`);
  process.exit(1);
}
let failed = 0;
for (const f of files) {
  let errors;
  try {
    errors = check(f, JSON.parse(readFileSync(join(dir, f), 'utf8')));
  } catch (e) {
    errors = [`replay failed: ${e?.stack ?? e}`];
  }
  if (errors.length) {
    failed++;
    console.log(`FAIL ${f}`);
    for (const e of errors) console.log(`  ${e}`);
  } else {
    console.log(`ok   ${f}`);
  }
}
console.log(`${files.length - failed}/${files.length} passed`);
process.exit(failed ? 1 : 0);
