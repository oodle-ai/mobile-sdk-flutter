#
# CocoaPods build of the iOS plugin. Swift Package Manager builds the same
# sources from oodle_rum_flutter/Package.swift.
#
pubspec = File.read(File.join(__dir__, '..', 'pubspec.yaml'))

Pod::Spec.new do |s|
  s.name             = 'oodle_rum_flutter'
  s.version          = pubspec[/^version:\s*(\S+)/, 1]
  s.summary          = 'Oodle Real User Monitoring for Flutter apps.'
  s.description      = <<-DESC
The iOS part of the Oodle RUM Flutter plugin: device facts, the storage
directory, native crash capture, the main thread watchdog, memory and CPU
samples, and the background task for the last uploads.
                       DESC
  s.homepage         = 'https://docs.oodle.ai/integrations/rum/flutter'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'Oodle AI'
  s.source           = { :path => '.' }
  # One module for the Swift plugin and the Objective-C crash reporter.
  # Swift sees the public header of the crash reporter in this module.
  s.source_files        = 'oodle_rum_flutter/Sources/**/*.{h,m,swift}'
  s.public_header_files = 'oodle_rum_flutter/Sources/OodleRumCrashReporter/include/*.h'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  s.frameworks = 'UIKit', 'Network', 'QuartzCore'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.9'

  s.resource_bundles = {
    'oodle_rum_flutter_privacy' => ['oodle_rum_flutter/Sources/oodle_rum_flutter/PrivacyInfo.xcprivacy']
  }
end
