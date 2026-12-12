// Fieldwork: a small field service app that shows the Oodle RUM SDK.
//
// The Oodle setup of a real app is in lib/telemetry/oodle.dart:
// `OodleRum.runApp` starts the SDK and runs the app, `OodleRumApp` above
// the app records taps and is the root of session replay,
// `OodleNavigatorObserver` gives a view for each named route, and
// `OodlePrivacy` hides a part of the screen in replay
// (lib/screens/comms.dart).
//
// The app is also the fixture of CI (scripts/ci/, scripts/compare/). It
// reads a scenario from the mock collector (tool/mock-collector.mjs) at
// start, which chooses the SDKs of the launch, so one build serves every
// run. Build settings come from --dart-define (lib/config.dart).
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'app.dart';
import 'config.dart';
import 'model.dart';
import 'network.dart';
import 'scenario.dart';
import 'telemetry/reference.dart' show setReferenceCrashCase, setReferenceDebug;
import 'telemetry/sentry.dart' show setSentryDebug;
import 'telemetry/telemetry.dart';

/// Keeps the semantics tree on for the life of the app.
// ignore: unused_element
SemanticsHandle? _semantics;

Future<void> main() async {
  // The binding is made inside the SDKs' runApp, not here: Oodle runs the
  // app in a zone that records print lines, and Flutter reports an error
  // when the binding and runApp are in different zones. The scenario is
  // read with dart:io, which needs no binding.

  // CI scenarios (scripts/ci/scenarios.sh, scripts/compare/) choose the
  // SDKs, their start order and replay, so the scenario is read before
  // the SDKs start.
  final scenario = await fetchScenario();
  setReferenceFirst(scenario.referenceFirst);
  setReferenceDebug(scenario.debug);
  setSentryDebug(scenario.debug);
  setSdkSettings(scenario.settings);
  setAppClient(scenario.client);
  final provider = scenario.provider;
  if (provider != null) setProvider(provider);
  // A crash case names its SDKs and their start order itself.
  final crash = scenario.crash;
  if (crash != null) {
    setCrashSdks(crash.order, crash.gap);
    setReferenceCrashCase();
    setSentryDebug(true);
  }

  final status = ValueNotifier('Starting');
  var running = false;
  void run() {
    if (running) return;
    running = true;
    WidgetsFlutterBinding.ensureInitialized();
    // CI taps elements by their accessibility labels (tap_label in
    // scripts/ci/device.sh). Flutter builds the semantics tree only when
    // an assistive service asks for it, and a test tool does not always
    // count as one. The tree is on in every launch, with each SDK and
    // with none, so it costs each the same.
    _semantics ??= SemanticsBinding.instance.ensureSemantics();
    runApp(FieldworkApp(scenario: scenario, status: status));
  }

  try {
    status.value = await telemetry.start(
      consent: true,
      replay: scenario.replay,
      next: () async {
        // The demo signs the driver in at start: a new session with the
        // user, before the first view.
        await telemetry.user(demoUser);
        run();
      },
    );
  } catch (e) {
    status.value = 'Telemetry failed: $e';
    run();
  }
}
