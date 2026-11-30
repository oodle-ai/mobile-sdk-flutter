/// Client spans: one OpenTelemetry span (kind client) for each sampled
/// request that this SDK traced, sent to the collector's trace path. The
/// app is then a service in Oodle APM, and the span is the parent of the
/// backend's spans: its ids are the ones in the request's trace headers.
///
/// Only a trace that this SDK started gets a span, or one that the
/// reference SDK started when both run (it sends its span to its own
/// backend, not to Oodle). A traceparent that the app set comes from a
/// tracer of its own, which sends that span itself.
library;

import '../core/clock.dart';
import '../core/config.dart';
import '../core/consent.dart';
import '../core/context.dart';
import '../core/otlp.dart';
import '../core/session.dart';
import '../core/transport.dart';
import '../version.dart';

const int _spanKindClient = 3;
const int _statusCodeError = 2;

/// The name of the SDK in the span resource (`telemetry.sdk.name`).
const String telemetrySdkName = 'oodle_rum_flutter';

class ClientRequest {
  const ClientRequest({
    required this.traceId,
    required this.spanId,
    required this.method,
    required this.url,
    required this.status,
    required this.durationMs,
    required this.aborted,
  });

  final String traceId;
  final String spanId;
  final String method;
  final String url;

  /// 0 when the request got no answer.
  final int status;
  final int durationMs;

  /// The app cancelled the request.
  final bool aborted;
}

class UrlParts {
  const UrlParts({
    required this.scheme,
    required this.host,
    required this.port,
    required this.explicitPort,
    required this.path,
  });

  final String scheme;
  final String host;

  /// The port, or the default port of the scheme.
  final int port;

  /// True when the URL names its port.
  final bool explicitPort;
  final String path;
}

final RegExp _urlRe = RegExp(
  r'^([a-z][a-z0-9+.-]*)://(?:[^@/?#]*@)?(\[[^\]]*\]|[^:/?#]*)(?::(\d+))?([^?#]*)',
  caseSensitive: false,
);

/// The parts of an absolute URL, or null.
UrlParts? urlParts(String url) {
  final m = _urlRe.firstMatch(url);
  if (m == null || (m.group(2) ?? '').isEmpty) return null;
  final scheme = m.group(1)!.toLowerCase();
  final portText = m.group(3);
  final explicit = portText == null ? null : int.tryParse(portText);
  final port =
      explicit ??
      (scheme == 'https'
          ? 443
          : scheme == 'http'
          ? 80
          : 0);
  final path = m.group(4) ?? '';
  return UrlParts(
    scheme: scheme,
    host: m.group(2)!.toLowerCase(),
    port: port,
    explicitPort: portText != null && portText.isNotEmpty,
    path: path.isEmpty ? '/' : path,
  );
}

/// The attributes of the app, as OpenTelemetry resource attributes. The
/// same values as the RUM events (`staticFields`), so a span and a
/// session of one app have the same service, version and environment.
Map<String, Object?> _resourceAttributes() {
  final f = staticFields();
  final out = <String, Object?>{
    'service.name': f['service_name'],
    'service.version': f['service_version'],
    'deployment.environment.name': f['deployment_environment_name'],
    'os.name': f['os_name'],
    'os.version': f['os_version'],
    'device.manufacturer': f['device_manufacturer'],
    'device.model.identifier': f['device_model_identifier'],
    'telemetry.sdk.name': telemetrySdkName,
    'telemetry.sdk.version': sdkVersion,
  };
  final instance = getConfig()?.instanceId;
  if (instance != null && instance.isNotEmpty) {
    out['oodle.instance_id'] = instance;
  }
  return out;
}

/// Queues the client span of one request, when the app sends them.
void recordClientSpan(ClientRequest req) {
  final config = getConfig();
  if (config == null || !config.sendClientSpans) return;
  if (req.traceId.isEmpty || req.spanId.isEmpty) return;
  if (getConsent() == TrackingConsent.notGranted) return;
  final parts = urlParts(req.url);
  // The span ends now; the duration is on a monotonic clock. Its times
  // are corrected as the times of the events are (isoTime), so a span and
  // its resource event line up.
  final end = nowMs() + clockOffset();
  final start = end - (req.durationMs < 0 ? 0 : req.durationMs);
  final failed = (req.status == 0 && !req.aborted) || req.status >= 400;
  final session = isSessionExpired() ? null : peekSession();
  final attributes = otlpAttributes({
    'http.request.method': req.method,
    // No query string or fragment, and no user info: they can hold
    // tokens, and beforeSend, which an app uses to remove them from the
    // resource event, does not see spans.
    'url.full': parts == null
        ? null
        : '${parts.scheme}://${parts.host}'
              '${parts.explicitPort ? ':${parts.port}' : ''}${parts.path}',
    'url.scheme': parts?.scheme,
    'url.path': parts?.path,
    'server.address': parts?.host,
    'server.port': parts != null && parts.port > 0 ? parts.port : null,
    'http.response.status_code': req.status > 0 ? req.status : null,
    // As the OpenTelemetry HTTP clients: the status code, or a name of the
    // failure when there was no answer.
    'error.type': req.status >= 400
        ? '${req.status}'
        : failed
        ? 'NetworkError'
        : null,
    'session.id': session?.id,
  });
  enqueue(spansBatchKey, {
    queuedSpanResourceKey: _resourceAttributes(),
    queuedSpanKey: {
      'traceId': req.traceId,
      'spanId': req.spanId,
      'name': req.method,
      'kind': _spanKindClient,
      'startTimeUnixNano': unixNano(start),
      'endTimeUnixNano': unixNano(end),
      'attributes': attributes,
      'status': failed ? {'code': _statusCodeError} : <String, Object?>{},
    },
  });
}
