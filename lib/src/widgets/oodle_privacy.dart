import 'package:flutter/widgets.dart';

import '../core/guard.dart';
import '../core/privacy.dart';

/// An `OodlePrivacy` can be far above the button that it covers (a whole
/// screen), so the lookup goes far up. The limit only stops a lookup in a
/// tree that is deeper than any real screen.
const int _maxPrivacyDepth = 500;

/// Sets the replay privacy of everything inside it.
///
/// - [PrivacyLevel.hidden]: the subtree is replaced by an empty box in
///   replays, and touches on it are not recorded.
/// - [PrivacyLevel.mask]: all text and input values in the subtree are
///   masked, and touches on it are not recorded.
/// - [PrivacyLevel.allow]: text and input values are shown, except
///   sensitive inputs such as passwords.
///
/// The nearest `OodlePrivacy` above a widget sets its level. Tap actions
/// follow the same rules: under `hidden` or `mask`, a tap has no text label.
class OodlePrivacy extends StatelessWidget {
  const OodlePrivacy({super.key, required this.level, required this.child});

  final PrivacyLevel level;
  final Widget child;

  // The replay walker finds this widget in the element tree, so the child
  // needs no wrapper and the layout of the app does not change.
  @override
  Widget build(BuildContext context) => child;
}

/// The level of the nearest `OodlePrivacy` above [element], or of
/// [element] itself, or null.
PrivacyLevel? privacyLevelOf(Element element) {
  return guard<PrivacyLevel?>(() {
    // An element that left the tree has no widget and no ancestors.
    if (!element.mounted) return null;
    final own = element.widget;
    if (own is OodlePrivacy) return own.level;
    PrivacyLevel? found;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (widget is OodlePrivacy) {
        found = widget.level;
        return false;
      }
      return ++depth < _maxPrivacyDepth;
    });
    return found;
  }, null);
}
