// STUB(B1)
import 'dart:async';

import 'core/config.dart';

class OodleRum {
  OodleRum._();
  static Future<bool> init(OodleRumConfig config) async => false;
  static Future<void> runApp(
    OodleRumConfig config,
    FutureOr<void> Function() appRunner,
  ) async {}
}

/// Session replay controls. Recording also needs consent `granted`.
class OodleSessionReplay {
  OodleSessionReplay._();
  static void start() {}
  static void stop() {}
  static bool get isRecording => false;
}
