import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/version.dart';

void main() {
  test('sdkVersion matches pubspec.yaml', () {
    // The envelope header sends sdkVersion, and the publish workflow
    // checks the tag against pubspec.yaml. A release with the two apart
    // reports the wrong version.
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final version = RegExp(
      r'^version:\s*(\S+)\s*$',
      multiLine: true,
    ).firstMatch(pubspec)?.group(1);
    expect(version, isNotNull);
    expect(sdkVersion, version);
  });
}
