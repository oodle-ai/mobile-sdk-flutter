// swift-tools-version: 5.9

import PackageDescription

// Two targets: Swift Package Manager does not mix Swift and Objective-C in
// one target. The Swift target imports the crash reporter as a module.
// CocoaPods (../oodle_rum_flutter.podspec) builds the same files as one
// module.
let package = Package(
  name: "oodle_rum_flutter",
  platforms: [
    .iOS("15.0")
  ],
  products: [
    .library(name: "oodle-rum-flutter", targets: ["oodle_rum_flutter"])
  ],
  dependencies: [
    .package(name: "FlutterFramework", path: "../FlutterFramework")
  ],
  targets: [
    // Foundation only, so it also builds and runs on macOS.
    .target(
      name: "OodleRumCrashReporter"
    ),
    .target(
      name: "oodle_rum_flutter",
      dependencies: [
        "OodleRumCrashReporter",
        .product(name: "FlutterFramework", package: "FlutterFramework"),
      ],
      resources: [
        .process("PrivacyInfo.xcprivacy")
      ]
    ),
  ]
)
