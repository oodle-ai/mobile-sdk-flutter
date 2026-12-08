#!/usr/bin/env node
// Fails a long walk in which an SDK did not record replay to the end. An
// SDK whose replay stops does less work from then on, so its CPU, memory
// and bytes do not compare with those of a setup that records.
//
// Usage: replay-check.mjs <output dir of the long walks>
import path from 'node:path';
import { readNdjson } from '../ci/collector-lib.mjs';
import { groupBy, readRequests, recordersOf, writeReport } from './lib.mjs';

// The longest time with no replay upload. A walk changes the screen all
// the time, and both SDKs upload replay far more often than this.
const MAX_GAP_S = 120;

const out = process.argv[2];
const walks = groupBy(readNdjson(path.join(out, 'series.ndjson')), (s) => s.name);
const requests = readRequests(out);
// When soak.sh set each walk's scenario, just before the start of the app.
const starts = new Map(
  readNdjson(path.join(out, 'fixture.ndjson'))
    .filter((r) => r.kind === 'set')
    .map((r) => [r.scenario, r.received_ms]),
);

const failures = [];
for (const [name, readings] of walks) {
  const { provider, replay } = readings[0];
  if (replay !== 'on') continue;
  const start = starts.get(name);
  const end = start + Math.max(...readings.map((s) => s.t_s)) * 1000;
  for (const sdk of recordersOf(provider)) {
    const uploads = requests
      .filter((r) => r.scenario === name && r.sdk === sdk && r.segments > 0 && r.received_ms <= end)
      .map((r) => r.received_ms)
      .sort((a, b) => a - b);
    const times = [start, ...uploads, end];
    const gap = times.findIndex((t, i) => i > 0 && t - times[i - 1] > MAX_GAP_S * 1000);
    const minute = (t) => ((t - start) / 60000).toFixed(1);
    if (!uploads.length) failures.push(`${provider}: ${sdk} sent no replay.`);
    else if (gap > 0) failures.push(`${provider}: ${sdk} sent no replay from minute ${minute(times[gap - 1])} to ${minute(times[gap])}.`);
  }
}
if (!walks.size) failures.push('No walks found.');

const lines = failures.length
  ? ['**Replay did not record for the whole walk, so these setups do not compare:**', '', ...failures.map((f) => `- ${f}`)]
  : ['Replay recorded for the whole of each walk.'];
writeReport(out, 'replay-check.md', `${lines.join('\n')}\n`);
console.log(lines.join('\n'));
process.exit(failures.length ? 1 : 0);
