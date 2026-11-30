import 'package:flutter/services.dart';

/// The example's own native code (MainActivity.kt, AppDelegate.swift),
/// which ends the app with a native crash, as a bug in a plugin or in the
/// app's platform code does. It is not part of the SDK.
const MethodChannel _channel = MethodChannel('ai.oodle.fieldwork/native');

/// The message of the native crash. scripts/ci/check-scenarios.mjs keeps
/// a copy of it.
const String nativeCrashMessage = 'Fixture native crash';

/// Ends the app: Android throws an exception on the main thread, iOS
/// raises an Objective-C exception that no code catches. Both SDKs must
/// report it at the next start.
Future<void> crashNatively() async {
  await _channel.invokeMethod<void>('crash', {'message': nativeCrashMessage});
}
