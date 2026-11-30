// STUB(B1)
import 'config.dart';

TrackingConsent getConsent() => TrackingConsent.granted;
void onConsentChange(
  void Function(TrackingConsent next, TrackingConsent previous) fn,
) {}
