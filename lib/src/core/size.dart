const int _maxVisitedNodes = 500000;

/// Byte estimate for a JSON value.
///
/// It walks the whole object graph and does not count a nested object as
/// a fixed size. rrweb full snapshots and mutation batches keep all of
/// their weight below the top level, so a shallow estimate gives a
/// snapshot of megabytes as about 100 bytes, and every size limit that
/// uses it stops working.
///
/// Callers only compare the result with a limit, so give [limit] to stop
/// the walk as soon as the value is known to be over it.
int estimateJsonBytes(Object? value, [int? limit]) {
  final max = limit ?? 1 << 62;
  var total = 0;
  var visited = 0;
  final stack = <Object?>[value];
  while (stack.isNotEmpty) {
    if (total >= max) return total;
    if (++visited > _maxVisitedNodes) return total;
    final v = stack.removeLast();
    if (v == null) {
      total += 4;
    } else if (v is String) {
      total += v.length + 2;
    } else if (v is num) {
      total += 8;
    } else if (v is bool) {
      total += 5;
    } else if (v is List<Object?>) {
      total += 2 + v.length;
      stack.addAll(v);
    } else if (v is Map<Object?, Object?>) {
      total += 2;
      v.forEach((k, child) {
        total += k.toString().length + 4;
        stack.add(child);
      });
    }
  }
  return total;
}
