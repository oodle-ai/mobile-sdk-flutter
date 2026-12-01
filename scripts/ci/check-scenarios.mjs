#!/usr/bin/env node
// Checks what the mock collector received during scripts/ci/scenarios.sh.
//
// For the dart-error scenario: a Dart error that the app does not catch
// does not end a Flutter app. The SDK reports it once, as an unhandled
// error and not as a crash, and the app runs on. The reference SDK,
// installed next to Oodle, must report it too: an error handler that
// does not pass the error on breaks the other SDK.
//
// For each crash scenario: the SDK reports exactly one crash, on the
// session that the crash ended, from native code. A crash reported twice
// (from disk after a send that got through) doubles the crash count, and
// a crash on the wrong session hides what the user did before it. The
// reference SDK must report the crash too.
//
// For the offline scenario: each action made while offline arrives once,
// after the app was killed and started again.
//
// For the collector-garbage scenario: while the collector answered each
// upload with garbage, the app ran its walk to the end and still ran
// after it, and neither SDK reported a crash.
//
// The scenarios with `sentry` in their name ran the second reference SDK
// next to Oodle (scripts/ci/scenarios.sh). The same checks apply, with the
// second reference SDK's reports in place of the first one's.
//
// Usage: check-scenarios.mjs --out <collector dir> --platform android|ios
import fs from 'node:fs';
import path from 'node:path';
import { check, checkCollectorFields, finish, opt, outDir, readNdjson } from './collector-lib.mjs';

const out = outDir();
const platform = opt('platform', 'android');

// Keep in sync with example/lib/scenario.dart and example/lib/fixture_native.dart.
const DART_ERROR_MESSAGE = 'Fixture Dart error';
const NATIVE_CRASH_MESSAGE = 'Fixture native crash';
const OFFLINE_ACTIONS = 3;

const events = readNdjson(path.join(out, 'events.ndjson'));
const reference = readNdjson(path.join(out, 'reference.ndjson'));
const sentry = readNdjson(path.join(out, 'sentry-events.ndjson'));
const scenariosFile = path.join(out, 'scenarios.txt');
const ran = fs.existsSync(scenariosFile) ? fs.readFileSync(scenariosFile, 'utf8').split('\n').filter(Boolean) : [];

const GARBAGE = 'collector-garbage';
const DART_ERROR = 'dart-error';
const isSentryRun = (name) => name.includes('sentry');
const dartErrorRuns = ran.filter((n) => n.startsWith(DART_ERROR));
const required = [
  DART_ERROR,
  'native-crash',
  'native-crash-reference-first',
  'offline',
  GARBAGE,
  platform === 'android' ? 'jvm-crash' : 'signal-crash',
];
for (const name of required) check(ran.includes(name), `scenario ${name} ran`);

/** The session that a scenario ran in, from the action the app sent first. */
function scenarioSession(name) {
  const armed = events.filter((e) => e.event_type === 'action' && e.action_name === `scenario:${name}`);
  check(armed.length === 1, `scenario ${name}: the app sent scenario:${name} once (${armed.length})`);
  return armed[0]?.session_id;
}

/** Reference SDK uploads made during a scenario run and the start after it. */
const referenceBodies = (name) =>
  reference
    .filter((u) => u.scenario === name || u.scenario === `after-${name}`)
    .map((u) => u.body)
    .join('\n');

/**
 * The errors that the second reference SDK sent during a scenario run and
 * the start after it. It can send a crash before the app ends, or at the
 * next start.
 */
const sentryErrors = (name) =>
  sentry.filter((r) => r.type === 'event' && r.payload && (r.scenario === name || r.scenario === `after-${name}`)).map((r) => r.payload);
const sentryMessage = (p) => (p.exception?.values ?? []).map((v) => `${v.type}: ${v.value}`).join('\n');

const allDartErrors = events.filter(
  (e) => e.event_type === 'error' && String(e.exception_message ?? '').includes(DART_ERROR_MESSAGE),
);
check(
  allDartErrors.length === dartErrorRuns.length,
  `one report of the Dart error for each dart-error run (${allDartErrors.length} for ${dartErrorRuns.length})`,
);
for (const name of dartErrorRuns) {
  const session = scenarioSession(name);
  const errors = allDartErrors.filter((e) => e.session_id === session);
  check(errors.length === 1, `scenario ${name}: one report of the Dart error on its session (${errors.length})`);
  const error = errors[0];
  check(error?.error_is_crash === 0, `scenario ${name}: the error is not a crash (${error?.error_is_crash})`);
  check(error?.error_handling === 'unhandled', `scenario ${name}: the error is unhandled (${error?.error_handling})`);
  check(error?.error_source === 'source', `scenario ${name}: the error comes from Dart (${error?.error_source})`);
  const crashes = events.filter((e) => e.error_is_crash === 1 && e.session_id === session);
  check(crashes.length === 0, `scenario ${name}: no crash on its session (${crashes.length})`);
  const state = fs.readFileSync(path.join(out, `${name}.txt`), 'utf8').trim();
  check(state === 'app-runs', `scenario ${name}: the app still ran after the error (${state})`);
  if (isSentryRun(name)) {
    check(
      sentryErrors(name).some((p) => sentryMessage(p).includes(DART_ERROR_MESSAGE)),
      `scenario ${name}: the second reference SDK also reported the error`,
    );
  } else {
    check(referenceBodies(name).includes(DART_ERROR_MESSAGE), `scenario ${name}: the reference SDK also reported the error`);
  }
}

for (const name of ran.filter((n) => n !== 'offline' && n !== GARBAGE && !n.startsWith(DART_ERROR))) {
  const session = scenarioSession(name);
  if (!session) continue;
  const crashes = events.filter((e) => e.event_type === 'error' && e.error_is_crash === 1 && e.session_id === session);
  check(crashes.length === 1, `scenario ${name}: one crash on the session it ended (${crashes.length})`);
  const crash = crashes[0];
  check(crash?.error_source === 'native', `scenario ${name}: the crash comes from native code (${crash?.error_source})`);
  if (name.startsWith('native-crash')) {
    check(
      String(crash?.exception_message ?? '').includes(NATIVE_CRASH_MESSAGE),
      `scenario ${name}: the crash has the message of the native exception`,
    );
  }
  if (isSentryRun(name)) {
    const fatal = sentryErrors(name).filter((p) => p.level === 'fatal');
    check(fatal.length > 0, `scenario ${name}: the second reference SDK also reported the crash (${fatal.length})`);
  } else {
    // On iOS, scenarios.sh also looked for the reference SDK's report on
    // disk before the next start (<name>.reference). Not written means a
    // crash handler did not chain: that fails. Written but not sent is
    // the reference SDK's sending, which Oodle does not control: it is
    // reported, and does not fail the run.
    const sent = /"is_crash"\s*:\s*true/.test(referenceBodies(name));
    const diskFile = path.join(out, `${name}.reference`);
    const disk = fs.existsSync(diskFile) ? fs.readFileSync(diskFile, 'utf8').trim() : null;
    if (sent || disk === null) {
      check(sent, `scenario ${name}: the reference SDK also reported the crash`);
    } else if (disk === 'recorded') {
      console.log(`info scenario ${name}: the reference SDK recorded the crash on disk but did not send it`);
    } else {
      check(false, `scenario ${name}: the reference SDK did not record the crash (a crash handler did not chain)`);
    }
  }
}

if (ran.includes('offline')) {
  const session = scenarioSession('offline');
  for (let n = 1; n <= OFFLINE_ACTIONS; n++) {
    const sent = events.filter((e) => e.event_type === 'action' && e.action_name === `Offline action ${n}`);
    check(sent.length === 1, `scenario offline: "Offline action ${n}" arrived once (${sent.length})`);
    check(sent[0]?.session_id === session, `scenario offline: "Offline action ${n}" is on the offline session`);
  }
}

if (ran.includes(GARBAGE)) {
  const session = scenarioSession(GARBAGE);
  const done = events.filter((e) => e.event_type === 'action' && e.action_name === `soak:done:${GARBAGE}`);
  check(done.length === 1, `scenario ${GARBAGE}: the app ran its walk to the end (${done.length})`);
  const state = fs.readFileSync(path.join(out, `${GARBAGE}.txt`), 'utf8').trim();
  check(state === 'app-runs', `scenario ${GARBAGE}: the app still ran after the walk (${state})`);
  const crashes = events.filter((e) => e.error_is_crash === 1 && e.session_id === session);
  check(crashes.length === 0, `scenario ${GARBAGE}: no crash on its session (${crashes.length})`);
  check(!/"is_crash"\s*:\s*true/.test(referenceBodies(GARBAGE)), `scenario ${GARBAGE}: the reference SDK reported no crash`);
}

// The mock collector stores a body with the same batch id once, as the
// collector does. An event that arrives twice came in two bodies with
// different ids: the collector cannot drop the second, so it counts twice.
const uids = events.map((e) => e.log_record_uid);
const duplicates = uids.length - new Set(uids).size;
check(duplicates === 0, `no event arrived twice (${duplicates} duplicates)`);
// The crash and ANR events of the scenarios have fields of their own.
checkCollectorFields(out);

finish('scenario check');
