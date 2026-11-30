/// Trace ids and the trace headers of each propagator.
library;

import 'config.dart';
import 'ids.dart';

class TraceIds {
  const TraceIds({
    required this.traceId,
    required this.spanId,
    required this.sampled,
  });

  /// 32 hex characters.
  final String traceId;

  /// 16 hex characters.
  final String spanId;
  final bool sampled;
}

TraceIds newTraceIds(double sampleRate) {
  return TraceIds(
    traceId: hexId(16),
    spanId: hexId(8),
    sampled: randomUnit() * 100 < sampleRate,
  );
}

String? _hexToDecimal(String hex) {
  try {
    return BigInt.parse(hex, radix: 16).toString();
  } catch (_) {
    return null;
  }
}

/// Header names in lower case, as the resource tracker compares them.
Map<String, String> tracingHeaders(TraceIds ids, List<Propagator> propagators) {
  final out = <String, String>{};
  final flag = ids.sampled ? '01' : '00';
  for (final p in propagators) {
    switch (p) {
      case Propagator.tracecontext:
        out['traceparent'] = '00-${ids.traceId}-${ids.spanId}-$flag';
      case Propagator.b3:
        out['b3'] = '${ids.traceId}-${ids.spanId}-${ids.sampled ? '1' : '0'}';
      case Propagator.b3multi:
        out['x-b3-traceid'] = ids.traceId;
        out['x-b3-spanid'] = ids.spanId;
        out['x-b3-sampled'] = ids.sampled ? '1' : '0';
      case Propagator.datadog:
        // In this format the ids are the low 64 bits in decimal; the high
        // 64 bits go in the tags header.
        if (ids.traceId.length != 32) continue;
        final traceLow = _hexToDecimal(ids.traceId.substring(16));
        final parent = _hexToDecimal(ids.spanId);
        if (traceLow != null && parent != null) {
          out['x-datadog-trace-id'] = traceLow;
          out['x-datadog-parent-id'] = parent;
          out['x-datadog-sampling-priority'] = ids.sampled ? '1' : '0';
          out['x-datadog-origin'] = 'rum';
          out['x-datadog-tags'] = '_dd.p.tid=${ids.traceId.substring(0, 16)}';
        }
    }
  }
  return out;
}
