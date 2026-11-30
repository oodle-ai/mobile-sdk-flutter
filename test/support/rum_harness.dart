// Starts the SDK with the fakes of fake_core.dart, and resets all core
// state after a test.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/clock.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/consent.dart';
import 'package:oodle_rum_flutter/src/core/context.dart';
import 'package:oodle_rum_flutter/src/core/flags.dart';
import 'package:oodle_rum_flutter/src/core/native.dart';
import 'package:oodle_rum_flutter/src/core/rate_limiter.dart';
import 'package:oodle_rum_flutter/src/core/session.dart';
import 'package:oodle_rum_flutter/src/core/storage.dart';
import 'package:oodle_rum_flutter/src/core/tags.dart';
import 'package:oodle_rum_flutter/src/core/telemetry.dart';
import 'package:oodle_rum_flutter/src/core/transport.dart';
import 'package:oodle_rum_flutter/src/core/user.dart';
import 'package:oodle_rum_flutter/src/events/actions.dart';
import 'package:oodle_rum_flutter/src/events/errors.dart';
import 'package:oodle_rum_flutter/src/events/held_tap.dart';
import 'package:oodle_rum_flutter/src/events/longtasks.dart';
import 'package:oodle_rum_flutter/src/events/resources.dart';
import 'package:oodle_rum_flutter/src/events/views.dart';
import 'package:oodle_rum_flutter/src/events/vitals.dart';
import 'package:oodle_rum_flutter/src/replay/recorder.dart';
import 'package:oodle_rum_flutter/src/replay/walker.dart';
import 'package:oodle_rum_flutter/src/rum.dart';

import 'fake_core.dart';

/// The state of one test that runs the SDK.
class RumHarness {
  RumHarness._(this.time, this.native, this.collector, this.dir);

  final FakeTime time;
  final FakeNative native;
  final FakeCollector collector;
  final Directory dir;

  /// Moves the clock on and sends what is queued.
  Future<void> settle([int ms = 6000]) async {
    await time.advance(ms);
    OodleRum.flush();
    await time.advance(10);
  }

  List<Map<String, Object?>> events([String? type]) => [
    for (final e in collector.events)
      if (type == null || e['event_type'] == type) e,
  ];

  Future<void> dispose() async {
    resetAll();
    await storageIdle();
    time.uninstall();
    removeTempStorage(dir);
  }
}

/// Forgets the state of all SDK modules.
void resetAll() {
  resetRumForTests();
  uninstallErrorTracking();
  uninstallConsoleTracking();
  uninstallResourceTracking();
  stopLongTaskTracking();
  stopVitals();
  resetVitals();
  resetErrors();
  resetActions();
  resetHeldTap();
  resetResources();
  resetReplay();
  resetWalker();
  resetTransport();
  resetViews();
  resetSessionState();
  resetContext();
  resetConsent();
  resetTags();
  resetUser();
  clearFeatureFlags();
  resetBuckets();
  resetTelemetry();
  resetClock();
  setConfig(null);
}

const OodleRumConfig testConfig = OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://inst.collector.oodle.ai',
  service: 'fieldwork',
  env: 'demo',
  trackErrors: false,
  trackResources: false,
  trackConsole: false,
  sessionReplay: SessionReplayConfig.disabled,
);

/// Starts the SDK on a fake clock, native bridge and collector. Without
/// [init], only the fakes are set up.
Future<RumHarness> startRum({
  OodleRumConfig config = testConfig,
  bool init = true,
  void Function(FakeNative native)? setUpNative,
}) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  resetAll();
  final time = FakeTime()..install();
  final dir = useTempStorage();
  final fake = FakeNative();
  setUpNative?.call(fake);
  native = fake;
  final collector = FakeCollector();
  final h = RumHarness._(time, fake, collector, dir);
  setPoster(collector.post);
  setIsolateCompressBytes(1 << 30);
  if (init) {
    final ok = await OodleRum.init(config);
    expect(ok, isTrue);
  }
  return h;
}
