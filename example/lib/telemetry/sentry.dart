// The second reference SDK, set up as an app sets it up, for the
// comparison in scripts/compare/ (REFERENCE=sentry). It touches the same
// app hooks as the Oodle SDK: the HTTP client, the Flutter and platform
// error handlers, the native crash handlers, session replay, navigation
// and taps. Keep it a peer of reference.dart: each hook that the first
// reference SDK uses has its counterpart here. Only this file, the
// package name and the provider id name the second reference SDK.
import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:oodle_rum_flutter/oodle_rum_flutter.dart' show OodlePrivacy;
import 'package:sentry_flutter/sentry_flutter.dart';

import '../config.dart';
import '../model.dart';
import '../network.dart';
import 'types.dart';

bool _debug = false;

/// Starts the second reference SDK with its debug log on the next
/// start(), to find why it sends nothing.
void setSentryDebug(bool on) => _debug = on;

/// The tag that holds the launch name, from the action
/// `scenario:<launch name>` of each CI scenario. scripts/compare/parity.mjs
/// finds the data of a launch by it, as it finds the launch in the other
/// SDKs by the action.
const String launchTag = 'fixture.scenario';

/// The tag that holds an id of this process, set before the app runs.
/// The data that the SDK sends before the launch action (the first
/// screen, the app start) has only this tag. parity.mjs links it to the
/// launch through the events that have both tags.
const String processTag = 'fixture.process';

/// The category of the breadcrumb of a custom action. The SDK has no
/// action event: an app records an action as a breadcrumb, which goes out
/// with the next error or transaction.
const String actionCategory = 'action';

String _newProcessId() {
  final random = Random.secure();
  return List.generate(16, (_) => random.nextInt(16).toRadixString(16)).join();
}

class SentryTelemetry implements Telemetry {
  bool _enabled = false;
  bool _consent = true;
  bool _replay = true;
  bool _viewReady = false;
  final String _processId = _newProcessId();
  SentryNavigatorObserver? _observer;

  void _configure(SentryFlutterOptions options) {
    options
      ..dsn = sentryDsn
      ..environment = 'ci'
      ..release = 'fieldwork-one-flutter@1.0.0'
      ..dist = '1'
      ..debug = _debug
      // Dart errors (the Flutter and platform error handlers, which call
      // the handlers that they found), native crashes, ANRs on Android and
      // app hangs on iOS. These are the defaults; they are set here
      // because the comparison depends on them.
      ..enableNativeCrashHandling = true
      ..anrEnabled = true
      ..enableAppHangTracking = true
      ..enableAutoSessionTracking = true
      // Performance tracing records the screens (navigation), the app
      // start, the frames and the HTTP requests. The SDK traces nothing
      // without a sample rate. Every launch is traced, as the other SDKs
      // record every session.
      ..tracesSampleRate = 1.0
      ..enableTimeToFullDisplayTracing = true
      ..enableUserInteractionBreadcrumbs = true
      ..enableUserInteractionTracing = true
      // The trace headers go only to the app's API, as the other SDKs
      // send theirs only to apiHost. W3C traceparent stays off, the SDK's
      // default: the SDK adds its own `sentry-trace` header, and the Oodle
      // SDK adds the traceparent.
      ..tracePropagationTargets.clear()
      ..tracePropagationTargets.add(apiHost);
    // Session replay: every session when the launch has replay, as the
    // other SDKs record every session. The masks are the Oodle SDK's
    // `maskAllInputs` and its image default: text shows, text fields and
    // images are masked, and so is an OodlePrivacy area.
    options.replay.sessionSampleRate = _replay ? 1.0 : 0.0;
    options.replay.onErrorSampleRate = _replay ? 1.0 : 0.0;
    // mask() is the SDK's documented way to mask a widget type; it is
    // marked experimental.
    options.privacy
      ..maskAllText = false
      ..maskAllImages = true
      // ignore: experimental_member_use
      ..mask<EditableText>()
      // ignore: experimental_member_use
      ..mask<OodlePrivacy>();
    // With the Oodle SDK on, the HTTP breadcrumbs also see no Oodle
    // upload: the Oodle SDK sends with its own client, which the SDK does
    // not wrap. The shipped settings (cost runs) are the same: the SDK
    // sends each envelope at once and has no upload settings.
  }

  Future<void> _tagProcess() async {
    await Sentry.configureScope((s) => s.setTag(processTag, _processId));
  }

  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    _replay = replay;
    _consent = consent;
    if (!consent) {
      // The SDK has no consent state: an app starts it only after the
      // user agrees (see consent()).
      await next();
      return 'Second reference SDK waits for consent';
    }
    // SentryFlutter.init installs the Flutter and platform error handlers
    // (each calls the handler that it found), makes the binding, starts
    // the native SDK, then runs the app in the zone it was called in and
    // waits for it.
    await SentryFlutter.init(
      _configure,
      appRunner: () async {
        _enabled = Sentry.isEnabled;
        if (_enabled) {
          await _tagProcess();
          setHttpClientWrapper((inner) => SentryHttpClient(client: inner));
        }
        await next();
      },
    );
    if (!_enabled) return 'Second reference SDK failed to start';
    return replay
        ? 'Second reference SDK enabled'
        : 'Second reference SDK enabled without replay';
  }

  @override
  void view(String name) {
    _viewReady = false;
  }

  @override
  void action(String name, [Attributes attributes = const {}]) {
    if (!_enabled) return;
    if (name.startsWith('scenario:')) {
      final launch = name.substring('scenario:'.length);
      unawaited(
        Future.sync(
          () => Sentry.configureScope((s) => s.setTag(launchTag, launch)),
        ),
      );
    }
    unawaited(
      Sentry.addBreadcrumb(
        Breadcrumb(
          category: actionCategory,
          message: name,
          data: attributes,
          type: 'user',
        ),
      ),
    );
  }

  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {
    if (!_enabled) return;
    unawaited(
      Sentry.captureException(
        error,
        stackTrace: stackTrace,
        withScope: (scope) => scope.setContexts('attributes', attributes),
      ),
    );
  }

  @override
  Future<void> user(User? user) async {
    if (!_enabled) return;
    // The SDK has no call that ends its session; its session goes on
    // with the new user.
    await Sentry.configureScope(
      (s) => s.setUser(
        user == null
            ? null
            : SentryUser(
                id: user.id,
                name: user.name,
                data: {'business.role': user.role.name},
              ),
      ),
    );
  }

  /// The SDK has no consent API. An app that asks for consent starts the
  /// SDK only after the user agrees, and closes it when the user takes
  /// consent back: close() stops the native SDK too, so nothing more is
  /// sent. A new grant starts the SDK again, without an app runner.
  @override
  Future<void> consent(bool granted) async {
    if (granted == _consent) return;
    _consent = granted;
    if (!granted) {
      if (_enabled) {
        _enabled = false;
        setHttpClientWrapper(null);
        await Sentry.close();
      }
      return;
    }
    await SentryFlutter.init(_configure);
    _enabled = Sentry.isEnabled;
    if (_enabled) {
      await _tagProcess();
      setHttpClientWrapper((inner) => SentryHttpClient(client: inner));
    }
  }

  /// The SDK has no call that stops or starts its replay after start:
  /// the sample rate at start decides it for the session.
  @override
  Future<void> replay(bool record) async {}

  /// Time to full display of the screen that the navigator observer
  /// opened.
  @override
  void ready() {
    if (!_enabled || _viewReady) return;
    _viewReady = true;
    final display = SentryFlutter.currentDisplay();
    if (display != null) unawaited(display.reportFullyDisplayed());
  }

  /// The SDK gives no session id to the app.
  @override
  Future<String?> sessionId() async => null;

  @override
  Future<T> operation<T>(
    String name,
    String key,
    Future<T> Function() action,
  ) => action();

  // SentryWidget holds the tap breadcrumbs (SentryUserInteractionWidget)
  // and the root of session replay (SentryScreenshotWidget).
  @override
  Widget wrap(Widget app) => _enabled ? SentryWidget(child: app) : app;

  @override
  List<NavigatorObserver> observers() {
    if (!_enabled) return const [];
    // Made after init: the observer reads the SDK's options when it is
    // made.
    return [_observer ??= SentryNavigatorObserver()];
  }
}
