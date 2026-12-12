import 'dart:async';
import 'dart:convert';

import 'autopilot.dart';
import 'config.dart';
import 'crash_case.dart';
import 'fixture_native.dart';
import 'model.dart';
import 'network.dart';
import 'soak.dart';
import 'telemetry/telemetry.dart';

/// What CI wants one start of the app to do (scripts/ci/scenarios.sh,
/// scripts/compare/soak.sh). tool/mock-collector.mjs serves it.
class Scenario {
  const Scenario({
    this.name = 'none',
    this.referenceFirst = false,
    this.provider,
    this.replay = true,
    this.seed = 1,
    this.steps = 12,
    this.stepMs = 800,
    this.rows = 0,
    this.vitals = false,
    this.debug = false,
    this.settings = SdkSettings.ci,
    this.client = AppClient.http,
    this.tapWindow = false,
    this.still = false,
    this.crash,
  });

  final String name;

  /// True starts the reference SDK of the launch (the first with `both`,
  /// the second with `both-sentry`) before Oodle (`order`:
  /// `reference-first`).
  final bool referenceFirst;

  /// The SDKs that this start of the app runs (`provider`: a
  /// TelemetryProvider id, config.dart). When not set, the build's
  /// provider.
  final TelemetryProvider? provider;

  /// False starts the SDKs without session replay.
  final bool replay;

  /// The seed and the number of steps of a soak walk (lib/soak.dart).
  final int seed;
  final int steps;

  /// The mean wait before each step of a soak walk, in ms: its load.
  final int stepMs;

  /// Extra list rows on each screen, to make it heavy (screens/rows.dart).
  final int rows;

  /// True measures the app's responsiveness in a soak walk (vitals.dart).
  final bool vitals;

  /// True starts the reference SDKs with their debug logs, to find why
  /// they send nothing.
  final bool debug;

  /// The upload and log settings of both SDKs (config.dart). Default `ci`.
  final SdkSettings settings;

  /// The HTTP client of the app's requests (`fetch`: `http`, the
  /// default, or `io`; lib/network.dart).
  final AppClient client;

  /// True stops a soak walk once at its middle step until CI made its
  /// taps (`taps`: true; lib/soak.dart, scripts/compare/soak.sh).
  final bool tapWindow;

  /// True shows nothing that moves, so CI can read where the tabs are
  /// (scripts/compare/soak.sh).
  final bool still;

  /// Set for a case of scripts/compare/crash-reporters.sh (`crash`).
  final CrashCase? crash;

  String get order => referenceFirst ? 'reference-first' : 'oodle-first';
}

const Scenario noScenario = Scenario();

// scripts/ci/check-scenarios.mjs keeps copies of these values.
/// The message of the Dart error that the app does not catch.
const String dartErrorMessage = 'Fixture Dart error';

/// The offline scenario sends this many actions, named `Offline action <n>`.
const int offlineActions = 3;

/// The scenario in which the mock collector answers with garbage
/// (scripts/ci/scenarios.sh).
const String garbageScenario = 'collector-garbage';

int _int(Object? value, int fallback) =>
    value is int && value > 0 ? value : fallback;

CrashCase? _crashCase(Object? body) {
  if (body is! Map<String, Object?>) return null;
  final order = body['order'];
  final kind = body['kind'];
  if (order is! List || kind is! String) return null;
  return CrashCase(
    order: [
      for (final name in order) ?providerNamed(name is String ? name : null),
    ],
    kind: kind,
    ms: _int(body['ms'], 0),
    gap: Duration(milliseconds: body['gap'] == 0 ? 0 : 1500),
  );
}

/// How long the app waits for its scenario. A CI simulator can stall for
/// some seconds at a start. With 2 s, a launch can run with no scenario,
/// and the checks then find no walk for it. With no collector, the request
/// fails at once, so the app does not wait this long.
const Duration _scenarioTimeout = Duration(seconds: 10);

/// Reads what CI wants this start of the app to do, from the mock
/// collector (scripts/ci/scenarios.sh sets it). When the collector does
/// not answer, the app starts as usual.
Future<Scenario> fetchScenario() async {
  try {
    final text = await collectorGet(
      '$controlUrl/fixture/scenario',
      timeout: _scenarioTimeout,
    );
    final body = jsonDecode(text);
    if (body is! Map<String, Object?>) return noScenario;
    final name = body['name'];
    return Scenario(
      name: name is String && name.isNotEmpty ? name : 'none',
      referenceFirst: body['order'] == 'reference-first',
      provider: providerNamed(body['provider'] as String?),
      replay: body['replay'] != false,
      seed: _int(body['seed'], noScenario.seed),
      steps: _int(body['steps'], noScenario.steps),
      stepMs: _int(body['stepMs'], noScenario.stepMs),
      rows: _int(body['rows'], noScenario.rows),
      vitals: body['vitals'] == true,
      debug: body['debug'] == true,
      settings: body['settings'] == 'shipped'
          ? SdkSettings.shipped
          : SdkSettings.ci,
      client: body['fetch'] == 'io' ? AppClient.io : AppClient.http,
      tapWindow: body['taps'] == true,
      still: body['still'] == true,
      crash: _crashCase(body['crash']),
    );
  } catch (_) {
    return noScenario;
  }
}

/// Tells the mock collector that the SDKs and the first view started. The
/// collector notes the time of the call: with the time that CI set the
/// scenario, it gives the start time of the launch, from outside the app
/// (scripts/compare/cost.mjs). Neither SDK records a request to the
/// collector.
void reportReady(String name) {
  if (name == 'none') return;
  unawaited(
    collectorGet(
      '$controlUrl/fixture/ready?name=${Uri.encodeQueryComponent(name)}',
    ).catchError((Object _) => ''),
  );
}

/// Runs the app's part of a CI scenario. Every scenario first sends the
/// action `scenario:<name>`, so the checks can find the session that the
/// scenario ran in. Crashes that come from outside the app (a signal, a
/// JVM crash from adb) and the kill are done by the CI script. A soak
/// scenario (a name that starts with "soak") runs the walk in
/// lib/soak.dart. So does collector-garbage, while the mock collector
/// answers each Oodle upload with garbage: the app must go on to the end
/// of the walk. Returns a stop function.
void Function() runScenario(Scenario scenario, GoTo go) {
  if (scenario.name.startsWith('soak') || scenario.name == garbageScenario) {
    return runSoak(
      scenario.name,
      scenario.seed,
      scenario.steps,
      go,
      tapWindow: scenario.tapWindow,
      stepMs: scenario.stepMs,
      vitals: scenario.vitals,
    );
  }
  var stopped = false;
  unawaited(() async {
    // Let the first view reach the collector first.
    await wait(3000);
    if (stopped) return;
    telemetry.action('scenario:${scenario.name}', {'order': scenario.order});

    if (scenario.name.startsWith('dart-error')) {
      // The action above must reach the collector first. A Dart error
      // does not end the app: both SDKs report it, and the app runs on.
      await wait(4000);
      if (stopped) return;
      throwUncaught();
    } else if (scenario.name.startsWith('native-crash')) {
      // The action above must reach the collector before the app ends.
      await wait(4000);
      if (stopped) return;
      await crashNatively();
    } else if (scenario.name == 'offline') {
      for (var n = 1; n <= offlineActions && !stopped; n++) {
        await wait(1000);
        telemetry.action('Offline action $n');
      }
    }
  }());
  return () => stopped = true;
}

/// Throws a Dart error that no code of the app catches, from a timer, as
/// a failed callback does. The platform error handler gets it, and the
/// SDKs that chained themselves into it.
void throwUncaught() {
  Timer.run(() => throw const FixtureError(dartErrorMessage));
}
