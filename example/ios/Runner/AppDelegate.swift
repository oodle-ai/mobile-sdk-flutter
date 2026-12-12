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
    // The fixture's native faults (lib/fixture_native.dart): bugs as in a
    // plugin or in the app's platform code. Each comes after the answer, from
    // its own block on the main queue, so it does not go through the channel.
    let channel = FlutterMethodChannel(
      name: "ai.oodle.fieldwork/native", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      let arguments = call.arguments as? [String: Any]
      let fault: () -> Void
      switch call.method {
      case "crash":
        let message = arguments?["message"] as? String ?? "Fixture native crash"
        fault = {
          NSException(
            name: NSExceptionName("FixtureNativeCrash"), reason: message, userInfo: nil
          ).raise()
        }
      case "fault":
        switch arguments?["kind"] as? String {
        case "segv":
          fault = { UnsafeMutablePointer<Int>(bitPattern: 0x10)?.pointee = 1 }
        case "trap":
          fault = { fatalError("Fixture Swift trap") }
        default:
          result(FlutterMethodNotImplemented)
          return
        }
      case "block":
        // The main thread sleeps. The simulator takes only debug builds, where
        // the Oodle watchdog does not run, so CI does not use this on iOS.
        let seconds = Double(arguments?["ms"] as? Int ?? 0) / 1000
        fault = { Thread.sleep(forTimeInterval: seconds) }
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
      DispatchQueue.main.async(execute: fault)
    }
  }
}
