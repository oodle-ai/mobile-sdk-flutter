import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart' show FlutterVersion;

import '../events/view_state.dart';
import '../version.dart';
import 'clock.dart';
import 'config.dart';
import 'flags.dart';
import 'guard.dart';
import 'ids.dart';
import 'native.dart';
import 'session.dart';
import 'storage.dart';
import 'tags.dart';
import 'user.dart';

const String platformName = 'flutter';
const String runtimeName = 'Flutter';

const int _connectivityTtlMs = 30000;
const String _installationIdKey = 'installation_id';
const String _lastContextKey = 'last_context';

String _connection = 'unknown';
int _connectionCheckedAt = 0;
String Function() _replayIdProvider = () => '';
Map<String, String>? _cachedStatic;
DeviceInfo? _device;
DeviceInfo? _fallbackDevice;

/// The replay module reports whether this session has a stored replay.
void setReplayIdProvider(String Function() fn) {
  _replayIdProvider = fn;
}

/// Native connection names as `network.connection.type` values.
const Map<String, String> _otelConnectionType = {
  'wifi': 'wifi',
  'cellular': 'cell',
  'ethernet': 'wired',
  'none': 'unavailable',
};

/// Reads the connection type again. Native calls are asynchronous, so
/// the events until the answer comes keep the last known type.
Future<void> refreshConnectivity() async {
  _connectionCheckedAt = nowMs();
  final c = await native.getConnectivity();
  _connection = c.isEmpty ? 'unknown' : c;
}

String _connectivity() {
  if (nowMs() - _connectionCheckedAt > _connectivityTtlMs) {
    guardFuture(refreshConnectivity());
  }
  return _otelConnectionType[_connection] ?? 'unknown';
}

/// A random id for this install of the app (`app.installation.id`). It
/// counts devices for people who are not signed in. It is kept in the
/// app's own files, so it ends when the app is removed.
String _installationId() {
  var id = storage.get(_installationIdKey);
  if (id == null || id.isEmpty) {
    id = uuid();
    storage.set(_installationIdKey, id);
  }
  return id;
}

/// The Flutter version that built the app. The pages show it beside the
/// runtime name, "Flutter", so it must be Flutter's and not Dart's: the
/// Dart version read as a Flutter version far from the real one. The
/// build tool defines it for every build; a build without it gives ''.
String _runtimeVersion() => FlutterVersion.version ?? '';

/// The device facts that Dart can read, for a platform without the
/// plugin, and as the base of what native code gives.
DeviceInfo dartDeviceInfo() {
  var width = 0.0;
  var height = 0.0;
  var scale = 1.0;
  try {
    final views = PlatformDispatcher.instance.views;
    if (views.isNotEmpty) {
      final v = views.first;
      if (v.devicePixelRatio > 0) scale = v.devicePixelRatio;
      width = v.physicalSize.width / scale;
      height = v.physicalSize.height / scale;
    }
  } catch (_) {
    // No view (a test without a binding): the size stays 0.
  }
  final os = platformOS();
  String osVersion = '';
  String locale = '';
  try {
    osVersion = Platform.operatingSystemVersion;
    locale = Platform.localeName;
  } catch (_) {
    // Not available on this platform.
  }
  return DeviceInfo(
    osName: os == 'ios'
        ? 'iOS'
        : os == 'android'
        ? 'Android'
        : os,
    osVersion: osVersion,
    deviceType: math.min(width, height) >= 600 ? 'tablet' : 'mobile',
    screenWidth: width,
    screenHeight: height,
    scale: scale,
    locale: locale,
  );
}

/// Reads the device facts once, at init. Later calls do nothing.
Future<void> initDeviceInfo() async {
  if (_device != null) return;
  final fallback = dartDeviceInfo();
  _device = await native.getDeviceInfo(fallback);
  _cachedStatic = null;
}

/// The device facts read at init.
DeviceInfo deviceInfo() =>
    _device ??
    (_fallbackDevice ??= guard<DeviceInfo>(dartDeviceInfo, const DeviceInfo()));

String appVersion() {
  final v = getConfig()?.version;
  if (v != null && v.isNotEmpty) return v;
  return deviceInfo().appVersion;
}

String appBuild() {
  final b = getConfig()?.build;
  if (b != null && b.isNotEmpty) return b;
  return deviceInfo().appBuild;
}

Map<String, String> _staticContext() {
  final cached = _cachedStatic;
  if (cached != null) return cached;
  final d = deviceInfo();
  final c = getConfig();
  final service = c?.service ?? '';
  final version = appVersion();
  final runtimeVersion = _runtimeVersion();
  // Names follow the OpenTelemetry semantic conventions where one exists
  // (`service.name` is `service_name`). The collector maps them to its
  // RUM columns.
  final out = <String, String>{
    'service_name': service,
    'deployment_environment_name': c?.env ?? '',
    'service_version': version,
    'app_build_id': appBuild(),
    'device_type': d.deviceType,
    'device_manufacturer': d.brand,
    'device_model_identifier': d.model,
    'app_installation_id': _installationId(),
    'os_name': d.osName,
    'os_version': d.osVersion,
    'process_runtime_name': runtimeName,
    'process_runtime_version': runtimeVersion,
    'platform': platformName,
    'language': d.locale,
    'user_agent_original':
        '$service/$version (${d.osName} ${d.osVersion}; ${d.brand} ${d.model}) '
        '$runtimeName/$runtimeVersion oodle-flutter/$sdkVersion',
  };
  // The config is part of the cache, so a context read before init is not
  // kept.
  if (c != null) _cachedStatic = out;
  return out;
}

/// The app as a URL host. `view_url` is `app://<service>/<Screen>`.
({String url, String path}) viewUrlFor(String name) {
  final service = getConfig()?.service ?? 'app';
  final path = '/${Uri.encodeComponent(name.isEmpty ? 'unknown' : name)}';
  return (url: 'app://$service$path', path: path);
}

/// Fields on every event. [activity] is false for background work (view
/// refreshes, telemetry), so it cannot keep an idle session open.
Map<String, Object?> baseContext(bool activity) {
  final session = getSession(activity);
  final view = getCurrentViewInfo();
  final ctx = <String, Object?>{
    ..._staticContext(),
    'session_id': session.id,
    ...userFields(),
    'timestamp': isoTime(),
    'app_screen_name': view?.name ?? '',
    'app_screen_previous_name': getPreviousScreenName(),
    'view_id': view?.id ?? '',
    'network_connection_type': _connectivity(),
    'session_view_count': session.viewCount,
    'session_error_count': session.errorCount,
    'session_action_count': session.actionCount,
    'replay_id': _replayIdProvider(),
    'tags': getTags(),
  };
  final flags = getFeatureFlags();
  if (flags != null) ctx['feature_flags'] = flags;
  return ctx;
}

/// Saves who and where the app is, so a native crash reported on the next
/// start can be put on the session and screen it happened on.
void saveLastContext({bool sync = false}) {
  // Saving the context is not activity: it must not start a session. On
  // a first launch there is none until the first activity.
  final session = peekSession();
  final view = getCurrentViewInfo();
  final user = getUser();
  final value = <String, Object?>{
    'session_id': session?.id ?? '',
    'sampled': session?.sampled ?? true,
    'app_screen_name': view?.name ?? '',
    'view_id': view?.id ?? '',
    'user': user?.toJson(),
    'tags': getTags(),
    'version': appVersion(),
    'app_build_id': appBuild(),
  };
  // A new screen or user writes on the I/O threads, so the write does not
  // block the UI isolate. A native crash in the few ms before that write
  // ends is reported on the screen before. The way to the background
  // writes synchronously: there the process can end at once.
  if (sync) {
    storage.setJson(_lastContextKey, value);
  } else {
    storage.setJsonAsync(_lastContextKey, value);
  }
}

/// The context that the last run saved.
class LastContext {
  const LastContext({
    required this.sessionId,
    required this.sampled,
    required this.appScreenName,
    required this.viewId,
    required this.user,
    required this.tags,
    required this.version,
    required this.appBuildId,
    this.appBuild,
  });

  final String sessionId;
  final bool sampled;
  final String appScreenName;
  final String viewId;
  final Map<String, Object?>? user;
  final Map<String, String> tags;
  final String version;
  final String appBuildId;

  /// The name that the first React Native SDK version saved the build
  /// under. Kept, so the shape stays the same in both SDKs.
  final String? appBuild;
}

LastContext? loadLastContext() {
  final raw = storage.getJson(_lastContextKey);
  if (raw is! Map<String, Object?>) return null;
  String s(String k) => raw[k] is String ? raw[k]! as String : '';
  final user = raw['user'];
  final tags = raw['tags'];
  return LastContext(
    sessionId: s('session_id'),
    sampled: raw['sampled'] is bool ? raw['sampled']! as bool : true,
    appScreenName: s('app_screen_name'),
    viewId: s('view_id'),
    user: user is Map<String, Object?> ? user : null,
    tags: tags is Map<String, Object?>
        ? {
            for (final e in tags.entries)
              if (e.value != null) e.key: e.value.toString(),
          }
        : const {},
    version: s('version'),
    appBuildId: s('app_build_id'),
    appBuild: raw['app_build'] is String ? raw['app_build']! as String : null,
  );
}

Map<String, String> staticFields() => _staticContext();

/// Test hook.
void resetContext() {
  _cachedStatic = null;
  _connection = 'unknown';
  _connectionCheckedAt = 0;
  _replayIdProvider = () => '';
  _device = null;
  _fallbackDevice = null;
}
