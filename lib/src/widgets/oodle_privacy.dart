// STUB(B3)
import 'package:flutter/widgets.dart';

import '../core/privacy.dart';

class OodlePrivacy extends StatelessWidget {
  const OodlePrivacy({super.key, required this.level, required this.child});
  final PrivacyLevel level;
  final Widget child;
  @override
  Widget build(BuildContext context) => child;
}

/// The level of the nearest `OodlePrivacy` above [element], or null.
PrivacyLevel? privacyLevelOf(Element element) => null;
