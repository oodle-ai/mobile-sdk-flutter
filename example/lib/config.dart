import 'dart:io';

/// The SDKs that one start of the app runs. [id] is the name in a
/// scenario and in FIXTURE_PROVIDER. `both` is Oodle with the first
/// reference SDK, and `both-sentry` is Oodle with the second reference
/// SDK (telemetry/sentry.dart).
enum TelemetryProvider {
  none('none'),
  oodle('oodle'),
  reference('reference'),
  both('both'),
  sentry('sentry'),
  bothSentry('both-sentry');

  const TelemetryProvider(this.id);
  final String id;
}

TelemetryProvider? providerNamed(String? name) {
  for (final p in TelemetryProvider.values) {
    if (p.id == name) return p;
  }
  return null;
}

// Build settings. CI sets them with --dart-define (scripts/ci/build-example.sh).

/// The SDKs that a start of the app runs when the scenario does not
/// choose them.
final TelemetryProvider telemetryProvider =
    providerNamed(const String.fromEnvironment('FIXTURE_PROVIDER')) ??
    TelemetryProvider.oodle;

/// True walks through the app at start (lib/autopilot.dart), so a CI run
/// gets every event type without taps that it cannot script.
const bool autopilot = bool.fromEnvironment('FIXTURE_AUTOPILOT');

/// True in a build whose SDKs send to their real servers (LIVE=1 in
/// scripts/ci/build-example.sh), for the cost runs.
const bool live = bool.fromEnvironment('FIXTURE_LIVE');

/// The upload and log settings of both SDKs. `ci` (the default): small,
/// frequent uploads and the Oodle debug log, so the CI checks find the data
/// fast. `shipped`: the defaults of each SDK, as an app ships them. The
/// cost runs (scripts/compare/cost.sh) use them, so they measure what an
/// app pays. A scenario sets them before the SDKs start.
enum SdkSettings { ci, shipped }

SdkSettings _sdkSettings = SdkSettings.ci;
void setSdkSettings(SdkSettings value) => _sdkSettings = value;
bool shippedSettings() => _sdkSettings == SdkSettings.shipped;

// The CI mock collector runs on the host. The Android emulator reaches the
// host at 10.0.2.2; the iOS simulator shares its network.
String get _host => Platform.isAndroid ? '10.0.2.2' : 'localhost';

const String _collectorDefine = String.fromEnvironment('COLLECTOR_URL');
const String _apiDefine = String.fromEnvironment('API_URL');

/// The Oodle collector, and the control channel of the CI scenarios
/// (tool/mock-collector.mjs).
String get collectorUrl =>
    _collectorDefine.isNotEmpty ? _collectorDefine : 'http://$_host:4318';

/// The control channel of the scenarios (`/fixture/*` of the mock
/// collector). It is the collector, but in a [live] build the SDK sends to
/// a real Oodle collector, and the scenarios still come from the local
/// mock collector.
String get controlUrl => live ? 'http://$_host:4318' : collectorUrl;

/// The stand-in app API of the mock collector (--api-port). Requests to
/// it are app traffic: they get trace headers and become resource events.
String get apiUrl =>
    _apiDefine.isNotEmpty ? _apiDefine : 'http://$_host:4319/api';

/// The host of [apiUrl]: both SDKs add trace headers to its requests.
String get apiHost => Uri.parse(apiUrl).host;

class OodleSettings {
  const OodleSettings();
  String get instanceId => const String.fromEnvironment(
    'OODLE_INSTANCE_ID',
    defaultValue: 'fixture',
  );
  String get apiKey => const String.fromEnvironment(
    'OODLE_API_KEY',
    defaultValue: 'fixture-rum-key',
  );
  String get endpoint => collectorUrl;
  String get env =>
      const String.fromEnvironment('OODLE_ENV', defaultValue: 'ci');
}

const OodleSettings oodleConfig = OodleSettings();

/// The real credentials of the reference SDK, or null: those of the replay
/// probe (.github/workflows/reference-replay-probe.yml) and of a [live]
/// build. With them, the reference SDK sends to its own servers.
class ReferenceProbe {
  const ReferenceProbe(this.applicationId, this.clientToken, this.site);
  final String applicationId;
  final String clientToken;
  final String site;
}

const String _probeApplicationId = String.fromEnvironment(
  'REFERENCE_PROBE_APPLICATION_ID',
);
final ReferenceProbe? referenceProbe = _probeApplicationId.isEmpty
    ? null
    : const ReferenceProbe(
        _probeApplicationId,
        String.fromEnvironment('REFERENCE_PROBE_CLIENT_TOKEN'),
        String.fromEnvironment('REFERENCE_PROBE_SITE', defaultValue: 'US1'),
      );

class ReferenceSettings {
  const ReferenceSettings(
    this.clientToken,
    this.applicationId,
    this.site,
    this.env,
  );
  final String clientToken;
  final String applicationId;
  final String site;
  final String env;
}

// Placeholder credentials: the reference SDK checks only their form. Its
// uploads go to the mock collector (customEndpoint in
// telemetry/reference.dart), which does not check them.
final ReferenceSettings referenceConfig = switch (referenceProbe) {
  final p? => ReferenceSettings(
    p.clientToken,
    p.applicationId,
    p.site,
    live ? 'perf' : 'replay-probe',
  ),
  null => const ReferenceSettings(
    'pub-fixture-placeholder-token',
    '00000000-0000-0000-0000-000000000000',
    'US1',
    'ci',
  ),
};

const String _sentryDsnDefine = String.fromEnvironment('SENTRY_DSN');

/// The DSN of the second reference SDK (telemetry/sentry.dart). By
/// default it points at the mock collector, which takes the SDK's
/// envelopes on `/api/<project>/envelope/`. The key is a placeholder: the
/// SDK checks only the form of the DSN, and the mock collector does not
/// check the key. The control URL is the mock collector also when Oodle
/// sends to a real collector.
String get sentryDsn {
  if (_sentryDsnDefine.isNotEmpty) return _sentryDsnDefine;
  final control = Uri.parse(controlUrl);
  return control.replace(userInfo: 'fixturepublickey', path: '/1').toString();
}
