/// The OTLP/JSON body of the client spans (`/v1/rum/traces`, the path the
/// browser SDK's OpenTelemetry exporter posts to). It reads none of the
/// SDK's state, so the transport can build a body from spans restored
/// from the outbox of an earlier run.
library;

import 'dart:convert';

/// The keys of a queued span: the resource that sent it, and the OTLP
/// span.
const String queuedSpanResourceKey = 'resource';
const String queuedSpanKey = 'span';

/// OTLP key-value attributes. A null or empty value is left out. OTLP/JSON
/// writes a 64-bit integer as a string.
List<Map<String, Object?>> otlpAttributes(Map<String, Object?> attrs) {
  final out = <Map<String, Object?>>[];
  attrs.forEach((key, v) {
    if (v == null || v == '') return;
    if (v is num) {
      if (!v.isFinite) return;
      out.add({
        'key': key,
        'value': {'intValue': v.round().toString()},
      });
    } else {
      out.add({
        'key': key,
        'value': {'stringValue': v.toString()},
      });
    }
  });
  return out;
}

/// Nanoseconds since the epoch, as OTLP/JSON writes them: a string.
String unixNano(int ms) => '${ms < 0 ? 0 : ms}000000';

/// One ExportTraceServiceRequest. Spans of one resource share one entry.
/// An outbox written by an older app version can hold spans of another
/// resource (an app update changed its version), so they are grouped.
String buildTraceBody(
  List<Map<String, Object?>> items, {
  required String name,
  required String version,
}) {
  final byResource =
      <String, ({Map<String, Object?> resource, List<Object?> spans})>{};
  for (final item in items) {
    final span = item[queuedSpanKey];
    if (span is! Map) continue;
    final raw = item[queuedSpanResourceKey];
    final resource = <String, Object?>{};
    if (raw is Map) {
      raw.forEach((Object? k, Object? v) {
        if (k is String) resource[k] = v;
      });
    }
    String key;
    try {
      key = jsonEncode(resource);
    } catch (_) {
      key = '';
    }
    byResource
        .putIfAbsent(key, () => (resource: resource, spans: <Object?>[]))
        .spans
        .add(span);
  }
  return jsonEncode({
    'resourceSpans': [
      for (final g in byResource.values)
        {
          'resource': {'attributes': otlpAttributes(g.resource)},
          'scopeSpans': [
            {
              'scope': {'name': name, 'version': version},
              'spans': g.spans,
            },
          ],
        },
    ],
  });
}
