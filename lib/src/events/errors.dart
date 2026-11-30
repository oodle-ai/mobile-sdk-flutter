// STUB(B2)
void addError(
  Object error, {
  StackTrace? stackTrace,
  String source = 'custom',
  Map<String, Object?>? attributes,
}) {}
void installErrorTracking() {}
void uninstallErrorTracking() {}

/// Runs [body] in a zone that records `print` lines as console events.
R runWithConsoleTracking<R>(R Function() body) => body();
Future<void> reportPendingCrash() async {}
Future<void> drainNativeEvents() async {}
