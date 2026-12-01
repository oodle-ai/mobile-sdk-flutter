// Fakes for the tests of the core modules: a fake clock and timers, a
// fake native bridge, a fake collector and a temporary storage
// directory.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:oodle_flutter/src/core/clock.dart' as clock;
import 'package:oodle_flutter/src/core/native.dart';
import 'package:oodle_flutter/src/core/storage.dart';
import 'package:oodle_flutter/src/core/timers.dart' as timers;
import 'package:oodle_flutter/src/core/transport.dart';

/// Gives the event loop some turns, so futures and I/O can end.
Future<void> settleAsync([int turns = 20]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.owner, this.due, this.fn, this.period, this.seq);
  final FakeTime owner;
  int due;
  final void Function() fn;
  final int? period;
  final int seq;
  bool active = true;
  int ticks = 0;

  @override
  void cancel() {
    active = false;
    owner._timers.remove(this);
  }

  @override
  bool get isActive => active;

  @override
  int get tick => ticks;
}

/// A fake clock and the timers of the core modules on it. Install it
/// before the code under test starts a timer.
class FakeTime {
  FakeTime([int? start])
    : now = start ?? DateTime.utc(2026, 1, 1).millisecondsSinceEpoch;

  int now;
  final List<_FakeTimer> _timers = [];
  int _seq = 0;

  void install() {
    clock.nowMs = () => now;
    timers.runLater = (d, fn) => _add(d, fn, null);
    timers.runEvery = (d, fn) => _add(d, fn, d.inMilliseconds);
    timers.afterFrame = (fn) => _add(Duration.zero, fn, null);
  }

  void uninstall() {
    clock.nowMs = () => DateTime.now().millisecondsSinceEpoch;
    timers.resetTimers();
    _timers.clear();
  }

  Timer _add(Duration d, void Function() fn, int? period) {
    final t = _FakeTimer(this, now + d.inMilliseconds, fn, period, _seq++);
    _timers.add(t);
    return t;
  }

  int get pendingTimers => _timers.length;

  _FakeTimer? _next(int end) {
    _FakeTimer? best;
    for (final t in _timers) {
      if (t.due > end) continue;
      if (best == null ||
          t.due < best.due ||
          (t.due == best.due && t.seq < best.seq)) {
        best = t;
      }
    }
    return best;
  }

  /// Moves the clock on by [ms], and runs the timers that are due on the
  /// way, each at its time.
  Future<void> advance(int ms) async {
    final end = now + ms;
    await settleAsync();
    for (;;) {
      final t = _next(end);
      if (t == null) break;
      if (t.due > now) now = t.due;
      final period = t.period;
      if (period != null) {
        t.due += period < 1 ? 1 : period;
      } else {
        t.active = false;
        _timers.remove(t);
      }
      t.ticks++;
      t.fn();
      await settleAsync();
    }
    now = end;
    await settleAsync();
  }

  /// Runs one-shot timers until none is left, for up to [maxMs].
  /// Periodic timers run on the way.
  Future<void> runAll({int maxMs = 24 * 3600 * 1000}) async {
    final end = now + maxMs;
    await settleAsync();
    while (_timers.any((t) => t.period == null) && now < end) {
      final next = _timers
          .where((t) => t.period == null)
          .map((t) => t.due)
          .reduce((a, b) => a < b ? a : b);
      await advance(next > now ? next - now : 0);
    }
    await settleAsync();
  }
}

/// A native bridge without a platform: fixed device facts and records of
/// the calls.
class FakeNative extends NativeBridge {
  FakeNative();

  DeviceInfo device = const DeviceInfo(
    brand: 'Google',
    model: 'Pixel 7 Pro',
    osName: 'Android',
    osVersion: '17',
    appVersion: '1.0.0',
    appBuild: '42',
    bundleId: 'com.example.fieldwork',
    screenWidth: 412,
    screenHeight: 915,
    scale: 2.6,
    locale: 'en-IN',
  );
  String connectivity = 'wifi';
  NativeCrash? pendingCrash;
  int backgroundTaskId = -1;
  final List<String> calls = [];

  @override
  Future<DeviceInfo> getDeviceInfo(DeviceInfo fallback) async => device;

  @override
  Future<String?> getStorageDir() async => null;

  @override
  Future<bool> enableCrashReporting() async {
    calls.add('enableCrashReporting');
    return true;
  }

  @override
  Future<NativeCrash?> consumePendingCrash() async {
    final c = pendingCrash;
    pendingCrash = null;
    return c;
  }

  @override
  Future<bool> startWatchdog(int thresholdMs) async {
    calls.add('startWatchdog:$thresholdMs');
    return true;
  }

  @override
  Future<bool> stopWatchdog() async {
    calls.add('stopWatchdog');
    return true;
  }

  /// Records (ANRs, hangs) that the next drain gives, once.
  List<NativeEvent> pendingEvents = [];

  @override
  Future<List<NativeEvent>> drainNativeEvents() async {
    final out = pendingEvents;
    pendingEvents = [];
    return out;
  }

  @override
  Future<bool> startVitals() async => true;

  @override
  Future<bool> stopVitals() async => true;

  @override
  Future<NativeVitals> collectVitals() async => const NativeVitals();

  @override
  Future<String> getConnectivity() async => connectivity;

  @override
  Future<int> beginBackgroundTask() async {
    calls.add('beginBackgroundTask');
    return backgroundTaskId;
  }

  @override
  Future<bool> endBackgroundTask(int id) async {
    calls.add('endBackgroundTask:$id');
    return true;
  }
}

/// A temporary storage directory for one test.
Directory useTempStorage() {
  final dir = Directory.systemTemp.createTempSync('oodle_core_test_');
  setStorageDirForTest(dir.path);
  resetStorage();
  return dir;
}

void removeTempStorage(Directory dir) {
  setStorageDirForTest(null);
  resetStorage();
  try {
    dir.deleteSync(recursive: true);
  } catch (_) {
    // A file can still be open on a slow machine; the OS cleans it.
  }
}

/// The text of a posted body: gzip when the headers say so.
String bodyText(Map<String, String> headers, List<int> body) {
  if (headers['Content-Encoding'] == 'gzip') {
    return utf8.decode(gzip.decode(body));
  }
  return utf8.decode(body);
}

/// One upload that the fake collector got.
class Sent {
  Sent(this.url, this.headers, this.text);
  final String url;
  final Map<String, String> headers;
  final String text;

  /// The JSON lines of the body.
  List<Object?> get lines =>
      text.split('\n').map<Object?>((l) => jsonDecode(l)).toList();

  /// The items of all sections of an envelope.
  List<Map<String, Object?>> get items => [
    for (final l in lines.skip(1))
      if (l is List<Object?>) ...l.whereType<Map<String, Object?>>(),
  ];

  /// The items of the section [type] of an envelope.
  List<Map<String, Object?>> section(String type) {
    final ls = lines;
    for (var i = 1; i + 1 < ls.length; i += 2) {
      final head = ls[i];
      final items = ls[i + 1];
      if (head is Map<String, Object?> &&
          head['type'] == type &&
          items is List<Object?>) {
        return items.whereType<Map<String, Object?>>().toList();
      }
    }
    return const [];
  }
}

/// A fake collector: it records each upload and answers with [status].
class FakeCollector {
  int status = 202;
  String? rateLimits;
  String? date;
  String? retryAfter;
  final List<Sent> sent = [];
  final List<Sent> accepted = [];

  Future<PostResult> post(
    String url,
    Map<String, String> headers,
    List<int> body,
  ) async {
    final s = Sent(url, Map.of(headers), bodyText(headers, body));
    sent.add(s);
    if (status >= 200 && status < 300) accepted.add(s);
    return PostResult(
      status: status,
      rateLimits: rateLimits,
      date: date,
      retryAfter: retryAfter,
    );
  }

  /// All event items that the collector accepted.
  List<Map<String, Object?>> get events => [
    for (final s in accepted)
      if (s.url.endsWith(ingestPath)) ...s.section(eventsBatchKey),
  ];

  void clear() {
    sent.clear();
    accepted.clear();
  }
}
