import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FieldworkNative") else {
      return
    }
    // The fixture's native crash (lib/fixture_native.dart): an Objective-C
    // exception that no code catches, as a bug in a plugin or in the
    // app's platform code. It is raised after the answer, from its own
    // block on the main queue, so the crash does not go through the
    // channel.
    let channel = FlutterMethodChannel(
      name: "ai.oodle.fieldwork/native", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "crash" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let message = (call.arguments as? [String: Any])?["message"] as? String ?? "Fixture native crash"
      result(nil)
      DispatchQueue.main.async {
        NSException(
          name: NSExceptionName("FixtureNativeCrash"), reason: message, userInfo: nil
        ).raise()
      }
    }
  }
}
