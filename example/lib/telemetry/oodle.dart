import 'dart:isolate';

import 'package:flutter/widgets.dart';
import 'package:oodle_flutter/oodle_flutter.dart';

import '../config.dart';
import '../model.dart';
import 'types.dart';

/// The Oodle SDK, set up as an app sets it up.
class OodleTelemetry implements Telemetry {
  bool _enabled = false;

  /// True when another SDK started before Oodle (set by the code that
  /// starts several SDKs).
  bool otherSdkFirst = false;
  String? _currentView;
  bool _viewReady = false;
  bool _displayed = false;
  final OodleNavigatorObserver _observer = OodleNavigatorObserver();

  OodleRumConfig _config({required bool consent, required bool replay}) =>
      OodleRumConfig(
        instanceId: oodleConfig.instanceId,
        apiKey: oodleConfig.apiKey,
        endpoint: oodleConfig.endpoint,
        service: 'fieldwork-one-flutter',
        env: oodleConfig.env,
        version: '1.0.0',
        trackingConsent: consent
            ? TrackingConsent.granted
            : TrackingConsent.notGranted,
        allowedTracingUrls: [
          TracingUrl(
            apiHost,
            propagators: const [Propagator.tracecontext, Propagator.datadog],
          ),
        ],
        longTaskThresholdMs: 200,
        flushIntervalMs: shippedSettings() ? defaultOodleFlushIntervalMs : 2000,
        verbosity: shippedSettings() ? Verbosity.warn : Verbosity.debug,
        tags: const {'demo.name': 'fieldwork-one', 'data.synthetic': true},
        sessionReplay: replay
            ? SessionReplayConfig(
                sampleRate: 100,
                textAndInputPrivacy: TextAndInputPrivacy.maskAllInputs,
                touchPrivacy: TouchPrivacy.show,
                startRecordingImmediately: consent,
              )
            : SessionReplayConfig.disabled,
      );

  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    // runApp starts the SDK and runs the app in the zone that records
    // print lines. The SDK never stops the app: with a configuration that
    // it rejects, it logs the reason and runs the app with no SDK.
    await OodleRum.runApp(_config(consent: consent, replay: replay), () async {
      _enabled = OodleRum.isInitialized();
      // Another SDK can add an error listener to the main isolate (the
      // reference SDKs do). The VM then gives an uncaught error of the
      // root zone to the listeners only, and never to
      // PlatformDispatcher.onError. Oodle runs the app in the root zone
      // when it did not start first. This call records those errors.
      if (_enabled && otherSdkFirst) {
        OodleRum.trackIsolateErrors(Isolate.current);
      }
      await next();
    });
    return _enabled ? 'Oodle enabled' : 'Oodle configuration rejected';
  }

  @override
  void view(String name) {
    if (!_enabled || _currentView == name) return;
    _currentView = name;
    _viewReady = false;
    OodleRum.addFeatureFlag('unified_workspace', true);
  }

  @override
  void action(String name, [Attributes attributes = const {}]) {
    if (_enabled) OodleRum.addAction(name, attributes: attributes);
  }

  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {
    if (_enabled) {
      OodleRum.addError(error, stackTrace: stackTrace, attributes: attributes);
    }
  }

  @override
  Future<void> user(User? user) async {
    if (!_enabled) return;
    OodleRum.stopSession();
    _currentView = null;
    if (user != null) {
      OodleRum.setUser(
        UserInfo(
          id: user.id,
          name: user.name,
          extraInfo: {'business.role': user.role.name},
        ),
      );
    } else {
      OodleRum.clearUser();
    }
  }

  @override
  Future<void> consent(bool granted) async {
    if (!_enabled) return;
    OodleRum.setTrackingConsent(
      granted ? TrackingConsent.granted : TrackingConsent.notGranted,
    );
    if (granted) {
      OodleSessionReplay.start();
    } else {
      OodleSessionReplay.stop();
    }
  }

  @override
  Future<void> replay(bool record) async {
    if (!_enabled) return;
    if (record) {
      OodleSessionReplay.start();
    } else {
      OodleSessionReplay.stop();
    }
  }

  @override
  void ready() {
    if (!_enabled || _currentView == null || _viewReady) return;
    _viewReady = true;
    OodleRum.addTiming('content_ready');
    OodleRum.reportViewLoaded();
    if (!_displayed) {
      _displayed = true;
      OodleRum.reportAppFullyDisplayed();
    }
  }

  @override
  Future<String?> sessionId() async {
    if (!_enabled) return null;
    final id = OodleRum.getSessionId();
    return id.isEmpty ? null : id;
  }

  @override
  Future<T> operation<T>(
    String name,
    String key,
    Future<T> Function() action,
  ) async {
    if (_enabled) OodleRum.startOperation(name, key: key);
    try {
      final result = await action();
      if (_enabled) OodleRum.succeedOperation(name, key: key);
      return result;
    } catch (_) {
      if (_enabled) OodleRum.failOperation(name, key: key, reason: 'error');
      rethrow;
    }
  }

  // Oodle records taps and touches from OodleRumApp, the root of its
  // session replay. It is there only when the Oodle SDK starts, so a
  // launch without Oodle has none of its cost.
  @override
  Widget wrap(Widget app) => OodleRumApp(child: app);

  @override
  List<NavigatorObserver> observers() => [_observer];
}

/// The flush interval that the Oodle SDK ships with.
const int defaultOodleFlushIntervalMs = 15000;
