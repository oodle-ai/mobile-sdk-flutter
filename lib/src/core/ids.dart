import 'dart:math';

final Random _random = _makeRandom();

Random _makeRandom() {
  try {
    return Random.secure();
  } catch (_) {
    // Some platforms have no secure source.
    return Random();
  }
}

String _hex(int chars) {
  final b = StringBuffer();
  for (var i = 0; i < chars; i++) {
    b.write(_random.nextInt(16).toRadixString(16));
  }
  return b.toString();
}

/// RFC 4122 version 4 id.
String uuid() {
  final h = _hex(32).split('');
  h[12] = '4';
  h[16] = ((int.parse(h[16], radix: 16) & 0x3) | 0x8).toRadixString(16);
  final s = h.join();
  return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-'
      '${s.substring(16, 20)}-${s.substring(20)}';
}

/// Hex id of [bytes] random bytes that is never all zeros, because W3C
/// trace context treats an all-zero trace or span id as invalid.
String hexId(int bytes) {
  for (;;) {
    final id = _hex(bytes * 2);
    if (id.replaceAll('0', '').isNotEmpty) return id;
  }
}

/// A random number in [0, 1), for sampling.
double randomUnit() => _random.nextDouble();
