import 'dart:io' show Platform;

import 'logger.dart';
import 'privacy.dart';

/// The batch flush interval when the app does not set one.
const int defaultFlushIntervalMs = 15000;
const int _defaultReplaySampleRate = 10;

enum TrackingConsent {
  granted('granted'),
  notGranted('not-granted'),
  pending('pending');

  const TrackingConsent(this.wireName);
  final String wireName;
}

/// Trace header formats.
enum Propagator { tracecontext, b3, b3multi, datadog }

enum TextAndInputPrivacy {
  maskSensitiveInputs('mask-sensitive-inputs'),
  maskAllInputs('mask-all-inputs'),
  maskAll('mask-all');

  const TextAndInputPrivacy(this.wireName);
  final String wireName;
}

enum ImagePrivacy {
  maskAll('mask-all');

  const ImagePrivacy(this.wireName);
  final String wireName;
}

enum TouchPrivacy { show, hide }

/// A request URL that gets trace headers.
///
/// [match] is a `String`, a `RegExp` or a `bool Function(String url)`. A
/// string without a scheme matches the request host and its subdomains
/// (`api.example.com` matches `eu.api.example.com`). A string with a
/// scheme matches by prefix. A `RegExp` or a function gets the full URL.
class TracingUrl {
  const TracingUrl(
    this.match, {
    this.propagators = const [Propagator.tracecontext],
  });
  final Object match;
  final List<Propagator> propagators;
}

class SessionReplayConfig {
  const SessionReplayConfig({
    this.enabled = true,
    this.sampleRate = _defaultReplaySampleRate,
    this.textAndInputPrivacy = TextAndInputPrivacy.maskAll,
    this.imagePrivacy = ImagePrivacy.maskAll,
    this.touchPrivacy = TouchPrivacy.show,
    this.startRecordingImmediately = true,
    this.privacyByWidgetType = const {},
  });

  /// Replay turned off.
  static const SessionReplayConfig disabled = SessionReplayConfig(
    enabled: false,
  );

  final bool enabled;

  /// Percentage of sampled sessions that record a replay. Default 10.
  /// Replay costs the most UI thread time, device storage and network of
  /// all features, so the default records only a sample of sessions.
  final num sampleRate;

  /// Default `maskAll`, as other mobile RUM SDKs: no text of the app is
  /// recorded unless the app allows it (`OodlePrivacy(level: allow)`, or
  /// a lower level here). It also keeps text out of tap action names.
  final TextAndInputPrivacy textAndInputPrivacy;

  /// Images are recorded as placeholders.
  final ImagePrivacy imagePrivacy;
  final TouchPrivacy touchPrivacy;

  /// When false, recording waits for `OodleSessionReplay.start()`.
  final bool startRecordingImmediately;

  /// A privacy level for each use of a widget type, as if each one were
  /// in an `OodlePrivacy` of that level: `{CardNumberField:
  /// PrivacyLevel.hidden}`. The type must be the exact type of the
  /// widget (a subtype does not match). An `OodlePrivacy` inside the
  /// widget sets the level of its own subtree. Tap names follow the same
  /// levels.
  final Map<Type, PrivacyLevel> privacyByWidgetType;
}

/// Called for each event before it is queued. Return the event (changed
/// or not) to keep it, or null to drop it.
typedef BeforeSend = Map<String, Object?>? Function(Map<String, Object?> event);

class OodleRumConfig {
  const OodleRumConfig({
    required this.instanceId,
    required this.apiKey,
    required this.endpoint,
    required this.service,
    this.env = '',
    this.version,
    this.build,
    this.trackingConsent = TrackingConsent.granted,
    this.sessionSampleRate = 100,
    this.trackInteractions = true,
    this.useSemanticsLabel = true,
    this.trackResources = true,
    this.trackErrors = true,
    this.reportSilentFlutterErrors = false,
    this.trackConsole = true,
    this.allowedTracingUrls = const [],
    this.traceSampleRate = 100,
    this.sendClientSpans = true,
    this.nativeCrashReporting = true,
    this.trackAnrs = true,
    this.anrThresholdMs,
    this.longTaskThresholdMs = 200,
    this.vitals = true,
    this.tags = const {},
    this.sessionReplay = const SessionReplayConfig(),
    this.flushIntervalMs = defaultFlushIntervalMs,
    this.verbosity = Verbosity.warn,
    this.beforeSend,
  });

  /// Oodle instance ID.
  final String instanceId;

  /// RUM API key. It can only write RUM data, so it is safe in an app.
  final String apiKey;

  /// Collector URL, for example `https://<instance>-rum.collector.oodle.ai`.
  final String endpoint;

  /// Application name.
  final String service;
  final String env;

  /// App version. Default: the native app version.
  final String? version;

  /// App build number. Default: the native build number.
  final String? build;
  final TrackingConsent trackingConsent;

  /// Percentage of sessions to track.
  final num sessionSampleRate;

  /// Record taps (needs `OodleRumApp` above the app).
  final bool trackInteractions;

  /// Use semantics labels and tooltips to name taps.
  final bool useSemanticsLabel;

  /// Record HTTP requests made with `dart:io` (`package:http`, dio).
  final bool trackResources;

  /// Record Flutter and Dart errors.
  final bool trackErrors;

  /// Record the Flutter errors that Flutter marks as silent
  /// (`FlutterErrorDetails.silent`), such as an image that did not load.
  /// Flutter does not print them in release builds, and most are not
  /// bugs of the app.
  final bool reportSilentFlutterErrors;

  /// Record `print` lines with error or warning words, and
  /// `debugPrint` lines, as console events.
  final bool trackConsole;

  /// Requests that get trace headers: `String`, `RegExp`,
  /// `bool Function(String)` or [TracingUrl].
  final List<Object> allowedTracingUrls;

  /// Percentage of traced requests marked as sampled.
  final num traceSampleRate;

  /// Send a client span for each sampled request that gets trace headers.
  final bool sendClientSpans;

  /// Native crash capture.
  final bool nativeCrashReporting;

  /// ANR (Android) and app hang (iOS) detection.
  final bool trackAnrs;

  /// Main thread stall that counts. Default 5000 on Android, 2000 on iOS.
  final int? anrThresholdMs;

  /// UI isolate stall that counts as a long task; 0 turns it off.
  final int longTaskThresholdMs;

  /// Frame rate, frozen frames, memory and CPU per view.
  final bool vitals;

  /// Tags added to every event. Values become strings.
  final Map<String, Object> tags;
  final SessionReplayConfig sessionReplay;
  final int flushIntervalMs;
  final Verbosity verbosity;
  final BeforeSend? beforeSend;
}

class ResolvedTracingUrl {
  const ResolvedTracingUrl(this.test, this.propagators);
  final bool Function(String url) test;
  final List<Propagator> propagators;
}

class ResolvedConfig {
  ResolvedConfig({
    required this.instanceId,
    required this.apiKey,
    required this.endpoint,
    required this.service,
    required this.env,
    required this.version,
    required this.build,
    required this.trackingConsent,
    required this.sessionSampleRate,
    required this.trackInteractions,
    required this.useSemanticsLabel,
    required this.trackResources,
    required this.trackErrors,
    required this.reportSilentFlutterErrors,
    required this.trackConsole,
    required this.tracingUrls,
    required this.traceSampleRate,
    required this.sendClientSpans,
    required this.nativeCrashReporting,
    required this.trackAnrs,
    required this.anrThresholdMs,
    required this.longTaskThresholdMs,
    required this.vitals,
    required this.tags,
    required this.replay,
    required this.flushIntervalMs,
    required this.verbosity,
    required this.beforeSend,
  });

  final String instanceId;
  final String apiKey;
  final String endpoint;
  final String service;
  final String env;
  final String? version;
  final String? build;
  final TrackingConsent trackingConsent;
  final double sessionSampleRate;
  final bool trackInteractions;
  final bool useSemanticsLabel;
  final bool trackResources;
  final bool trackErrors;
  final bool reportSilentFlutterErrors;
  final bool trackConsole;
  final List<ResolvedTracingUrl> tracingUrls;
  final double traceSampleRate;
  final bool sendClientSpans;
  final bool nativeCrashReporting;
  final bool trackAnrs;
  final int anrThresholdMs;

  /// 0 when long tasks are off.
  final int longTaskThresholdMs;
  final bool vitals;
  final Map<String, String> tags;

  /// Always a resolved value: `enabled` false when replay is off.
  final SessionReplayConfig replay;
  final int flushIntervalMs;
  final Verbosity verbosity;
  final BeforeSend? beforeSend;
}

double _rate(num? value, num fallback) {
  final n = (value ?? fallback).toDouble();
  if (!n.isFinite) return fallback.toDouble();
  return n.clamp(0, 100).toDouble();
}

bool _hostMatches(String host, String pattern) {
  final h = host.toLowerCase();
  final p = pattern.toLowerCase().replaceFirst(RegExp(r'^\*\.'), '');
  return h == p || h.endsWith('.$p');
}

final RegExp _schemeRe = RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false);

/// The lower-case host of [url], or '' when it has none.
String urlHost(String url) {
  final m = RegExp(
    r'^[a-z][a-z0-9+.-]*://(?:[^@/?#]*@)?(\[[^\]]*\]|[^:/?#]*)',
    caseSensitive: false,
  ).firstMatch(url);
  return m == null ? '' : (m.group(1) ?? '').toLowerCase();
}

/// A test for one `allowedTracingUrls` entry, or null for an entry of
/// another type.
bool Function(String)? toUrlTest(Object match) {
  if (match is bool Function(String)) {
    return (url) {
      try {
        return match(url);
      } catch (_) {
        return false;
      }
    };
  }
  if (match is RegExp) return match.hasMatch;
  if (match is! String) return null;
  // A full URL prefix ("https://api.example.com/v1") matches by prefix;
  // a bare host matches the host and its subdomains.
  if (_schemeRe.hasMatch(match)) {
    // The prefix must end where a host or path part ends: otherwise
    // "https://api.example.com" also matched
    // "https://api.example.com.evil.net", and that host got the headers.
    if (RegExp(r'[/?#=&]$').hasMatch(match)) {
      return (url) => url.startsWith(match);
    }
    return (url) =>
        url.startsWith(match) &&
        RegExp(r'^(?:$|[/?#:])').hasMatch(url.substring(match.length));
  }
  return (url) {
    final host = urlHost(url);
    return host.isNotEmpty && _hostMatches(host, match);
  };
}

List<ResolvedTracingUrl> _resolveTracing(List<Object> urls) {
  final out = <ResolvedTracingUrl>[];
  for (final entry in urls) {
    if (entry is TracingUrl) {
      final test = toUrlTest(entry.match);
      if (test == null) continue;
      out.add(
        ResolvedTracingUrl(
          test,
          entry.propagators.isEmpty
              ? const [Propagator.tracecontext]
              : entry.propagators,
        ),
      );
    } else {
      final test = toUrlTest(entry);
      if (test != null) {
        out.add(ResolvedTracingUrl(test, const [Propagator.tracecontext]));
      }
    }
  }
  return out;
}

final RegExp _privateHost = RegExp(
  r'^(localhost|127\.\d+\.\d+\.\d+|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|'
  r'172\.(1[6-9]|2\d|3[01])\.\d+\.\d+|\[::1\]|[^.]+\.local|[^.]+\.test)$',
  caseSensitive: false,
);

/// Returns an error message, or null when the endpoint is usable. Plain
/// HTTP is accepted only for loopback and private hosts, because the API
/// key travels in a header. The Android emulator reaches the host at
/// 10.0.2.2, which is a private host.
String? checkEndpoint(String endpoint) {
  if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(endpoint)) {
    return 'endpoint must be an http(s) URL, got "$endpoint"';
  }
  final host = urlHost(endpoint);
  if (host.isEmpty) return 'endpoint has no host: "$endpoint"';
  if (RegExp(r'^http:', caseSensitive: false).hasMatch(endpoint) &&
      !_privateHost.hasMatch(host)) {
    return 'endpoint must use https for a public host, got "$endpoint"';
  }
  return null;
}

Map<String, String> stringifyTags(Map<String, Object?>? tags) {
  final out = <String, String>{};
  if (tags == null) return out;
  tags.forEach((k, v) {
    if (v != null) out[k] = v.toString();
  });
  return out;
}

/// The operating system, for defaults that differ. Tests replace it.
String Function() platformOS = () {
  try {
    return Platform.operatingSystem;
  } catch (_) {
    return 'unknown';
  }
};

/// The resolved configuration, or an error message.
({ResolvedConfig? config, String? error}) resolveConfig(OodleRumConfig input) {
  for (final (name, value) in [
    ('instanceId', input.instanceId),
    ('apiKey', input.apiKey),
    ('endpoint', input.endpoint),
    ('service', input.service),
  ]) {
    if (value.trim().isEmpty) {
      return (config: null, error: '"$name" is required');
    }
  }
  final endpoint = input.endpoint.trim().replaceFirst(RegExp(r'/+$'), '');
  final endpointError = checkEndpoint(endpoint);
  if (endpointError != null) return (config: null, error: endpointError);

  final r = input.sessionReplay;
  final anr = input.anrThresholdMs;
  final longTask = input.longTaskThresholdMs;
  final config = ResolvedConfig(
    instanceId: input.instanceId.trim(),
    apiKey: input.apiKey.trim(),
    endpoint: endpoint,
    service: input.service.trim(),
    env: input.env,
    version: (input.version?.isEmpty ?? true) ? null : input.version,
    build: (input.build?.isEmpty ?? true) ? null : input.build,
    trackingConsent: input.trackingConsent,
    sessionSampleRate: _rate(input.sessionSampleRate, 100),
    trackInteractions: input.trackInteractions,
    useSemanticsLabel: input.useSemanticsLabel,
    trackResources: input.trackResources,
    trackErrors: input.trackErrors,
    reportSilentFlutterErrors: input.reportSilentFlutterErrors,
    trackConsole: input.trackConsole,
    tracingUrls: _resolveTracing(input.allowedTracingUrls),
    traceSampleRate: _rate(input.traceSampleRate, 100),
    sendClientSpans: input.sendClientSpans,
    nativeCrashReporting: input.nativeCrashReporting,
    trackAnrs: input.trackAnrs,
    anrThresholdMs: anr != null && anr > 0
        ? (anr > 60000 ? 60000 : anr)
        : (platformOS() == 'ios' ? 2000 : 5000),
    longTaskThresholdMs: longTask <= 0 ? 0 : (longTask < 50 ? 50 : longTask),
    vitals: input.vitals,
    tags: stringifyTags(input.tags),
    replay: SessionReplayConfig(
      enabled: r.enabled,
      sampleRate: _rate(r.sampleRate, _defaultReplaySampleRate),
      textAndInputPrivacy: r.textAndInputPrivacy,
      imagePrivacy: ImagePrivacy.maskAll,
      touchPrivacy: r.touchPrivacy,
      startRecordingImmediately: r.startRecordingImmediately,
      privacyByWidgetType: Map.unmodifiable(r.privacyByWidgetType),
    ),
    flushIntervalMs: input.flushIntervalMs >= 1000
        ? input.flushIntervalMs
        : defaultFlushIntervalMs,
    verbosity: input.verbosity,
    beforeSend: input.beforeSend,
  );
  return (config: config, error: null);
}

ResolvedConfig? _current;

void setConfig(ResolvedConfig? c) {
  _current = c;
}

ResolvedConfig? getConfig() => _current;
