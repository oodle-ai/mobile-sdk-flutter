#!/usr/bin/env node
// Checks what the mock collector received from the Fieldwork example
// (example/) after its autopilot run: every event type, the OpenTelemetry field
// names, the session and view rules, and the replay privacy rules.
// Usage: check-collector.mjs --out <collector dir> --platform android|ios [--expect-tap]
import fs from 'node:fs';
import path from 'node:path';
import { check, checkCollectorFields, finish, flag, opt, outDir, readNdjson } from './collector-lib.mjs';

const out = outDir();
const platform = opt('platform', 'android');
const expectTap = flag('expect-tap');

const events = readNdjson(path.join(out, 'events.ndjson'));
check(events.length > 0, `collector received events (${events.length})`);

const of = (type) => events.filter((e) => e.event_type === type);
const views = of('view');

// Context on every event, with OpenTelemetry names.
const context = ['log_record_uid', 'session_id', 'service_name', 'os_name', 'device_manufacturer', 'app_installation_id'];
for (const f of context) check(events.every((e) => e[f]), `every event has ${f}`);
check(events.every((e) => e.platform === 'flutter'), 'every event has platform flutter');
check(events.every((e) => e.process_runtime_name === 'Flutter'), 'every event has process_runtime_name Flutter');
for (const f of ['view_url', 'error_type', 'resource_url', 'browser_name', 'event_id']) {
  check(events.every((e) => !(f in e)), `no event has the browser field ${f}`);
}
check(new Set(events.map((e) => e.log_record_uid)).size === events.length, 'log_record_uid is unique');
checkCollectorFields(out);

// One session start per session.
const sessions = new Map();
for (const e of events) sessions.set(e.session_id, (sessions.get(e.session_id) ?? 0) + (e.session_is_new === 1 ? 1 : 0));
for (const [id, n] of sessions) check(n === 1, `session ${id.slice(0, 8)} has one session_is_new (${n})`);

// Views: each tab is a named route, and OodleNavigatorObserver names the
// view after the route.
for (const name of ['Home', 'Orders', 'Comms', 'More']) {
  check(views.some((v) => v.app_screen_name === name), `view ${name}`);
}
// Unsent updates of one view merge into the newest, which keeps
// view_is_new (lib/src/events/emit.dart). So the first update that
// arrives can have a seq above 1.
check(views.some((v) => v.view_is_new === 1), 'a view starts with view_is_new');
check(views.some((v) => v.view_is_active === 0), 'a view ends with view_is_active 0');
check(views.some((v) => v.app_start_ms > 0), 'app start time on a view');
check(views.some((v) => v.memory_max_bytes > 0), 'native memory vitals on a view');

// Other event types from the autopilot.
const resource = of('resource').find((r) => String(r.url_full).includes('/api/orders'));
check(Boolean(resource), 'resource for /api/orders');
// url_full is the URL as the app requested it (example/lib/screens/orders.dart), with its query string.
check(String(resource?.url_full).endsWith('/orders?driver=driver-ava'), 'resource URL keeps its query string');
check(resource?.http_request_method === 'GET', 'resource has http_request_method');
check(typeof resource?.http_response_status_code === 'number', 'resource has http_response_status_code');
check(Boolean(resource?.trace_id), 'resource to an allowed host has a trace id');
check(of('error').some((e) => e.exception_message === 'Fixture handled error'), 'handled error with exception_message');
check(of('action').some((a) => a.action_name === 'Fixture action'), 'custom action');
check(of('custom').some((c) => c.custom_event_name === 'order.complete'), 'operation event');
const stateField = platform === 'ios' ? 'ios_app_state' : 'android_app_state';
check(of('visibility').some((v) => v[stateField] === 'background'), `visibility with ${stateField} background`);
if (expectTap) {
  check(
    of('action').some((a) => a.action_type === 'tap' && String(a.app_widget_name).includes('Start shift')),
    'tap on "Start shift" named from its semantics label',
  );
}

// Replay.
const replayDir = path.join(out, 'replay');
const segments = fs.existsSync(replayDir)
  ? fs.readdirSync(replayDir).flatMap((sid) =>
      fs.readdirSync(path.join(replayDir, sid)).map((f) => fs.readFileSync(path.join(replayDir, sid, f), 'utf8')),
    )
  : [];
check(segments.length > 0, `replay segments (${segments.length})`);
check(segments.some((s) => JSON.parse(s).some((e) => e.type === 2)), 'replay has a full snapshot');
const replayText = segments.join('\n');
check(replayText.includes('Harbor Environmental'), 'replay shows screen text');
check(!replayText.includes('Gate code 4471'), 'replay hides the OodlePrivacy hidden input');
// Keep in sync with example/lib/model.dart (demoPassword).
check(!replayText.includes('fieldwork-pass-2291'), 'replay hides the password');

finish();
