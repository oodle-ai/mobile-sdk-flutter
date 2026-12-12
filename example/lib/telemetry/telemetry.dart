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

/// Sends every call to each of its SDKs, as an app does that runs more
/// than one.
class _Many implements Telemetry {
  _Many(this._sdks, {this.startOrder, this.gap = Duration.zero});

  /// Oodle first, when it is one of them: the order of the calls, and of
  /// the widgets and the observers.
  final List<Telemetry> _sdks;

  /// The order in which the SDKs start. Null: [_sdks], turned round when
  /// the scenario starts the reference SDK first.
  final List<Telemetry>? startOrder;

  /// The time between the starts of two SDKs.
  final Duration gap;

  @override
  Future<String> start({
    required bool consent,
    required bool replay,
    required Future<void> Function() next,
  }) async {
    // One SDK inside the other, so the order in which they install their
    // handlers is the order that the CI scenario names.
    final order =
        startOrder ?? (_referenceFirst ? _sdks.reversed.toList() : _sdks);
    final status = List.filled(order.length, '');
    Future<void> startFrom(int i) async {
      if (i == order.length) return next();
      final sdk = order[i];
      if (sdk is OodleTelemetry) sdk.otherSdkFirst = i > 0;
      status[i] = await order[i].start(
        consent: consent,
        replay: replay,
        next: () async {
          if (gap > Duration.zero) await Future<void>.delayed(gap);
          await startFrom(i + 1);
        },
      );
    }

    await startFrom(0);
    return status.join(' + ');
  }

  @override
  void view(String name) {
    for (final sdk in _sdks) {
      sdk.view(name);
    }
  }

  @override
  void action(String name, [Attributes attributes = const {}]) {
    for (final sdk in _sdks) {
      sdk.action(name, attributes);
    }
  }

  @override
  void error(
    Object error,
    StackTrace? stackTrace, [
    Attributes attributes = const {},
  ]) {
    for (final sdk in _sdks) {
      sdk.error(error, stackTrace, attributes);
    }
  }

  @override
  Future<void> user(User? user) async {
    await Future.wait([for (final sdk in _sdks) sdk.user(user)]);
  }

  @override
  Future<void> consent(bool granted) async {
    await Future.wait([for (final sdk in _sdks) sdk.consent(granted)]);
  }

  @override
  Future<void> replay(bool record) async {
    await Future.wait([for (final sdk in _sdks) sdk.replay(record)]);
  }

  @override
  void ready() {
    for (final sdk in _sdks) {
      sdk.ready();
    }
  }

  @override
  Future<String?> sessionId() => _sdks.first.sessionId();

  @override
  Future<T> operation<T>(String name, String key, Future<T> Function() action) {
    var run = action;
    for (final sdk in _sdks.reversed) {
      final inner = run;
      run = () => sdk.operation(name, key, inner);
    }
    return run();
  }

  @override
  Widget wrap(Widget app) =>
      _sdks.reversed.fold(app, (child, sdk) => sdk.wrap(child));

  @override
  List<NavigatorObserver> observers() => [
    for (final sdk in _sdks) ...sdk.observers(),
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
  TelemetryProvider.both: _Many([_oodle, _reference]),
  TelemetryProvider.sentry: _sentry,
  TelemetryProvider.bothSentry: _Many([_oodle, _sentry]),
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

Telemetry? _crashSdks;

/// Starts the SDKs of a crash case on the next start(), in [order], with
/// [gap] between them. Each of [order] is one SDK, not a pair.
void setCrashSdks(List<TelemetryProvider> order, Duration gap) {
  final start = [for (final p in order) _adapters[p]!];
  _crashSdks = _Many(
    [
      for (final sdk in <Telemetry>[_oodle, _reference, _sentry])
        if (start.contains(sdk)) sdk,
    ],
    startOrder: start,
    gap: gap,
  );
}

/// The SDKs that setProvider() or setCrashSdks() chose.
Telemetry get telemetry => _crashSdks ?? _adapters[_provider]!;
