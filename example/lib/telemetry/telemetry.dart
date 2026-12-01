import 'package:flutter/widgets.dart';

import '../config.dart';
import '../model.dart';
import 'oodle.dart';
import 'reference.dart';
import 'sentry.dart';
import 'types.dart';

export 'types.dart';

final OodleTelemetry _oodle = OodleTelemetry();
final ReferenceTelemetry _reference = ReferenceTelemetry();
final SentryTelemetry _sentry = SentryTelemetry();

bool _referenceFirst = false;

/// Starts the reference SDK before Oodle on the next start(): the first
/// reference SDK with `both`, the second with `both-sentry`. Both SDKs
/// install crash handlers and error handlers, and each passes an error on
/// to the handler it found. CI runs the crash scenarios in both orders,
/// so a break in either chain shows.
void setReferenceFirst(bool value) => _referenceFirst = value;

/// Sends every call to Oodle and to one reference SDK, as an app does
/// that runs both.
class _Both implements Telemetry {
  _Both(this._reference);

  final Telemetry _reference;

  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    // One SDK inside the other, so the order in which they install their
    // handlers is the order that the CI scenario names.
    final (first, second) = _referenceFirst
        ? (_reference, _oodle as Telemetry)
        : (_oodle as Telemetry, _reference);
    var inner = '';
    final outer = await first.start(
      consent: consent,
      replay: replay,
      next: () async {
        inner = await second.start(
          consent: consent,
          replay: replay,
          next: next,
        );
      },
    );
    return _referenceFirst ? '$inner + $outer' : '$outer + $inner';
  }

  @override
  void view(String name) {
    _oodle.view(name);
    _reference.view(name);
  }

  @override
  void action(String name, [Attributes attributes = const {}]) {
    _oodle.action(name, attributes);
    _reference.action(name, attributes);
  }

  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {
    _oodle.error(error, stackTrace, attributes);
    _reference.error(error, stackTrace, attributes);
  }

  @override
  Future<void> user(User? user) async {
    await Future.wait([_oodle.user(user), _reference.user(user)]);
  }

  @override
  Future<void> consent(bool granted) async {
    await Future.wait([_oodle.consent(granted), _reference.consent(granted)]);
  }

  @override
  Future<void> replay(bool record) async {
    await Future.wait([_oodle.replay(record), _reference.replay(record)]);
  }

  @override
  void ready() {
    _oodle.ready();
    _reference.ready();
  }

  @override
  Future<String?> sessionId() => _oodle.sessionId();

  @override
  Future<T> operation<T>(
    String name,
    String key,
    Future<T> Function() action,
  ) => _oodle.operation(
    name,
    key,
    () => _reference.operation(name, key, action),
  );

  @override
  Widget wrap(Widget app) => _oodle.wrap(_reference.wrap(app));

  @override
  List<NavigatorObserver> observers() => [
    ..._oodle.observers(),
    ..._reference.observers(),
  ];
}

/// Starts no SDK. The cost runs (scripts/compare/cost.sh) use it as the
/// baseline that each SDK is measured against.
class _None implements Telemetry {
  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    await next();
    return 'No telemetry';
  }

  @override
  void view(String name) {}
  @override
  void action(String name, [Attributes attributes = const {}]) {}
  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {}
  @override
  Future<void> user(User? user) async {}
  @override
  Future<void> consent(bool granted) async {}
  @override
  Future<void> replay(bool record) async {}
  @override
  void ready() {}
  @override
  Future<String?> sessionId() async => null;
  @override
  Future<T> operation<T>(
    String name,
    String key,
    Future<T> Function() action,
  ) => action();
  @override
  Widget wrap(Widget app) => app;
  @override
  List<NavigatorObserver> observers() => const [];
}

final Map<TelemetryProvider, Telemetry> _adapters = {
  TelemetryProvider.none: _None(),
  TelemetryProvider.oodle: _oodle,
  TelemetryProvider.reference: _reference,
  TelemetryProvider.both: _Both(_reference),
  TelemetryProvider.sentry: _sentry,
  TelemetryProvider.bothSentry: _Both(_sentry),
};

const Map<TelemetryProvider, String> _names = {
  TelemetryProvider.none: 'None',
  TelemetryProvider.oodle: 'Oodle RUM',
  TelemetryProvider.reference: 'Reference RUM',
  TelemetryProvider.both: 'Oodle RUM + reference RUM',
  TelemetryProvider.sentry: 'Second reference RUM',
  TelemetryProvider.bothSentry: 'Oodle RUM + second reference RUM',
};

TelemetryProvider _provider = telemetryProvider;

/// Chooses the SDKs that the next start() starts. A CI scenario can
/// choose them for each start of the app, so one build of the fixture
/// runs every comparison. Call it before start().
void setProvider(TelemetryProvider value) => _provider = value;

TelemetryProvider currentProvider() => _provider;
String telemetryName() => _names[_provider]!;

/// The SDKs that setProvider() chose.
Telemetry get telemetry => _adapters[_provider]!;
