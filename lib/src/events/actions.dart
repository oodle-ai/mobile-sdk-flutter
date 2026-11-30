// STUB(B2)
void addAction(String name, [Map<String, Object?>? attributes]) {}
void trackEvent(String name, [Map<String, Object?>? properties]) {}
void addTiming(String name) {}
void startOperation(String name, {String? key}) {}
void succeedOperation(
  String name, {
  String? key,
  Map<String, Object?>? attributes,
}) {}
void failOperation(
  String name, {
  String? key,
  String reason = 'error',
  Map<String, Object?>? attributes,
}) {}
