import 'package:flutter/services.dart' show FlutterVersion;
import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/context.dart';
import 'package:oodle_rum_flutter/src/core/flags.dart';
import 'package:oodle_rum_flutter/src/core/native.dart';
import 'package:oodle_rum_flutter/src/core/storage.dart';
import 'package:oodle_rum_flutter/src/core/tags.dart';
import 'package:oodle_rum_flutter/src/core/user.dart';
import 'package:oodle_rum_flutter/src/rum.dart';
import 'package:oodle_rum_flutter/src/version.dart';

import 'support/rum_harness.dart';

late RumHarness h;

void main() {
  setUp(() async {
    h = await startRum();
  });
  tearDown(() => h.dispose());

  test('puts the device, app and runtime on every event', () async {
    OodleRum.addFeatureFlag('checkout', {'v': 2});
    final ctx = baseContext(true);
    expect(ctx, containsPair('service_name', 'fieldwork'));
    expect(ctx, containsPair('deployment_environment_name', 'demo'));
    expect(ctx, containsPair('service_version', '1.0.0'));
    expect(ctx, containsPair('app_build_id', '42'));
    expect(ctx, containsPair('os_name', 'Android'));
    expect(ctx, containsPair('device_model_identifier', 'Pixel 7 Pro'));
    expect(ctx, containsPair('platform', 'flutter'));
    expect(ctx, containsPair('process_runtime_name', 'Flutter'));
    // The Flutter version that built the app, not the Dart version.
    expect(ctx['process_runtime_version'], FlutterVersion.version);
    expect(ctx['process_runtime_version'], matches(RegExp(r'^\d+\.\d+')));
    expect(ctx, containsPair('network_connection_type', 'wifi'));
    expect(ctx, containsPair('user_status', 'anonymous'));
    expect(ctx['app_installation_id'], matches(RegExp(r'^[0-9a-f-]{36}$')));
    expect(
      ctx['user_agent_original'],
      'fieldwork/1.0.0 (Android 17; Google Pixel 7 Pro) '
      'Flutter/${ctx['process_runtime_version']} oodle-flutter/$sdkVersion',
    );
    expect(ctx['feature_flags'], {'checkout': '{"v":2}'});
  });

  test('maps native connection names to OpenTelemetry values', () async {
    for (final (native, otel) in [
      ('cellular', 'cell'),
      ('ethernet', 'wired'),
      ('none', 'unavailable'),
      ('other', 'unknown'),
    ]) {
      h.native.connectivity = native;
      await refreshConnectivity();
      expect(baseContext(false)['network_connection_type'], otel);
    }
  });

  test('keeps the installation id across starts', () {
    final id = staticFields()['app_installation_id'];
    resetContext();
    expect(staticFields()['app_installation_id'], id);
  });

  test('the config version and build win over the native ones', () async {
    await h.dispose();
    h = await startRum(
      config: const OodleRumConfig(
        instanceId: 'inst',
        apiKey: 'key',
        endpoint: 'https://inst.collector.oodle.ai',
        service: 'fieldwork',
        version: '2.0.0',
        build: '99',
      ),
    );
    expect(appVersion(), '2.0.0');
    expect(appBuild(), '99');
  });

  test('saves and loads the context of the last run', () async {
    OodleRum.setUser(
      const UserInfo(id: 'u1', name: 'Ava', extraInfo: {'role': 'driver'}),
    );
    OodleRum.startView('home-key', name: 'Home');
    saveLastContext(sync: true);
    final last = loadLastContext()!;
    expect(last.sessionId, OodleRum.getSessionId());
    expect(last.sampled, isTrue);
    expect(last.appScreenName, 'Home');
    expect(last.viewId, isNotEmpty);
    expect(last.user, {'id': 'u1', 'name': 'Ava', 'role': 'driver'});
    expect(last.tags, containsPair('usr.role', 'driver'));
    expect(last.version, '1.0.0');
    expect(last.appBuildId, '42');
    expect(last.appBuild, isNull);
  });

  test('reads a context saved under the old build name', () {
    storage.setJson('last_context', {
      'session_id': 'old',
      'sampled': false,
      'app_build': '41',
      'tags': {'a': 1},
    });
    final last = loadLastContext()!;
    expect(last.sessionId, 'old');
    expect(last.sampled, isFalse);
    expect(last.appBuild, '41');
    expect(last.tags, {'a': '1'});
    storage.set('last_context', 'nope');
    expect(loadLastContext(), isNull);
  });

  test('sends user attributes as usr tags, and removes them with the '
      'user', () {
    setUser(const UserInfo(id: 'u1', extraInfo: {'plan': 'pro', 'n': 3}));
    expect(getTags(), {'usr.plan': 'pro', 'usr.n': '3'});
    expect(userFields()['user_status'], 'identified');
    clearUser();
    expect(getTags(), isEmpty);
    expect(userFields()['user_id'], '');
  });

  test('keeps config tags under tags that the app set first', () {
    setTags({'a': 'app', 'b': 2});
    initTags({'a': 'config', 'c': 'x'});
    expect(getTags(), {'a': 'app', 'b': '2', 'c': 'x'});
    removeTag('a');
    expect(getTags(), {'b': '2', 'c': 'x'});
  });

  test('gives the view URL of a screen', () {
    expect(viewUrlFor('Order Details'), (
      url: 'app://fieldwork/Order%20Details',
      path: '/Order%20Details',
    ));
    expect(viewUrlFor('').path, '/unknown');
  });

  test('falls back to device facts from Dart without the plugin', () {
    final d = dartDeviceInfo();
    expect(d.deviceType, anyOf('mobile', 'tablet'));
    expect(d.scale, greaterThan(0));
    expect(clearFeatureFlags, returnsNormally);
    expect(native, isA<NativeBridge>());
  });
}
