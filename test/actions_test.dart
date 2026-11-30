// ignore_for_file: deprecated_member_use
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/privacy.dart';
import 'package:oodle_rum_flutter/src/events/actions.dart';
import 'package:oodle_rum_flutter/src/events/errors.dart' as errors;
import 'package:oodle_rum_flutter/src/events/held_tap.dart';
import 'package:oodle_rum_flutter/src/events/views.dart' as views;
import 'package:oodle_rum_flutter/src/widgets/oodle_privacy.dart';
import 'package:oodle_rum_flutter/src/widgets/oodle_rum_app.dart';

import 'support/rum_harness.dart';

OodleRumConfig configWith({
  SessionReplayConfig replay = SessionReplayConfig.disabled,
  bool trackInteractions = true,
}) => OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'fieldwork',
  trackErrors: false,
  trackResources: false,
  trackConsole: false,
  trackInteractions: trackInteractions,
  sessionReplay: replay,
);

Widget app(Widget child) => OodleRumApp(
  child: MaterialApp(
    home: Scaffold(body: Center(child: child)),
  ),
);

void main() {
  late RumHarness h;

  tearDown(() async {
    resetActions();
    resetHeldTap();
    await h.dispose();
  });

  Future<List<Map<String, Object?>>> actions(WidgetTester tester) async {
    await tester.runAsync(() => h.settle());
    return h.events('action');
  }

  group('taps', () {
    setUp(() async => h = await startRum(config: configWith()));

    testWidgets('records a tap on a button, as the reference SDK names it', (
      tester,
    ) async {
      var pressed = 0;
      await tester.pumpWidget(
        app(
          ElevatedButton(onPressed: () => pressed++, child: const Text('Save')),
        ),
      );
      await tester.tap(find.text('Save'));
      expect(pressed, 1, reason: 'the app handler runs as without the SDK');
      final taps = await actions(tester);
      expect(taps, hasLength(1));
      final t = taps.single;
      expect(t['action_type'], 'tap');
      expect(t['action_name'], 'Button(Save)');
      expect(t['app_widget_name'], 'Button(Save)');
      expect(t['action_text'], 'Save');
      expect(t['app_widget_id'], endsWith('ElevatedButton'));
      expect(t['is_frustration'], 0);
      expect(t['viewport_width'], 412);
      expect(t['viewport_height'], 915);
      final center = tester.getCenter(find.text('Save'));
      expect(t['app_screen_coordinate_x'], center.dx.round());
      expect(t['app_screen_coordinate_y'], center.dy.round());
      expect(t['action_id'], isA<String>());
    });

    testWidgets('a tap on something that does not respond is no action', (
      tester,
    ) async {
      await tester.pumpWidget(app(const Text('Just text')));
      await tester.tap(find.text('Just text'));
      expect(await actions(tester), isEmpty);
    });

    testWidgets('a swipe is no tap', (tester) async {
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Save'))),
      );
      await tester.drag(find.text('Save'), const Offset(60, 0));
      expect(await actions(tester), isEmpty);
    });

    testWidgets('three fast taps on one target are a rage tap', (tester) async {
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Retry'))),
      );
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Retry'));
      }
      final all = await actions(tester);
      expect(all.where((e) => e['action_type'] == 'tap'), hasLength(3));
      final rage = all.where((e) => e['action_type'] == 'rage_tap').toList();
      expect(rage, hasLength(1));
      expect(rage.single['action_frustration_types'], 'rage_click');
      expect(rage.single['is_frustration'], 1);
    });

    testWidgets('an error just after the tap makes it an error tap', (
      tester,
    ) async {
      await tester.pumpWidget(
        app(
          ElevatedButton(
            onPressed: () => errors.addError(StateError('clock in failed')),
            child: const Text('Clock in'),
          ),
        ),
      );
      await tester.tap(find.text('Clock in'));
      final tap = (await actions(tester)).single;
      expect(tap['is_frustration'], 1);
      expect(tap['action_frustration_types'], 'error_tap');
    });

    testWidgets('an error after the window does not count', (tester) async {
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Go'))),
      );
      await tester.tap(find.text('Go'));
      await tester.runAsync(() => h.time.advance(errorTapWindowMs + 50));
      errors.addError(StateError('later'));
      final tap = (await actions(tester)).single;
      expect(tap['is_frustration'], 0);
      expect(tap.containsKey('action_frustration_types'), isFalse);
    });

    testWidgets('a new screen sends the open tap first', (tester) async {
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Open'))),
      );
      views.startView('home');
      final home = views.getActiveView()!.id;
      await tester.tap(find.text('Open'));
      views.startView('details');
      expect(views.getActiveView()!.id, isNot(home));
      final tap = (await actions(tester)).single;
      expect(tap['view_id'], home);
    });

    testWidgets('a tap in a hidden subtree has no text and no position', (
      tester,
    ) async {
      await tester.pumpWidget(
        app(
          OodlePrivacy(
            level: PrivacyLevel.hidden,
            child: ListTile(title: const Text('John Smith'), onTap: () {}),
          ),
        ),
      );
      await tester.tap(find.text('John Smith'));
      final tap = (await actions(tester)).single;
      expect(tap['action_name'], 'ListTile(unknown)');
      expect(tap['action_text'], '');
      expect(tap.containsKey('app_screen_coordinate_x'), isFalse);
    });
  });

  group('tap settings', () {
    testWidgets('touch privacy hide sends no tap position', (tester) async {
      h =
          await tester.runAsync(
                () => startRum(
                  config: configWith(
                    replay: const SessionReplayConfig(
                      enabled: false,
                      touchPrivacy: TouchPrivacy.hide,
                    ),
                  ),
                ),
              )
              as RumHarness;
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Go'))),
      );
      await tester.tap(find.text('Go'));
      final tap = (await actions(tester)).single;
      expect(tap['action_name'], 'Button(Go)');
      expect(tap.containsKey('app_screen_coordinate_x'), isFalse);
    });

    testWidgets('a replay that masks all text masks the tap label', (
      tester,
    ) async {
      h =
          await tester.runAsync(
                () => startRum(
                  config: configWith(
                    replay: const SessionReplayConfig(sampleRate: 0),
                  ),
                ),
              )
              as RumHarness;
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Pay Anna'))),
      );
      await tester.tap(find.text('Pay Anna'));
      final tap = (await actions(tester)).single;
      expect(tap['action_name'], 'Button(unknown)');
      expect(tap['action_text'], '');
    });

    // Under mask-all, different buttons have one name. Rage taps count the
    // taps on one target, so taps on three buttons are not a rage tap.
    testWidgets('fast taps on three masked buttons are no rage tap', (
      tester,
    ) async {
      h =
          await tester.runAsync(
                () => startRum(
                  config: configWith(
                    replay: const SessionReplayConfig(sampleRate: 0),
                  ),
                ),
              )
              as RumHarness;
      const labels = ['One', 'Two', 'Three'];
      await tester.pumpWidget(
        app(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final label in labels)
                ElevatedButton(onPressed: () {}, child: Text(label)),
            ],
          ),
        ),
      );
      for (final label in labels) {
        await tester.tap(find.text(label));
      }
      var all = await actions(tester);
      final taps = all.where((e) => e['action_type'] == 'tap').toList();
      expect(taps, hasLength(3));
      expect(taps.map((t) => t['action_name']).toSet(), {'Button(unknown)'});
      expect(all.where((e) => e['action_type'] == 'rage_tap'), isEmpty);

      // Three fast taps on one of them are a rage tap.
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Two'));
      }
      all = await actions(tester);
      expect(all.where((e) => e['action_type'] == 'rage_tap'), hasLength(1));
    });

    testWidgets('no taps when interactions are off', (tester) async {
      h =
          await tester.runAsync(
                () => startRum(config: configWith(trackInteractions: false)),
              )
              as RumHarness;
      await tester.pumpWidget(
        app(ElevatedButton(onPressed: () {}, child: const Text('Go'))),
      );
      await tester.tap(find.text('Go'));
      expect(await actions(tester), isEmpty);
    });
  });

  group('custom actions and events', () {
    setUp(() async => h = await startRum(config: configWith()));

    test('addAction sends a custom action with its attributes', () async {
      addAction('checkout', {'items': 3});
      addAction('');
      await h.settle();
      final a = h.events('action').single;
      expect(a['action_type'], 'custom');
      expect(a['action_name'], 'checkout');
      expect(a['is_frustration'], 0);
      expect(jsonDecode(a['event_attributes']! as String), {'items': 3});
    });

    test('trackEvent sends a custom event', () async {
      trackEvent('coupon_applied', {'code': 'X1'});
      await h.settle();
      final e = h.events('custom').single;
      expect(e['custom_event_name'], 'coupon_applied');
      expect(jsonDecode(e['custom_event_properties']! as String), {
        'code': 'X1',
      });
    });

    test('an operation gives its status and duration', () async {
      startOperation('upload', key: 'photo-1');
      await h.time.advance(250);
      succeedOperation('upload', key: 'photo-1', attributes: {'kb': 12});
      failOperation('sync', reason: 'offline');
      await h.settle();
      final events = h.events('custom');
      final ok =
          jsonDecode(events[0]['custom_event_properties']! as String)
              as Map<String, Object?>;
      expect(events[0]['custom_event_name'], 'upload');
      expect(ok['status'], 'succeeded');
      expect(ok['operation_key'], 'photo-1');
      expect(ok['duration_ms'], 250);
      expect(ok['kb'], 12);
      final failed =
          jsonDecode(events[1]['custom_event_properties']! as String)
              as Map<String, Object?>;
      expect(failed['status'], 'failed');
      expect(failed['failure_reason'], 'offline');
      expect(failed.containsKey('duration_ms'), isFalse);
    });

    test('addTiming gives the time since the view started', () async {
      views.startView('home');
      await h.time.advance(1200);
      addTiming('first_content');
      await h.settle();
      final e = h.events('custom').single;
      expect(e['custom_event_name'], 'timing:first_content');
      expect(jsonDecode(e['custom_event_properties']! as String), {
        'value_ms': 1200,
      });
    });
  });
}
