/// SDK telemetry counters, sent in the `sdk_telemetry` section of the
/// envelope. The collector keeps only the names that it knows, so a new
/// name needs a collector change first.
const List<String> telemetryCounterNames = [
  'events_rate_limited',
  'events_should_send_dropped',
  'send_failures',
  'compression_failures',
  'retry_drops',
  'transport_drops',
  'replay_events_dropped',
  'replay_capture_failures',
  'replay_rebases',
  'outbox_drops',
  // A tap where the SDK found no element for the touch: Flutter internals
  // changed, and taps are not named until the SDK is updated. The
  // collector knows this counter by its first name.
  'tap_fiber_missing',
  // Exceptions that the guard caught (core/guard.dart). The app goes on,
  // so this is the only sign of a bug in the SDK.
  'sdk_internal_errors',
];

final Map<String, int> _counters = {
  for (final n in telemetryCounterNames) n: 0,
};

void incrTelemetry(String key, [int amount = 1]) {
  final current = _counters[key];
  if (current == null) return;
  _counters[key] = current + amount;
}

/// Returns the counters since the last call, or null when all are zero.
Map<String, int>? takeTelemetry() {
  if (!_counters.values.any((v) => v > 0)) return null;
  final snapshot = Map<String, int>.of(_counters);
  for (final n in telemetryCounterNames) {
    _counters[n] = 0;
  }
  return snapshot;
}

/// Test hook.
void resetTelemetry() {
  for (final n in telemetryCounterNames) {
    _counters[n] = 0;
  }
}
