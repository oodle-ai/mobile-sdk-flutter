/// Device clocks can be wrong by minutes or more, which moves events on
/// the session timeline. The SDK compares the device clock with the
/// `Date` header of collector responses and corrects the timestamps it
/// sends. Durations stay on the device clock, so they never jump.
library;

import 'dart:io' show HttpDate;

/// The `Date` header has a resolution of one second, so smaller offsets
/// are noise.
const int _minOffsetMs = 2000;

/// The server read its clock at some time in the round trip; the SDK
/// takes the middle, so the error is up to half the round trip. A longer
/// round trip says little: a send that was open while the OS stopped the
/// app in the background has a round trip of the time away. Its half is
/// an error of minutes or hours in each timestamp until the next answer.
/// Up to this time, the error stays under [_minOffsetMs].
const int _maxRoundTripMs = 2000;

/// The collector's clock is right. A `Date` header outside these years
/// comes from something on the way (a captive portal, a proxy), and is
/// not used.
final int _minServerMs = DateTime.utc(2020).millisecondsSinceEpoch;
final int _maxServerMs = DateTime.utc(2100).millisecondsSinceEpoch;

int _offsetMs = 0;

/// The device clock in milliseconds since the epoch. Tests replace it.
int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

/// Milliseconds to add to the device clock to get collector time.
int clockOffset() => _offsetMs;

/// A device time in milliseconds as a corrected ISO 8601 timestamp.
String isoTime([int? deviceMs]) {
  final ms = (deviceMs ?? nowMs()) + _offsetMs;
  try {
    return DateTime.fromMillisecondsSinceEpoch(
      ms,
      isUtc: true,
    ).toIso8601String();
  } catch (_) {
    return DateTime.now().toUtc().toIso8601String();
  }
}

/// Updates the offset from a response `Date` header. The request took the
/// time from [sentAt] to [receivedAt]; the server read its clock between
/// the two. The offset changes only when it moves by more than the
/// noise, so timestamps in one session stay in order.
void observeServerDate(String? header, int sentAt, int receivedAt) {
  if (header == null || header.isEmpty) return;
  int server;
  try {
    server = HttpDate.parse(header).millisecondsSinceEpoch;
  } catch (_) {
    return;
  }
  if (server < _minServerMs ||
      server >= _maxServerMs ||
      receivedAt < sentAt ||
      receivedAt - sentAt > _maxRoundTripMs) {
    return;
  }
  // The header drops the milliseconds, so the server time is in the
  // second after `server`.
  final measured = server + 500 - (sentAt + receivedAt) / 2;
  final next = measured.abs() >= _minOffsetMs ? measured.round() : 0;
  if ((next - _offsetMs).abs() >= _minOffsetMs) _offsetMs = next;
}

/// Test hook.
void resetClock() {
  _offsetMs = 0;
}
