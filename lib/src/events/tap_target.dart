/// Finds what a tap hit: the element under the touch, and the nearest
/// widget above it with a live tap handler.
///
/// Flutter does not map a render object back to its element, so the SDK
/// walks the element tree under the `OodleRumApp` root along the hit
/// path. Every step is guarded: a failure gives no target, never an
/// exception.
library;

// The widget libraries moved to their own packages; the SDK still names
// the widgets of the Flutter SDK, which apps use today.
// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../core/config.dart';
import '../core/privacy.dart';
import '../widgets/oodle_privacy.dart';
import '../widgets/oodle_rum_app.dart';

class TapTarget {
  const TapTarget({
    required this.name,
    required this.component,
    required this.label,
    required this.path,
    required this.private,
    this.element,
  });

  /// `Button(Save draft)`
  final String name;

  /// `Button`
  final String component;

  /// `Save draft`, or empty.
  final String label;

  /// Widget path above the target, outermost first.
  final String path;

  /// True when the target is inside a hidden or masked `OodlePrivacy`
  /// subtree. The label is then empty, and the tap position must not be
  /// sent.
  final bool private;

  /// The element of the target widget. Rage taps count the taps on one
  /// target, and under `maskAll` many targets have the same name.
  final Element? element;
}

/// True when tap labels must have no text: the replay is on and masks all
/// text. With replay off nothing is recorded, so the default `maskAll`
/// does not apply, and a label keeps its text. Hidden and masked
/// `OodlePrivacy` subtrees still remove the label. The rule does not look
/// at the replay sample of the session: then one button would have a name
/// with text in some sessions and without it in others, and its taps
/// would not group.
bool masksTapText(SessionReplayConfig replay) =>
    replay.enabled && replay.textAndInputPrivacy == TextAndInputPrivacy.maskAll;

/// The name of a target without a label, as the reference SDK writes it.
/// Customers compare the action names of the two SDKs.
const String unknownLabel = 'unknown';

const int _maxDepth = 400;
const int _maxTextNodes = 500;
const int _maxLabelChars = 100;
const int _maxPathNames = 6;
const int _maxSearchElements = 20000;

/// A generic tap handler (InkWell, GestureDetector) is often the inner
/// part of a more specific widget (a button, a list tile, a chip). The
/// walk goes on this many levels above it for one.
const int _weakLookupDepth = 60;

/// A specific widget can be built from another one (an `IconButton` from
/// a private button class). The walk looks this many levels above the
/// first specific widget for one that owns it.
const int _ownerLookupDepth = 12;

/// Levels above the target where an `OodleActionName`, a `Semantics` label
/// or a `Tooltip` still names it: they wrap the widget from outside.
const int _aboveTargetDepth = 3;

/// Levels above the target where a wrapper still names it while each
/// element holds only the one below it. A widget between the wrapper and
/// the target, such as a `Material` or a `Card`, builds many elements of
/// its own.
const int _wrapperDepth = 24;

/// Generic widgets that say nothing in the widget path.
const Set<String> _genericNames = {
  'Actions',
  'AnimatedOpacity',
  'AnimatedPhysicalModel',
  'AnimatedSize',
  'ClipPath',
  'Column',
  'CustomMultiChildLayout',
  'CustomSingleChildLayout',
  'FadeTransition',
  'Flex',
  'LayoutId',
  'Material',
  'PhysicalShape',
  'Row',
  'ScaleTransition',
  'Shortcuts',
  'SlideTransition',
  'Stack',
  'Wrap',
  'Align',
  'AnimatedBuilder',
  'AnimatedDefaultTextStyle',
  'AutomaticKeepAlive',
  'Builder',
  'Center',
  'ClipRRect',
  'ClipRect',
  'ConstrainedBox',
  'Container',
  'CustomPaint',
  'DecoratedBox',
  'DefaultSelectionStyle',
  'DefaultTextStyle',
  'Directionality',
  'ExcludeSemantics',
  'Expanded',
  'Flexible',
  'Focus',
  'IconTheme',
  'IgnorePointer',
  'IndexedSemantics',
  'KeepAlive',
  'KeyedSubtree',
  'LayoutBuilder',
  'Listener',
  'ListenableBuilder',
  'MediaQuery',
  'MergeSemantics',
  'MouseRegion',
  'NotificationListener',
  'Offstage',
  'Opacity',
  'Padding',
  'PhysicalModel',
  'Positioned',
  'RawGestureDetector',
  'RepaintBoundary',
  'Semantics',
  'SizedBox',
  'StatefulBuilder',
  'Theme',
  'TickerMode',
  'Transform',
  'ValueListenableBuilder',
};

/// True for a widget name that says something in the widget path: not a
/// private class of a library, a layout helper or an inherited scope.
bool _inPath(String n) =>
    n.isNotEmpty &&
    !n.startsWith('_') &&
    !_genericNames.contains(n) &&
    !n.startsWith('Inherited') &&
    !n.endsWith('Scope') &&
    !n.endsWith('Theme');

enum _Strength { weak, strong }

class _Kind {
  const _Kind(
    this.component,
    this.strength, {
    this.searchText = true,
    this.labelFromItem = false,
  });
  final String component;
  final _Strength strength;

  /// False for icon buttons: the glyph of an icon is text, but not a
  /// label.
  final bool searchText;

  /// The label is in the item that was hit (a bottom navigation bar
  /// item), not in the whole widget.
  final bool labelFromItem;
}

/// The kind of tap target that [w] is, or null when it has no live tap
/// handler. Names follow the reference SDK.
_Kind? _classify(Widget w) {
  if (w is IconButton) {
    return w.onPressed != null
        ? const _Kind('IconButton', _Strength.strong, searchText: false)
        : null;
  }
  if (w is FloatingActionButton) {
    return w.onPressed != null
        ? const _Kind('FloatingActionButton', _Strength.strong)
        : null;
  }
  if (w is ButtonStyleButton) {
    return w.enabled ? const _Kind('Button', _Strength.strong) : null;
  }
  if (w is MaterialButton) {
    return w.enabled ? const _Kind('Button', _Strength.strong) : null;
  }
  if (w is CupertinoButton) {
    return w.enabled ? const _Kind('Button', _Strength.strong) : null;
  }
  if (w is ListTile) {
    return w.enabled && (w.onTap != null || w.onLongPress != null)
        ? const _Kind('ListTile', _Strength.strong)
        : null;
  }
  if (w is Switch) {
    return w.onChanged != null ? const _Kind('Switch', _Strength.strong) : null;
  }
  if (w is Checkbox) {
    return w.onChanged != null
        ? const _Kind('Checkbox', _Strength.strong)
        : null;
  }
  if (w is Radio) {
    // A radio in a RadioGroup has no handler of its own; only an explicit
    // `enabled: false` turns it off.
    return (w.enabled ?? true) ? const _Kind('Radio', _Strength.strong) : null;
  }
  if (w is Slider) {
    return w.onChanged != null ? const _Kind('Slider', _Strength.strong) : null;
  }
  if (w is Tab) return const _Kind('Tab', _Strength.strong);
  if (w is BottomNavigationBar) {
    return w.onTap != null
        ? const _Kind(
            'BottomNavigationBarItem',
            _Strength.strong,
            labelFromItem: true,
          )
        : null;
  }
  if (w is NavigationDestination) {
    return w.enabled
        ? const _Kind('NavigationDestination', _Strength.strong)
        : null;
  }
  if (w is PopupMenuItem) {
    return w.enabled ? const _Kind('PopupMenuItem', _Strength.strong) : null;
  }
  if (w is ActionChip) {
    return w.onPressed != null
        ? const _Kind('ActionChip', _Strength.strong)
        : null;
  }
  if (w is FilterChip) {
    return w.onSelected != null
        ? const _Kind('FilterChip', _Strength.strong)
        : null;
  }
  if (w is ChoiceChip) {
    return w.onSelected != null
        ? const _Kind('ChoiceChip', _Strength.strong)
        : null;
  }
  if (w is InputChip) {
    return w.onPressed != null || w.onSelected != null
        ? const _Kind('InputChip', _Strength.strong)
        : null;
  }
  if (w is InkResponse) {
    return w.onTap != null
        ? _Kind(
            w is InkWell ? 'InkWell' : 'InkResponse',
            _Strength.weak,
            searchText: false,
          )
        : null;
  }
  if (w is GestureDetector) {
    return w.onTap != null || w.onLongPress != null
        ? const _Kind('GestureDetector', _Strength.weak, searchText: false)
        : null;
  }
  return null;
}

/// The own tooltip of a target widget.
String _ownTooltip(Widget w) {
  final String? t = switch (w) {
    IconButton(:final tooltip) => tooltip,
    FloatingActionButton(:final tooltip) => tooltip,
    ButtonStyleButton(:final tooltip) => tooltip,
    NavigationDestination(:final tooltip) => tooltip,
    ActionChip(:final tooltip) => tooltip,
    FilterChip(:final tooltip) => tooltip,
    ChoiceChip(:final tooltip) => tooltip,
    InputChip(:final tooltip) => tooltip,
    _ => null,
  };
  return _trimmed(t);
}

/// Visible text that a target widget holds as a property.
String _ownText(Widget w) => switch (w) {
  NavigationDestination(:final label) => _trimmed(label),
  Tab(:final text) => _trimmed(text),
  _ => '',
};

String _trimmed(String? s) => s == null ? '' : s.trim();

String _tooltipMessage(Tooltip t) =>
    _trimmed(t.message ?? t.richMessage?.toPlainText());

String _semanticsLabel(Semantics s) => _trimmed(s.properties.label);

String clipLabel(String s) {
  final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length > _maxLabelChars
      ? '${one.substring(0, _maxLabelChars - 1)}…'
      : one;
}

/// Visits the subtree under [root] depth first, in child order, until
/// [visit] returns true. An `Icon` is not entered: its glyph is text, but
/// not a label. A hidden or masked `OodlePrivacy` subtree is not entered:
/// the replay does not show its text, so a tap label must not send it (a
/// list tile with a masked email in its title). Gives true when [visit]
/// stopped the walk.
bool _search(Element root, bool Function(Element e) visit) {
  var visited = 0;
  var found = false;
  void walk(Element e) {
    if (found || visited >= _maxTextNodes) return;
    visited++;
    final w = e.widget;
    if (w is OodlePrivacy &&
        (w.level == PrivacyLevel.hidden || w.level == PrivacyLevel.mask)) {
      return;
    }
    if (visit(e)) {
      found = true;
      return;
    }
    if (e.widget is Icon) return;
    e.visitChildElements(walk);
  }

  root.visitChildElements(walk);
  return found;
}

/// The first text rendered under [root], for a target without a label.
String collectText(Element root) {
  var text = '';
  _search(root, (e) {
    final w = e.widget;
    if (w is Text) {
      text = _trimmed(w.data ?? w.textSpan?.toPlainText());
    } else if (w is RichText) {
      text = _trimmed(w.text.toPlainText());
    }
    return text.isNotEmpty;
  });
  return clipLabel(text);
}

/// The first `Semantics` label under [root].
String _subtreeSemanticsLabel(Element root) {
  var label = '';
  _search(root, (e) {
    final w = e.widget;
    if (w is Semantics) label = _semanticsLabel(w);
    return label.isNotEmpty;
  });
  return label;
}

/// The first `Icon.semanticLabel` under [root].
String _iconLabel(Element root) {
  var label = '';
  _search(root, (e) {
    final w = e.widget;
    if (w is Icon) label = _trimmed(w.semanticLabel);
    return label.isNotEmpty;
  });
  return label;
}

/// The element of the deepest render object under [globalPosition], in
/// the tree under [root]. Null when nothing was hit, or when its element
/// could not be found.
({Element? element, bool hit}) hitTestElement(
  Element root,
  Offset globalPosition,
) {
  final box = root.renderObject;
  if (box is! RenderBox || !box.attached || !box.hasSize) {
    return (element: null, hit: false);
  }
  final result = BoxHitTestResult();
  box.hitTest(result, position: box.globalToLocal(globalPosition));
  RenderObject? target;
  for (final entry in result.path) {
    final t = entry.target;
    if (t is RenderObject) {
      target = t;
      break;
    }
  }
  if (target == null) return (element: null, hit: false);
  return (element: _elementOf(root, target, box), hit: true);
}

/// Finds the element of [target]. First along the render objects above
/// it, which is quick; then, for a subtree that is drawn elsewhere (an
/// overlay portal), through the whole tree, up to a limit.
Element? _elementOf(Element root, RenderObject target, RenderObject rootBox) {
  final above = <RenderObject>{};
  RenderObject? r = target;
  for (var i = 0; r != null && i < 2000; i++) {
    above.add(r);
    if (identical(r, rootBox)) break;
    r = r.parent;
  }
  Element? found;
  void along(Element e) {
    if (found != null) return;
    final ro = e.renderObject;
    if (ro == null || !above.contains(ro)) return;
    if (e is RenderObjectElement && identical(ro, target)) {
      found = e;
      return;
    }
    e.visitChildElements(along);
  }

  root.visitChildElements(along);
  if (found != null) return found;

  var visited = 0;
  void everywhere(Element e) {
    if (found != null || visited >= _maxSearchElements) return;
    visited++;
    if (e is RenderObjectElement && identical(e.renderObject, target)) {
      found = e;
      return;
    }
    e.visitChildElements(everywhere);
  }

  root.visitChildElements(everywhere);
  return found;
}

int _childCount(Element e) {
  var n = 0;
  e.visitChildElements((_) => n++);
  return n;
}

String _typeName(Widget w) {
  try {
    final s = w.runtimeType.toString();
    final cut = s.indexOf('<');
    return cut >= 0 ? s.substring(0, cut) : s;
  } catch (_) {
    return '';
  }
}

/// Resolves the tap target from the element that was hit ([start]),
/// walking up to [root]. Null when nothing there handles a tap: a tap is
/// a press, as in the reference SDK.
TapTarget? resolveTapTarget(
  Element? start, {
  Element? root,
  required bool useSemanticsLabel,
  bool maskText = false,
}) {
  if (start == null) return null;
  // The elements from the hit one up to the root, nearest first.
  final chain = <Element>[start];
  start.visitAncestorElements((a) {
    if (identical(a, root) || chain.length >= _maxDepth) return false;
    chain.add(a);
    return true;
  });

  int? weakAt;
  _Kind? weakKind;
  int? strongAt;
  _Kind? strongKind;
  for (var i = 0; i < chain.length; i++) {
    if (weakAt != null && i - weakAt > _weakLookupDepth) break;
    final kind = _classify(chain[i].widget);
    if (kind == null) continue;
    if (kind.strength == _Strength.strong) {
      strongAt = i;
      strongKind = kind;
      break;
    }
    if (weakAt == null) {
      weakAt = i;
      weakKind = kind;
    } else if (chain[weakAt].widget is GestureDetector &&
        chain[i].widget is InkResponse &&
        i - weakAt <= _ownerLookupDepth) {
      // An InkWell runs its tap through a GestureDetector that it builds.
      weakAt = i;
      weakKind = kind;
    }
  }
  // A specific widget can be built from another one: an IconButton
  // builds a private ButtonStyleButton. The outer one names the tap.
  final firstStrong = strongAt;
  if (firstStrong != null && strongKind?.component == 'Button') {
    for (
      var i = firstStrong + 1;
      i < chain.length && i - firstStrong <= _ownerLookupDepth;
      i++
    ) {
      final w = chain[i].widget;
      if (w is IconButton) {
        final k = _classify(w);
        if (k != null) {
          strongAt = i;
          strongKind = k;
        }
        break;
      }
    }
  }
  final at = strongAt ?? weakAt;
  final kind = strongKind ?? weakKind;
  if (at == null || kind == null) return null;
  final target = chain[at];

  // Names set from outside: on the path below the target, or a few
  // levels above it. Above that, a wrapper names the target only while each
  // element holds only the target: an element with more children holds
  // other widgets too, and its label names the group.
  var explicitName = '';
  var pathLabel = '';
  var tooltip = '';
  final names = <String>[];
  var wrapperTop = at;
  while (wrapperTop + 1 < chain.length &&
      wrapperTop + 1 - at <= _wrapperDepth &&
      _childCount(chain[wrapperTop + 1]) == 1) {
    wrapperTop++;
  }
  final limit = wrapperTop > at + _aboveTargetDepth
      ? wrapperTop
      : at + _aboveTargetDepth;
  for (var i = 0; i < chain.length && i <= limit; i++) {
    final w = chain[i].widget;
    if (explicitName.isEmpty && w is OodleActionName) {
      explicitName = _trimmed(w.name);
    }
    if (pathLabel.isEmpty && w is Semantics) pathLabel = _semanticsLabel(w);
    if (tooltip.isEmpty && w is Tooltip) tooltip = _tooltipMessage(w);
  }
  // The path is the target and the widgets that hold it, so taps on two
  // buttons with one name in two places can be told apart.
  for (var i = at; i < chain.length && names.length < _maxPathNames; i++) {
    final n = _typeName(chain[i].widget);
    if (_inPath(n) && (names.isEmpty || names.last != n)) names.add(n);
  }

  final level = privacyLevelOf(target);
  final isPrivate = level == PrivacyLevel.hidden || level == PrivacyLevel.mask;
  // Text that the replay masks is not sent in the action name either. The
  // OodleActionName is set by the app developer, so it is kept.
  final masked = isPrivate || (maskText && level != PrivacyLevel.allow);

  var label = explicitName;
  if (label.isEmpty && !masked) {
    // The item that was hit holds the label of a bar of items.
    final textRoot = kind.labelFromItem && weakAt != null && weakAt < at
        ? chain[weakAt]
        : target;
    if (useSemanticsLabel) {
      label = _ownTooltip(target.widget);
      if (label.isEmpty) label = pathLabel;
      if (label.isEmpty) label = tooltip;
      if (label.isEmpty) label = _subtreeSemanticsLabel(textRoot);
    }
    if (label.isEmpty) label = _ownText(target.widget);
    if (label.isEmpty && kind.searchText) label = collectText(textRoot);
    if (label.isEmpty) label = _iconLabel(textRoot);
  }
  label = clipLabel(label);
  final component = kind.component;
  return TapTarget(
    name: '$component(${label.isEmpty ? unknownLabel : label})',
    component: component,
    label: label,
    path: names.reversed.join(' > '),
    private: isPrivate,
    element: target,
  );
}
