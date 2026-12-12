// The reference SDK adapter of the Fieldwork One demo, trimmed to the
// calls that touch the same app hooks as the Oodle SDK: HTTP clients, the
// Flutter and platform error handlers, crash handlers, session replay,
// navigation and native vitals. Only this file and the package names name
// the reference SDK: its package and API identifiers.
import 'dart:async';

import 'package:datadog_flutter_plugin/datadog_flutter_plugin.dart';
import 'package:datadog_session_replay/datadog_session_replay.dart';
import 'package:datadog_tracking_http_client/datadog_tracking_http_client.dart';
import 'package:flutter/widgets.dart';

import '../config.dart';
import '../model.dart';
import 'types.dart';

CoreLoggerLevel _verbosity = CoreLoggerLevel.warn;

/// Starts the reference SDK with its debug log on the next start(). The
/// native SDKs then write what they record and upload to the device log
/// (logcat on Android), which shows why the reference SDK sends nothing.
void setReferenceDebug(bool on) {
  _verbosity = on ? CoreLoggerLevel.debug : CoreLoggerLevel.warn;
}

bool _crashCase = false;

/// Starts the reference SDK on the next start() as a crash case needs it
/// (scripts/compare/crash-reporters.sh): with its debug log, and with its
/// own default for the report of a block as an ANR, as apps have it.
void setReferenceCrashCase() {
  _crashCase = true;
  _verbosity = CoreLoggerLevel.debug;
}

DatadogSite _site(String name) {
  final lower = name.toLowerCase();
  for (final s in DatadogSite.values) {
    if (s.name.toLowerCase() == lower) return s;
  }
  return DatadogSite.us1;
}

class ReferenceTelemetry implements Telemetry {
  bool _enabled = false;
  bool _replayEnabled = false;
  final GlobalKey _captureKey = GlobalKey();
  NavigatorObserver? _observer;

  DatadogRum? get _rum => DatadogSdk.instance.rum;

  DatadogConfiguration _config({required bool consent, required bool replay}) {
    final probe = referenceProbe != null;
    final shipped = shippedSettings();
    final config = DatadogConfiguration(
      clientToken: referenceConfig.clientToken,
      env: referenceConfig.env,
      site: _site(referenceConfig.site),
      service: 'fieldwork-one-flutter',
      version: '1.0.0',
      nativeCrashReportEnabled: true,
      // Small, frequent uploads to the mock collector let the CI
      // scenarios check that the reference SDK also reported a crash,
      // while the Oodle SDK was installed next to it. The cost runs use
      // the defaults.
      uploadFrequency: shipped ? null : UploadFrequency.frequent,
      batchSize: shipped ? null : BatchSize.small,
      firstPartyHostsWithTracingHeaders: {
        apiHost: {TracingHeaderType.datadog, TracingHeaderType.tracecontext},
      },
      rumConfiguration: DatadogRumConfiguration(
        applicationId: referenceConfig.applicationId,
        customEndpoint: probe ? null : '$collectorUrl/reference/rum',
        detectLongTasks: true,
        // In seconds.
        longTaskThreshold: 0.2,
        trackFrustrations: true,
        trackNonFatalAnrs: _crashCase ? null : true,
        // With both SDKs on, the reference SDK's HTTP tracking also sees
        // the Oodle SDK's uploads. They are not app requests, and the
        // Fieldwork One demo drops them the same way.
        resourceEventMapper: (event) =>
            event.resource.url.startsWith(collectorUrl) ? null : event,
      ),
    );
    // The mock collector is plain HTTP. On Android, the reference SDK
    // sends only over TLS unless this is set; iOS does not read it. The
    // replay probe sends to the SDK's own servers.
    if (!probe) config.additionalConfig['_dd.needsClearTextHttp'] = true;
    config.enableHttpTracking();
    if (replay) {
      config.enableSessionReplay(
        DatadogSessionReplayConfiguration(
          replaySampleRate: 100,
          // The mock collector measures the replay uploads of both SDKs.
          customEndpoint: probe ? null : '$collectorUrl/reference/replay',
          textAndInputPrivacyLevel: TextAndInputPrivacyLevel.maskAllInputs,
          imagePrivacyLevel: ImagePrivacyLevel.maskAll,
          touchPrivacyLevel: TouchPrivacyLevel.show,
          startRecordingImmediately: consent,
        ),
      );
    }
    return config;
  }

  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    // The replay probe reads the debug log to see what the SDK records
    // and uploads; a scenario can turn it on too (setReferenceDebug).
    DatadogSdk.instance.sdkVerbosity = referenceProbe != null && !live
        ? CoreLoggerLevel.debug
        : _verbosity;
    // runApp sets the SDK's Flutter and platform error handlers, which
    // call the handlers that it found, then starts the SDK and calls the
    // runner without waiting for it.
    final done = Completer<void>();
    await DatadogSdk.runApp(
      _config(consent: consent, replay: replay),
      consent ? TrackingConsent.granted : TrackingConsent.notGranted,
      () async {
        _enabled = DatadogSdk.instance.rum != null;
        _replayEnabled = replay && DatadogSessionReplay.instance != null;
        try {
          await next();
        } finally {
          done.complete();
        }
      },
    );
    await done.future;
    if (!_enabled) return 'Reference SDK failed to start';
    return replay
        ? 'Reference SDK enabled'
        : 'Reference SDK enabled without replay';
  }

  @override
  void view(String name) {}

  @override
  void action(String name, [Attributes attributes = const {}]) {
    _rum?.addAction(RumActionType.custom, name, attributes);
  }

  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {
    _rum?.addErrorInfo(
      error.toString(),
      RumErrorSource.custom,
      stackTrace: stackTrace,
      errorType: error.runtimeType.toString(),
      attributes: attributes,
    );
  }

  @override
  Future<void> user(User? user) async {
    if (!_enabled) return;
    _rum?.stopSession();
    if (user != null) {
      DatadogSdk.instance.setUserInfo(
        id: user.id,
        name: user.name,
        extraInfo: {'business.role': user.role.name},
      );
    } else {
      DatadogSdk.instance.clearUserInfo();
    }
  }

  @override
  Future<void> consent(bool granted) async {
    if (!_enabled) return;
    DatadogSdk.instance.setTrackingConsent(
      granted ? TrackingConsent.granted : TrackingConsent.notGranted,
    );
  }

  @override
  Future<void> replay(bool record) async {
    if (!_enabled || !_replayEnabled) return;
    if (record) {
      DatadogSessionReplay.instance?.startRecording();
    } else {
      DatadogSessionReplay.instance?.stopRecording();
    }
  }

  @override
  void ready() {
    _rum?.addViewLoadingTime();
  }

  @override
  Future<String?> sessionId() async =>
      _enabled ? await _rum?.getCurrentSessionId() : null;

  @override
  Future<T> operation<T>(
    String name,
    String key,
    Future<T> Function() action,
  ) => action();

  // Taps come from RumUserActionDetector; SessionReplayCapture holds one,
  // and is also the root of the reference SDK's replay.
  @override
  Widget wrap(Widget app) {
    final rum = _rum;
    if (!_enabled || rum == null) return app;
    final sessionReplay = DatadogSessionReplay.instance;
    if (_replayEnabled && sessionReplay != null) {
      return SessionReplayCapture(
        key: _captureKey,
        rum: rum,
        sessionReplay: sessionReplay,
        child: app,
      );
    }
    return RumUserActionDetector(rum: rum, child: app);
  }

  @override
  List<NavigatorObserver> observers() {
    if (!_enabled) return const [];
    return [
      _observer ??= DatadogNavigationObserver(datadogSdk: DatadogSdk.instance),
    ];
  }
}
