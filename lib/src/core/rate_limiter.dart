import 'clock.dart';

const int _ratePerSec = 50;
const int _burst = 200;

class _Bucket {
  _Bucket(this.tokens, this.lastRefill);
  double tokens;
  int lastRefill;
}

final Map<String, _Bucket> _buckets = {};

/// Token bucket per event type. A build loop that throws or logs on
/// every frame must not flood the queue and push out the events that
/// explain it.
bool tryConsume(String category) {
  final now = nowMs();
  final b = _buckets.putIfAbsent(
    category,
    () => _Bucket(_burst.toDouble(), now),
  );
  final refill = b.tokens + ((now - b.lastRefill) / 1000) * _ratePerSec;
  b.tokens = refill > _burst ? _burst.toDouble() : refill;
  b.lastRefill = now;
  if (b.tokens >= 1) {
    b.tokens--;
    return true;
  }
  return false;
}

/// Test hook.
void resetBuckets() {
  _buckets.clear();
}
