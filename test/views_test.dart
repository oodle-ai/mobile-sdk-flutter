import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/native.dart';
import 'package:oodle_flutter/src/events/emit.dart';
import 'package:oodle_flutter/src/events/views.dart' as views;
import 'package:oodle_flutter/src/rum.dart';

import 'support/collector_fields.dart';
import 'support/rum_harness.dart';

late RumHarness h;

List<Map<String, Object?>> viewsOf(String name) => [
  for (final v in h.events('view'))
    if (v['app_screen_name'] == name) v,
];

void main() {
  setUp(() async {
    h = await startRum(
      setUpNative: (n) {
        // The process started just before the SDK.
        n.device = DeviceInfo(
          brand: n.device.brand,
          model: n.device.model,
          osName: n.device.osName,
          osVersion: n.device.osVersion,
          appVersion: n.device.appVersion,
          appBuild: n.device.appBuild,
          screenWidth: 412,
          screenHeight: 915,
          processStartMs: DateTime.utc(2026).millisecondsSinceEpoch - 800,
        );
      },
    );
  });
  tearDown(() => h.dispose());

  test('records views with mobile context, load time and cold start', () async {
    OodleRum.setUser(
      const UserInfo(id: 'sam', name: 'Sam', extraInfo: {'role': 'dispatcher'}),
    );
    OodleRum.startView('home-key', name: 'Home');
    await h.time.advance(50);
    OodleRum.reportViewLoaded();
    OodleRum.reportAppFullyDisplayed();
    OodleRum.startView('notif-key', name: 'Notifications');
    await h.settle();
    final home = viewsOf('Home').last;
    expect(home['view_is_active'], 0);
    expect(home['service_name'], 'fieldwork');
    expect(home['os_name'], 'Android');
    expect(home['service_version'], '1.0.0');
    expect(home['user_id'], 'sam');
    expect(home['screen_width'], 412);
    expect(home['app_start_type'], 'cold');
    expect(home['app_start_ms'], greaterThan(0));
    expect(home['app_ttfd_ms'], greaterThanOrEqualTo(800));
    expect(home['view_loading_time_ms'], 50);
    expect((home['tags']! as Map)['usr.role'], 'dispatcher');
    final notif = viewsOf('Notifications').single;
    expect(notif['app_screen_previous_name'], 'Home');
    expect(notif['view_loading_type'], 'route_change');
    expect(notif['view_id'], isNot(home['view_id']));
    // Fields the collector does not store are not sent.
    for (final s in h.collector.accepted) {
      expect(unknownFieldsOfBody(s.text), isEmpty);
    }
  });

  test('sets the time to the first frame as the load time', () async {
    OodleRum.startView('home-key', name: 'Home');
    await h.time.advance(30);
    // The first frame came: the fake scheduler runs frame callbacks.
    await h.settle();
    OodleRum.startView('cart-key', name: 'Cart');
    await h.time.advance(400);
    // The app's own time replaces the time to the first frame.
    OodleRum.reportViewLoaded();
    OodleRum.startView('notif-key', name: 'Notifications');
    await h.settle();
    expect(viewsOf('Home').last['view_loading_time_ms'], isNotNull);
    expect(viewsOf('Cart').last['view_loading_time_ms'], 400);
  });

  test('no load time from a first frame after the app was away', () async {
    OodleRum.startView('home-key', name: 'Home');
    views.pauseViews();
    views.resumeViews();
    await h.settle();
    OodleRum.startView('notif-key', name: 'Notifications');
    await h.settle();
    expect(viewsOf('Home').last['view_loading_time_ms'], isNull);
  });

  test('follows the view update contract that readers depend on', () async {
    OodleRum.startView('home-key', name: 'Home');
    await h.settle();
    await h.time.advance(30000);
    OodleRum.startView('next-key', name: 'Next');
    await h.settle();
    final all = h.events();
    final sid = OodleRum.getSessionId();
    expect(
      all.where((e) => e['session_id'] == sid && e['session_is_new'] == 1),
      hasLength(1),
    );
    final ids = all.map((e) => e['log_record_uid']).toList();
    expect(ids.toSet(), hasLength(ids.length));
    final home = viewsOf('Home');
    expect(home.where((v) => v['view_is_new'] == 1), hasLength(1));
    final seqs = home.map((v) => v['view_update_seq']! as int).toList();
    expect(seqs, [...seqs]..sort());
    expect(home.length, greaterThanOrEqualTo(2));
    expect(home.last['view_is_active'], 0);
    expect(home.last['view_loading_type'], 'initial_load');
    expect(home.first['view_start'], isA<String>());
  });

  test('sends the open view again every 30 s', () async {
    OodleRum.startView('home-key', name: 'Home');
    await h.settle();
    await h.time.advance(30000);
    OodleRum.flush();
    await h.time.advance(0);
    final home = viewsOf('Home');
    expect(home.last['view_update_seq'], greaterThan(1));
    expect(home.last['view_time_spent_ms'], greaterThanOrEqualTo(30000));
  });

  test('counts events in the view and sends the change within 3 s', () async {
    OodleRum.startView('home-key', name: 'Home');
    await h.settle();
    emit({'event_type': 'action', 'action_name': 'tap'});
    emit({
      'event_type': 'action',
      'is_frustration': 1,
      'action_type': 'rage_tap',
    });
    emit({'event_type': 'error'});
    emit({'event_type': 'resource'});
    emit({'event_type': 'long_task'}, activity: false);
    await h.time.advance(3000);
    OodleRum.flush();
    await h.time.advance(0);
    final last = viewsOf('Home').last;
    expect(last['view_action_count'], 1);
    expect(last['view_frustration_count'], 1);
    expect(last['view_error_count'], 1);
    expect(last['view_resource_count'], 1);
    expect(last['view_long_task_count'], 1);
  });

  test('starts no session while the app sits idle, and one at the next '
      'tap', () async {
    OodleRum.startView('idle-key', name: 'Idle');
    await h.settle();
    final before = OodleRum.getSessionId();
    expect(before, isNot(''));
    h.collector.clear();
    for (var m = 0; m < 16; m++) {
      await h.time.advance(60000);
    }
    await h.settle();
    expect(
      h.collector.events.map((e) => e['session_id']).toSet().difference({
        before,
      }),
      isEmpty,
    );
    expect(OodleRum.getSessionId(), '');
    h.collector.clear();
    // A new screen is activity: a new session, linked to the old one.
    OodleRum.startView('next-key', name: 'Next');
    await h.settle();
    final after = OodleRum.getSessionId();
    expect(after, isNot(''));
    expect(after, isNot(before));
    final first = h.events().where(
      (e) => e['session_id'] == after && e['session_is_new'] == 1,
    );
    expect(first, hasLength(1));
    expect(first.single['session_previous_id'], before);
    // The view left open through the idle time closes in the old session.
    final closing = viewsOf('Idle');
    expect(closing, hasLength(1));
    expect(closing.single['session_id'], before);
    expect(closing.single['view_is_active'], 0);
    expect(
      closing.single['view_time_spent_ms'],
      greaterThanOrEqualTo(16 * 60000),
    );
    expect(closing.single.containsKey('session_is_new'), isFalse);
  });

  test('restarts the open view in a new session after stopSession', () async {
    OodleRum.startView('home-key', name: 'Home');
    await h.settle();
    final before = OodleRum.getSessionId();
    OodleRum.stopSession();
    OodleRum.startView('home-key', name: 'Home');
    await h.settle();
    final after = OodleRum.getSessionId();
    expect(after, isNot(before));
    expect(after, isNot(''));
    final home = viewsOf('Home').where((v) => v['session_id'] == after);
    expect(home, isNotEmpty);
    expect(home.first['session_previous_id'], before);
  });

  test('a call made before init runs after it', () async {
    await h.dispose();
    h = await startRum(init: false);
    OodleRum.startView('early-key', name: 'Early');
    OodleRum.addTiming('ignored-no-view');
    expect(views.getActiveView(), isNull);
    expect(await OodleRum.init(testConfig), isTrue);
    expect(views.getActiveView()?.name, 'Early');
  });

  test('stops a view by key only', () {
    OodleRum.startView('a', name: 'A');
    OodleRum.stopView('b');
    expect(views.getActiveView()?.name, 'A');
    OodleRum.stopView('a');
    expect(views.getActiveView(), isNull);
  });

  test('gives the time since the view started', () async {
    expect(views.viewElapsedMs(), -1);
    OodleRum.startView('a', name: 'A');
    await h.time.advance(1234);
    expect(views.viewElapsedMs(), 1234);
  });
}
