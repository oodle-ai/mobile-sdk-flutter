import 'package:flutter/widgets.dart';

import '../core/config.dart';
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

/// The level that [widget] sets for its subtree: the level of an
/// `OodlePrivacy`, or of a rule in [rules]
/// (`SessionReplayConfig.privacyByWidgetType`), or null.
PrivacyLevel? widgetPrivacyLevel(Widget widget, Map<Type, PrivacyLevel> rules) {
  if (widget is OodlePrivacy) return widget.level;
  return rules.isEmpty ? null : rules[widget.runtimeType];
}

/// The rules of the current configuration.
Map<Type, PrivacyLevel> privacyRules() =>
    getConfig()?.replay.privacyByWidgetType ?? const {};

/// The level of the nearest `OodlePrivacy` (or widget with a rule) above
/// [element], or of [element] itself, or null.
PrivacyLevel? privacyLevelOf(Element element) {
  return guard<PrivacyLevel?>(() {
    // An element that left the tree has no widget and no ancestors.
    if (!element.mounted) return null;
    final rules = privacyRules();
    final own = widgetPrivacyLevel(element.widget, rules);
    if (own != null) return own;
    PrivacyLevel? found;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final level = widgetPrivacyLevel(ancestor.widget, rules);
      if (level != null) {
        found = level;
        return false;
      }
      return ++depth < _maxPrivacyDepth;
    });
    return found;
  }, null);
}
