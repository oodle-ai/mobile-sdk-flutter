// The full pipeline: the public API, the event modules, the session, the
// transport and the envelope, as the collector gets them.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/oodle_rum_flutter.dart';
import 'package:oodle_rum_flutter/src/core/transport.dart';

import 'support/collector_fields.dart';
import 'support/rum_harness.dart';

const OodleRumConfig fullConfig = OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'fieldwork',
  env: 'demo',
  version: '2.0.0',
  // The test binding sets HttpOverrides of its own; resources_test
  // covers the HTTP tracker.
  trackResources: false,
  sessionReplay: SessionReplayConfig.disabled,
);

late RumHarness h;

/// Every body that the collector got must pass these checks, whatever
/// the test did.
void expectWireContract() {
  final batchIds = <String>{};
  for (final s in h.collector.sent) {
    final id = s.headers[batchIdHeader];
    expect(id, isNotNull, reason: 'each body has a batch id');
    expect(s.headers['X-OODLE-INSTANCE'], 'inst');
    expect(s.headers['X-API-KEY'], 'key');
    if (!s.url.endsWith(ingestPath)) continue;
    batchIds.add(id!);
    final header = s.lines.first! as Map<String, Object?>;
    expect(header['sdk_name'], 'flutter');
    expect(header['sdk_version'], sdkVersion);
    expect(header['session_id'], isA<String>());
    expect(
      unknownFieldsOfBody(s.text),
      isEmpty,
      reason: describeUnknown(unknownFieldsOfBody(s.text)),
    );
  }
  final ids = <String>{};
  for (final e in h.collector.events) {
    final uid = e['log_record_uid'];
    expect(uid, isA<String>());
    expect(ids.add(uid! as String), isTrue, reason: 'an event is sent once');
    expect(e['platform'], 'flutter');
    expect(e['process_runtime_name'], 'Flutter');
    expect(e['service_name'], 'fieldwork');
    expect(e['service_version'], '2.0.0');
  }
}

void main() {
  setUp(() async {
    h = await startRum(config: fullConfig);
  });
  tearDown(() async {
    await h.dispose();
    debugPrint = debugPrintThrottled;
  });

  test(
    'sends a session with views, actions, errors and console lines',
    () async {
      OodleRum.startView('home', name: 'Home');
      OodleRum.addAction('Refresh orders', attributes: {'count': 3});
      OodleRum.trackEvent('order_opened', properties: {'id': 'A-17'});
      OodleRum.addError(
        StateError('no orders'),
        stackTrace: StackTrace.current,
      );
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: ArgumentError('bad layout'),
          stack: StackTrace.current,
          library: 'widgets library',
        ),
      );
      debugPrint('warning: slow sync');
      OodleRum.startView('orders', name: 'Orders');
      await h.settle();

      expectWireContract();
      final events = h.collector.events;
      final sid = OodleRum.getSessionId();
      expect(
        events.where((e) => e['session_is_new'] == 1),
        hasLength(1),
        reason: 'one event marks the start of the session',
      );
      expect(events.every((e) => e['session_id'] == sid), isTrue);

      final action = h
          .events('action')
          .singleWhere((e) => e['action_name'] == 'Refresh orders');
      expect(action['action_type'], 'custom');
      expect(action['app_screen_name'], 'Home');

      final custom = h.events('custom').single;
      expect(custom['custom_event_name'], 'order_opened');

      final errors = h.events('error');
      final handled = errors.singleWhere(
        (e) => e['exception_type'] == 'StateError',
      );
      expect(handled['error_source'], 'custom');
      expect(handled['error_is_crash'], 0);
      final flutterError = errors.singleWhere(
        (e) => e['exception_type'] == 'ArgumentError',
      );
      expect(flutterError['error_source'], 'source');
      expect(flutterError['error_handling'], 'unhandled');
      // A Dart error does not end the app.
      expect(flutterError['error_is_crash'], 0);

      expect(
        h.events('console').map((e) => e['console_message']),
        contains(contains('slow sync')),
      );

      final home = h
          .events('view')
          .where((e) => e['app_screen_name'] == 'Home');
      expect(home.last['view_is_active'], 0);
      expect(home.last['view_action_count'], greaterThanOrEqualTo(1));
      expect(home.last['view_error_count'], 2);
    },
  );

  test(
    'sends a body again with the same batch id after a failed send',
    () async {
      h.collector.status = 503;
      OodleRum.addAction('Pay');
      await h.settle();
      final failed = h.collector.sent
          .where((s) => s.url.endsWith(ingestPath))
          .toList();
      expect(failed, isNotEmpty);
      final id = failed.first.headers[batchIdHeader];

      h.collector.status = 202;
      await h.time.advance(5 * 60 * 1000);
      final accepted = h.collector.accepted.where(
        (s) => s.url.endsWith(ingestPath),
      );
      expect(accepted.map((s) => s.headers[batchIdHeader]), contains(id));
      expect(
        h.events('action').where((e) => e['action_name'] == 'Pay'),
        hasLength(1),
      );
      expectWireContract();
    },
  );

  test('keeps the session start on an event that beforeSend keeps', () async {
    await h.dispose();
    h = await startRum(
      config: OodleRumConfig(
        instanceId: 'inst',
        apiKey: 'key',
        endpoint: 'https://inst.collector.oodle.ai',
        service: 'fieldwork',
        version: '2.0.0',
        trackResources: false,
        sessionReplay: SessionReplayConfig.disabled,
        beforeSend: (e) => e['action_name'] == 'drop me' ? null : e,
      ),
    );
    OodleRum.addAction('drop me');
    OodleRum.addAction('keep me');
    await h.settle();
    final kept = h.events('action').single;
    expect(kept['action_name'], 'keep me');
    expect(kept['session_is_new'], 1);
    expectWireContract();
  });

  test('keeps a consent that the app sets while init() runs', () async {
    await h.dispose();
    h = await startRum(init: false);
    // The app does not wait for init(), and sets the user's stored
    // choice at once. init() waits for native calls in between.
    final started = OodleRum.init(fullConfig);
    OodleRum.setTrackingConsent(TrackingConsent.notGranted);
    expect(await started, isTrue);
    expect(OodleRum.getTrackingConsent(), TrackingConsent.notGranted);
    OodleRum.startView('home', name: 'Home');
    await h.settle();
    expect(h.collector.events, isEmpty);
  });

  test(
    'sends nothing when consent is not granted, and all after it is',
    () async {
      OodleRum.setTrackingConsent(TrackingConsent.pending);
      OodleRum.addAction('Held');
      await h.settle();
      expect(
        h.collector.sent.where((s) => s.url.endsWith(ingestPath)),
        isEmpty,
      );
      OodleRum.setTrackingConsent(TrackingConsent.granted);
      await h.settle();
      expect(h.events('action').map((e) => e['action_name']), contains('Held'));

      OodleRum.setTrackingConsent(TrackingConsent.notGranted);
      h.collector.clear();
      OodleRum.addAction('Never');
      await h.settle();
      expect(h.collector.events, isEmpty);
      expectWireContract();
    },
  );
}
