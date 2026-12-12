#!/usr/bin/env node
// Reads the cases of crash-reporters.sh and says which SDK reported each
// crash and block. Writes <out>/report.md.
//
// A case fails the run when
//   - Oodle, when it runs, has no report of the crash, block or Dart error
//     (a Dart error does not end the app, so its report is not a crash), or
//   - another SDK has its report in the same start order without Oodle,
//     and not with it, or has more crash reports with Oodle than without.
//     One crash report is never an extra one: the run without Oodle can
//     lose its report by chance.
// The SDKs are `oodle`, `reference` (the reference SDK) and `sentry` (the
// second reference SDK).
// scripts/compare/crash-reporters-allowlist.json lists the failures that
// are known, each with its reason. An entry with `after` applies only when
// that SDK started before the one that failed. An entry with `failure`
// applies only to that failure (`extra-report`), so it does not hide a
// lost report. A case that did not do its
// crash or block (the app did not get its scenario, or a crash did not end
// it) fails too: its result says nothing.
//
// crash-reporters.sh runs a failed case again, once. A case that then
// only has reports of other SDKs that were lost with Oodle runs again
// some more times (<out>/lost-cases.txt). The last line of a case in
// cases.ndjson is its result. The failed cases go to
// <out>/failed-cases.txt, and the report lists the failures of the first
// attempt (<out>/first-failures.txt).
//
// Usage: check-crash-reporters.mjs --out <dir of crash-reporters.sh> [--first]
//   --first: failed cases run again after this check, so a report with
//   failures does not go to the job summary.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { DART_ERROR_MESSAGE, flag, outDir, readNdjson } from '../ci/collector-lib.mjs';

const out = outDir();
const here = path.dirname(fileURLToPath(import.meta.url));
const allowlist = JSON.parse(fs.readFileSync(path.join(here, 'crash-reporters-allowlist.json'), 'utf8'));

/**
 * The crash, block and Dart error reports of each SDK in a case:
 * { fatal, dart, text }.
 */
const reportsOf = {
  oodle: (dir) =>
    readNdjson(path.join(dir, 'events.ndjson'))
      .filter((e) => e.event_type === 'error')
      .map((e) => ({
        fatal: e.error_is_crash === 1,
        dart: String(e.exception_message).includes(DART_ERROR_MESSAGE),
        block: ['anr', 'app_hang'].includes(e.error_source),
        text: `${e.error_source} ${e.exception_type}`,
      }))
      .filter((r) => r.fatal || r.dart || r.block),
  reference: (dir) =>
    readNdjson(path.join(dir, 'reference-events.ndjson'))
      .filter((e) => e.type === 'error')
      .map((e) => ({
        fatal: !!e.error?.is_crash,
        dart: String(e.error?.message).includes(DART_ERROR_MESSAGE),
        block: /hang|anr|not responding/i.test(`${e.error?.category} ${e.error?.message}`),
        text: `${e.error?.category ?? e.error?.source} ${e.error?.type ?? ''}`.trim(),
      }))
      .filter((r) => r.fatal || r.dart || r.block),
  sentry: (dir) => {
    const events = readNdjson(path.join(dir, 'sentry-events.ndjson')).filter((e) => e.type === 'event' && e.payload);
    // An event sent again keeps its event_id, and the server stores it once.
    return [...new Map(events.map((e) => [e.event_id, e.payload])).values()].flatMap((e) => {
      const value = e.exception?.values?.at(-1);
      if (!value) return [];
      const mechanism = value.mechanism?.type ?? '';
      const block = /hang|anr|notresponding|not responding/i.test(`${mechanism} ${value.type}`);
      const fatal = e.level === 'fatal';
      const dart = String(value.value).includes(DART_ERROR_MESSAGE);
      return fatal || block || dart || value.mechanism?.handled === false
        ? [{ fatal, dart, block, text: `${mechanism} ${value.type}` }]
        : [];
    });
  },
};

// A case that ran again keeps its place in the table, with its last result.
const results = new Map(readNdjson(path.join(out, 'cases.ndjson')).map((c) => [`${c.kind} ${c.order}`, c]));
const cases = [...results.values()].map((c) => {
  const dir = path.join(out, c.kind, c.order);
  const sdks = c.order.split(',');
  return { ...c, sdks, reports: Object.fromEntries(sdks.map((s) => [s, reportsOf[s](dir)])) };
});

const isBlock = (kind) => kind === 'hang' || kind === 'fatal-hang';
/** True when the SDK has a report that fits the case. */
function reported(c, sdk) {
  // The second reference SDK marks an uncaught Dart error as fatal.
  if (c.kind === 'dart') return c.reports[sdk].some((r) => r.dart && (sdk !== 'oodle' || !r.fatal));
  // A block that ends must give a report that is not a crash. A block that
  // the app never came back from can be a crash report or a block report.
  if (c.kind === 'hang') return c.reports[sdk].some((r) => !r.fatal);
  if (c.kind === 'fatal-hang') return c.reports[sdk].length > 0;
  return c.reports[sdk].some((r) => r.fatal);
}

const failures = [];
const failed = new Set();
/** Failed cases with a failure that is not a lost report of another SDK. */
const notOnlyLost = new Set();
function addFailure(c, line, type) {
  failures.push(line);
  failed.add(`${c.kind} ${c.order}`);
  if (type !== 'lost-report') notOnlyLost.add(`${c.kind} ${c.order}`);
}
const known = [];
function fail(c, sdk, why, type) {
  const entry = allowlist.find(
    (a) =>
      a.platform === c.platform &&
      a.kind === c.kind &&
      a.sdk === sdk &&
      (!a.failure || a.failure === type) &&
      (!a.after || (c.sdks.includes(a.after) && c.sdks.indexOf(a.after) < c.sdks.indexOf(sdk))),
  );
  const line = `${c.kind} [${c.order}]: ${sdk} ${why}`;
  if (entry) known.push(`${line} (known: ${entry.reason})`);
  else addFailure(c, line, type);
}

for (const c of cases) {
  const shouldEnd = c.kind !== 'dart' && c.kind !== 'hang';
  if (!c.armed || (shouldEnd ? !c.ended : c.ended)) {
    addFailure(c, `${c.kind} [${c.order}]: the case did not run as it must (armed=${c.armed}, ended=${c.ended})`);
    continue;
  }
  if (c.sdks.includes('oodle') && !reported(c, 'oodle')) fail(c, 'oodle', 'has no report', 'no-report');
  if (!c.sdks.includes('oodle')) continue;
  const without = c.sdks.filter((s) => s !== 'oodle').join(',');
  const control = cases.find((x) => x.kind === c.kind && x.order === without);
  if (!control) continue;
  for (const sdk of control.sdks) {
    if (reported(control, sdk) && !reported(c, sdk)) fail(c, sdk, 'has its report without Oodle, and not with it', 'lost-report');
    const crashes = (x) => x.reports[sdk].filter((r) => (c.kind === 'dart' ? r.dart : r.fatal)).length;
    if (!isBlock(c.kind) && crashes(c) > Math.max(crashes(control), 1)) {
      fail(c, sdk, `has ${crashes(c)} ${c.kind === 'dart' ? 'error' : 'crash'} reports with Oodle, ${crashes(control)} without`, 'extra-report');
    }
  }
}

const cell = (c, sdk) => {
  if (!c.sdks.includes(sdk)) return '';
  if (!c.reports[sdk].length) return '**none**';
  const counts = new Map();
  for (const r of c.reports[sdk]) {
    const key = `${r.fatal ? 'crash' : r.dart ? 'error' : 'block'}: ${r.text}`;
    counts.set(key, (counts.get(key) ?? 0) + 1);
  }
  return [...counts].map(([k, n]) => (n > 1 ? `${n}x ${k}` : k)).join('; ');
};

const platform = cases[0]?.platform ?? '';
const lines = [`## Three crash reporters (${platform})`, ''];
for (const kind of [...new Set(cases.map((c) => c.kind))]) {
  lines.push(`### ${kind}`, '', '| start order | Oodle | reference | second reference |', '|---|---|---|---|');
  for (const c of cases.filter((x) => x.kind === kind)) {
    lines.push(`| ${c.sdks.join(' → ')} | ${cell(c, 'oodle')} | ${cell(c, 'reference')} | ${cell(c, 'sentry')} |`);
  }
  lines.push('');
}
const firstFile = path.join(out, 'first-failures.txt');
if (fs.existsSync(firstFile)) {
  const first = fs.readFileSync(firstFile, 'utf8').split('\n').filter(Boolean);
  lines.push('### Failed at the first attempt, and ran again', '', ...first.map((l) => `- ${l}`), '');
}
if (known.length) lines.push('### Known failures', '', ...known.map((l) => `- ${l}`), '');
lines.push('### Failures', '', ...(failures.length ? failures.map((l) => `- ${l}`) : ['None.']), '');
const report = lines.join('\n');
fs.writeFileSync(path.join(out, 'report.md'), report);
fs.writeFileSync(path.join(out, 'failures.txt'), failures.map((l) => `${l}\n`).join(''));
fs.writeFileSync(path.join(out, 'failed-cases.txt'), [...failed].map((l) => `${l}\n`).join(''));
fs.writeFileSync(path.join(out, 'lost-cases.txt'), [...failed].filter((l) => !notOnlyLost.has(l)).map((l) => `${l}\n`).join(''));
const runsAgain = flag('first') && failures.length;
if (process.env.GITHUB_STEP_SUMMARY && !runsAgain) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, report);
console.log(report);
process.exit(failures.length || !cases.length ? 1 : 0);
