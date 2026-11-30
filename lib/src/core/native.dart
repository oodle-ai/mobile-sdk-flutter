/// The native half of the SDK, over the method channel
/// `ai.oodle.rum/native`.
///
/// Native code does only what Dart cannot: device facts, the storage
/// directory, native crash capture, the main thread watchdog, memory and
/// CPU samples, and the iOS background task. Structured results cross the
/// channel as JSON strings, as in the React Native SDK, so the Kotlin and
/// Swift code stays small.
///
/// Native code of another version can give another form, so each result
/// is checked here. A call that fails, or a value of the wrong form, gives
/// the fallback. Without the plugin (a unit test, a platform that the
/// plugin does not support), every call gives its fallback and the SDK
/// works from Dart alone, without crash capture, ANR detection or native
/// vitals.
///
/// Channel methods (argument → result):
///
/// | method                 | argument            | result                                  |
/// |------------------------|---------------------|-----------------------------------------|
/// | `getDeviceInfo`        | —                   | JSON object, see [DeviceInfo]           |
/// | `getStorageDir`        | —                   | absolute path; the directory exists and is out of device backups |
/// | `enableCrashReporting` | —                   | bool                                    |
/// | `consumePendingCrash`  | —                   | JSON object, see [NativeCrash], or null |
/// | `startWatchdog`        | `{"thresholdMs":n}` | bool                                    |
/// | `stopWatchdog`         | —                   | bool                                    |
/// | `drainNativeEvents`    | —                   | JSON array, see [NativeEvent]           |
/// | `startVitals`          | —                   | bool                                    |
/// | `stopVitals`           | —                   | bool                                    |
/// | `collectVitals`        | —                   | JSON object, see [NativeVitals]         |
/// | `getConnectivity`      | —                   | wifi, cellular, ethernet, other, none or unknown |
/// | `beginBackgroundTask`  | —                   | int id, or -1 (Android: always -1)      |
/// | `endBackgroundTask`    | `{"id":n}`          | bool                                    |
library;

import 'dart:convert';

import 'package:flutter/services.dart';

import 'logger.dart';

const String nativeChannelName = 'ai.oodle.rum/native';

class DeviceInfo {
  const DeviceInfo({
    this.brand = '',
    this.model = '',
    this.osName = '',
    this.osVersion = '',
    this.appVersion = '',
    this.appBuild = '',
    this.bundleId = '',
    this.deviceType = 'mobile',
    this.screenWidth = 0,
    this.screenHeight = 0,
    this.scale = 1,
    this.locale = '',
    this.processStartMs = 0,
  });

  final String brand;
  final String model;

  /// `Android`, `iOS` or `iPadOS`.
  final String osName;
  final String osVersion;
  final String appVersion;
  final String appBuild;
  final String bundleId;

  /// mobile, tablet or other.
  final String deviceType;

  /// Logical pixels.
  final double screenWidth;
  final double screenHeight;
  final double scale;
  final String locale;

  /// Wall clock time the process started, or 0 when unknown.
  final int processStartMs;

  static DeviceInfo fromJson(Map<String, Object?> m, DeviceInfo fallback) {
    String s(String k, String f) => m[k] is String ? m[k]! as String : f;
    double d(String k, double f) {
      final v = m[k];
      return v is num && v.isFinite ? v.toDouble() : f;
    }

    final type = s('deviceType', fallback.deviceType);
    final start = m['processStartMs'];
    return DeviceInfo(
      brand: s('brand', fallback.brand),
      model: s('model', fallback.model),
      osName: s('osName', fallback.osName),
      osVersion: s('osVersion', fallback.osVersion),
      appVersion: s('appVersion', fallback.appVersion),
      appBuild: s('appBuild', fallback.appBuild),
      bundleId: s('bundleId', fallback.bundleId),
      deviceType: const {'mobile', 'tablet', 'other'}.contains(type)
          ? type
          : 'mobile',
      screenWidth: d('screenWidth', fallback.screenWidth),
      screenHeight: d('screenHeight', fallback.screenHeight),
      scale: d('scale', fallback.scale),
      locale: s('locale', fallback.locale),
      processStartMs: start is num && start.isFinite && start > 0
          ? start.toInt()
          : 0,
    );
  }
}

/// Frame, memory and CPU stats since the last `collectVitals`. Native
/// code sends only memory and CPU; frames come from Flutter's frame
/// timings in Dart.
class NativeVitals {
  const NativeVitals({
    this.memoryAvgBytes,
    this.memoryMaxBytes,
    this.cpuMsPerSec,
  });
  final int? memoryAvgBytes;
  final int? memoryMaxBytes;
  final double? cpuMsPerSec;
}

/// A record from the native watchdog or the system.
class NativeEvent {
  const NativeEvent({
    required this.type,
    required this.timestamp,
    this.durationMs,
    this.message,
    this.stack,
  });

  /// anr, app_hang or memory_warning.
  final String type;
  final int timestamp;
  final int? durationMs;
  final String? message;
  final String? stack;
}

/// The crash that ended the last run.
class NativeCrash {
  const NativeCrash({
    required this.timestamp,
    required this.type,
    required this.message,
    required this.stack,
    required this.source,
  });

  final int timestamp;
  final String type;
  final String message;
  final String stack;

  /// Where the crash was seen: android (JVM handler), ios (signal or
  /// exception handler), native (the system exit record) or anr.
  final String source;
}

Map<String, Object?>? _object(Object? raw) {
  if (raw is! String) return null;
  try {
    final v = jsonDecode(raw);
    return v is Map<String, Object?> ? v : null;
  } catch (_) {
    return null;
  }
}

List<Map<String, Object?>> _objects(Object? raw) {
  if (raw is! String) return const [];
  try {
    final v = jsonDecode(raw);
    if (v is! List<Object?>) return const [];
    return v.whereType<Map<String, Object?>>().toList();
  } catch (_) {
    return const [];
  }
}

int? _int(Object? v) => v is num && v.isFinite ? v.toInt() : null;
String? _str(Object? v) => v is String ? v : null;

/// The native calls. Tests replace [native] with a fake.
class NativeBridge {
  NativeBridge([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel(nativeChannelName);

  final MethodChannel _channel;

  Future<Object?> _call(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on MissingPluginException {
      return null;
    } catch (e) {
      logger.debug('native call $method failed', e);
      return null;
    }
  }

  Future<bool> _bool(String method, [Map<String, Object?>? args]) async =>
      (await _call(method, args)) == true;

  Future<DeviceInfo> getDeviceInfo(DeviceInfo fallback) async {
    final m = _object(await _call('getDeviceInfo'));
    return m == null ? fallback : DeviceInfo.fromJson(m, fallback);
  }

  /// The SDK's storage directory, or null without the plugin.
  Future<String?> getStorageDir() async {
    final v = await _call('getStorageDir');
    return v is String && v.isNotEmpty ? v : null;
  }

  Future<bool> enableCrashReporting() => _bool('enableCrashReporting');

  Future<NativeCrash?> consumePendingCrash() async {
    final m = _object(await _call('consumePendingCrash'));
    if (m == null) return null;
    final ts = _int(m['timestamp']);
    if (ts == null) return null;
    return NativeCrash(
      timestamp: ts,
      type: _str(m['type']) ?? 'Crash',
      message: _str(m['message']) ?? '',
      stack: _str(m['stack']) ?? '',
      source: _str(m['source']) ?? 'native',
    );
  }

  Future<bool> startWatchdog(int thresholdMs) =>
      _bool('startWatchdog', {'thresholdMs': thresholdMs});

  Future<bool> stopWatchdog() => _bool('stopWatchdog');

  Future<List<NativeEvent>> drainNativeEvents() async {
    final out = <NativeEvent>[];
    for (final m in _objects(await _call('drainNativeEvents'))) {
      final type = _str(m['type']);
      final ts = _int(m['timestamp']);
      if (type == null || ts == null) continue;
      if (!const {'anr', 'app_hang', 'memory_warning'}.contains(type)) continue;
      out.add(
        NativeEvent(
          type: type,
          timestamp: ts,
          durationMs: _int(m['duration_ms']),
          message: _str(m['message']),
          stack: _str(m['stack']),
        ),
      );
    }
    return out;
  }

  Future<bool> startVitals() => _bool('startVitals');
  Future<bool> stopVitals() => _bool('stopVitals');

  Future<NativeVitals> collectVitals() async {
    final m = _object(await _call('collectVitals')) ?? const {};
    final cpu = m['cpu_ms_per_sec'];
    return NativeVitals(
      memoryAvgBytes: _int(m['memory_avg_bytes']),
      memoryMaxBytes: _int(m['memory_max_bytes']),
      cpuMsPerSec: cpu is num && cpu.isFinite ? cpu.toDouble() : null,
    );
  }

  /// wifi, cellular, ethernet, other, none or unknown.
  Future<String> getConnectivity() async {
    final v = await _call('getConnectivity');
    const known = {'wifi', 'cellular', 'ethernet', 'other', 'none', 'unknown'};
    return v is String && known.contains(v) ? v : 'unknown';
  }

  /// iOS: asks for time to finish uploads after the app goes to the
  /// background. Returns an id for [endBackgroundTask], or -1.
  Future<int> beginBackgroundTask() async =>
      _int(await _call('beginBackgroundTask')) ?? -1;

  Future<bool> endBackgroundTask(int id) =>
      _bool('endBackgroundTask', {'id': id});
}

/// The bridge that the SDK uses. Tests replace it.
NativeBridge native = NativeBridge();
