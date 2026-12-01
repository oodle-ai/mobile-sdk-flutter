// The app of scripts/ci/build-oldest.sh: the code that an app on the
// oldest supported Flutter writes to start the SDK. It lives here, not in
// the workflow, so `flutter analyze` and `dart format` check it, and an
// API change breaks the check job and not only the build-oldest job.
// widgets.dart: material.dart is deprecated on newer Flutter, and the
// check job analyzes this file there.
import 'package:flutter/widgets.dart';
import 'package:oodle_flutter/oodle_flutter.dart';

Future<void> main() => OodleRum.runApp(
  const OodleRumConfig(
    instanceId: 'inst',
    apiKey: 'key',
    endpoint: 'https://inst.collector.oodle.ai',
    service: 'oldest',
  ),
  () => runApp(
    const OodleRumApp(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Text('ok'),
      ),
    ),
  ),
);
