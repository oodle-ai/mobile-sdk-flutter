import 'dart:io' show HttpDate;

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_flutter/src/core/clock.dart';

String httpDate(int ms) =>
    HttpDate.format(DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true));

void main() {
  setUp(resetClock);

  final device = DateTime.utc(2026).millisecondsSinceEpoch;

  test('corrects a device clock that is behind the server', () {
    final server = device + 5 * 60000;
    observeServerDate(httpDate(server), device - 100, device + 100);
    expect((clockOffset() - 5 * 60000).abs(), lessThanOrEqualTo(1000));
    expect(
      DateTime.parse(isoTime(device)).millisecondsSinceEpoch - device,
      clockOffset(),
    );
  });

  test('ignores an offset smaller than the header resolution', () {
    observeServerDate(httpDate(device + 800), device, device + 50);
    expect(clockOffset(), 0);
  });

  test('keeps the offset when a new measurement is close to it', () {
    observeServerDate(httpDate(device + 60000), device, device);
    final first = clockOffset();
    observeServerDate(httpDate(device + 61000), device, device);
    expect(clockOffset(), first);
  });

  test('ignores an answer with a long round trip', () {
    // A send that was open while the app was away: the OS stopped the app
    // for 10 minutes before it read the answer. The server read its clock
    // at once, so the middle of the round trip is 5 minutes late.
    observeServerDate(httpDate(device), device, device + 10 * 60000);
    expect(clockOffset(), 0);
    expect(isoTime(device), '2026-01-01T00:00:00.000Z');
  });

  test('ignores a missing or bad header', () {
    observeServerDate(null, 0, 1);
    observeServerDate('not a date', 0, 1);
    expect(clockOffset(), 0);
  });

  test('ignores a date that is not a collector clock (a captive portal, a '
      'proxy)', () {
    for (final header in [
      'Thu, 01 Jan 1970 00:00:00 GMT',
      'Fri, 31 Dec 9999 23:59:59 GMT',
    ]) {
      observeServerDate(header, device, device + 10);
      expect(clockOffset(), 0, reason: header);
      expect(isoTime(device), '2026-01-01T00:00:00.000Z', reason: header);
    }
  });

  test('never throws from isoTime', () {
    expect(() => isoTime(8640000000000000 + 1), returnsNormally);
    expect(() => isoTime(-8640000000000000 - 1), returnsNormally);
    expect(DateTime.tryParse(isoTime(1 << 62)), isNotNull);
  });
}
