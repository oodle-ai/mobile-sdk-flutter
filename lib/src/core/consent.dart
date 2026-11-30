import 'config.dart';

TrackingConsent _consent = TrackingConsent.granted;
final List<void Function(TrackingConsent next, TrackingConsent previous)>
_listeners = [];

TrackingConsent getConsent() => _consent;

void setConsentState(TrackingConsent next) {
  final previous = _consent;
  _consent = next;
  if (previous == next) return;
  for (final fn in List.of(_listeners)) {
    try {
      fn(next, previous);
    } catch (_) {
      // Keep notifying the other listeners.
    }
  }
}

void onConsentChange(
  void Function(TrackingConsent next, TrackingConsent previous) fn,
) {
  _listeners.add(fn);
}

/// Test hook.
void resetConsent() {
  _consent = TrackingConsent.granted;
  _listeners.clear();
}
