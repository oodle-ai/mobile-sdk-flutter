/// Walks the Element tree under the replay root and describes each view
/// that draws something as a wireframe: a box with a position, colors, and
/// text. `rrweb.dart` turns wireframes into replay events and applies the
/// privacy masking.
///
/// The snapshot has the same form as the one that the native walkers of the
/// React Native SDK give, so both SDKs share `rrweb.dart` and the player.
///
/// One walk runs in one synchronous pass on the UI isolate, after a frame,
/// when the trees are laid out and painted. The React Native walkers run in
/// slices of a few milliseconds and give the main thread back between
/// slices. That does not work here: the Element tree can change at the next
/// frame, and a walk that goes on across frames would mix two screens and
/// read render objects that wait for layout. So the walk has a total time
/// budget ([walkBudgetMs]) and a node limit instead. When it stops early,
/// the snapshot is `truncated`: the views after the last node are kept as
/// they were, not removed.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

// The walk reads the Material and Cupertino widgets that draw what the
// render tree does not show (switches, input decorations, themes). These
// libraries move to packages of their own; until the SDK depends on them,
// it reads them from the framework.
// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart'
    show CupertinoCheckbox, CupertinoRadio, CupertinoSwitch;
import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show DarwinPlatformViewController;

import '../core/clock.dart';
import '../core/guard.dart';
import '../core/privacy.dart';
import '../widgets/oodle_privacy.dart';
import 'rrweb.dart';

/// UI isolate time of one walk. A longer walk stops ("truncated").
const int walkBudgetMs = 40;

/// A drawing without a known content (a `CustomPaint`) is drawn again at
/// most this often. Its content cannot be read, so it is drawn to see.
const int vectorRefreshMs = 5000;

/// A larger drawing is a placeholder: its picture would be too big to send.
const double vectorMaxDp = 640;
const double vectorMaxScale = 2;

const String _pngDataUrl = 'data:image/png;base64,';

/// Id slots of one render object. A render object can give more than one
/// wireframe: its own box, a box that a widget above it describes (an
/// input, a switch, a hidden subtree, an input decoration), and the lines
/// of a border that is not the same on all sides.
const int _slotOwn = 0;
const int _slotWidget = 1;
const int _slotSides = 2;

final List<Expando<int>> _ids = [
  for (var i = 0; i < _slotSides + 4; i++) Expando<int>('oodle-replay-id'),
];
int _nextId = 1;

/// The id of a wireframe of [ro]. It is stable for the life of the render
/// object, so the replay updates a view and does not replace it.
int _idOf(RenderObject ro, int slot) {
  final ids = _ids[slot];
  final known = ids[ro];
  if (known != null) return known;
  final id = _nextId++;
  // JavaScript reads the ids as numbers: stay in the safe range.
  if (_nextId >= 0x1fffffffffffff) _nextId = 1;
  ids[ro] = id;
  return id;
}

/// The newest picture of each drawing, and when it was taken.
class _Picture {
  const _Picture(this.key, this.data, this.at);
  final String key;
  final String data;
  final int at;
}

final Expando<_Picture> _pictures = Expando('oodle-replay-picture');

/// Drawings whose picture is encoded now.
final Expando<bool> _encoding = Expando('oodle-replay-encoding');

/// The device lines of a paragraph. A text layout of every paragraph on
/// every walk would be a large part of its time.
class _Lines {
  const _Lines(this.text, this.constraints, this.scaler, this.result);
  final InlineSpan text;
  final Constraints constraints;
  final TextScaler scaler;
  final ({String lines, double? lineHeight})? result;
}

final Expando<_Lines> _lineCache = Expando('oodle-replay-lines');

/// A frame was drawn, or a picture is ready, since the last walk. When
/// nothing was drawn, the screen is the same, so the walk is skipped. This
/// keeps an idle screen from costing UI isolate time.
bool _changed = true;
bool _frameHookArmed = false;

/// True when the screen can differ from the last walk.
bool screenChangedSinceWalk() => _changed;

void _armFrameHook() {
  if (_frameHookArmed) return;
  _frameHookArmed = true;
  safePostFrame(() {
    _frameHookArmed = false;
    _changed = true;
  });
}

/// Test hook.
void resetWalker() {
  _changed = true;
  _frameHookArmed = false;
  _webViewTypes.clear();
}

/// Walks the tree under [root]. Returns null when [root] has no laid out
/// box. Call it after a frame (see `recorder.dart`), never during a build,
/// layout or paint.
WireframeSnapshot? captureWireframes(
  Element root, {
  int maxNodes = 2000,
  int budgetMs = walkBudgetMs,
}) {
  if (!root.mounted) return null;
  final ro = root.renderObject;
  if (ro is! RenderBox || !ro.attached || !_laidOut(ro)) return null;
  final size = ro.size;
  if (size.isEmpty) return null;
  final walk = _Walk(ro, maxNodes, budgetMs * 1000, _devicePixelRatio(root));
  walk.run(root);
  _changed = false;
  _armFrameHook();
  return WireframeSnapshot(
    width: _round(size.width),
    height: _round(size.height),
    nodes: walk.nodes,
    truncated: walk.truncated,
    masks: walk.masks.isEmpty ? null : walk.masks,
  );
}

double _devicePixelRatio(Element root) {
  // findAncestorWidgetOfExactType and not View.of: a lookup that depends
  // on an inherited widget would make the app's element rebuild with it.
  final view = root.findAncestorWidgetOfExactType<View>()?.view;
  if (view != null) return view.devicePixelRatio;
  final views = ui.PlatformDispatcher.instance.views;
  return views.isEmpty ? 1 : views.first.devicePixelRatio;
}

/// True when the size of [ro] can be read. In a debug build a render object
/// that waits for layout asserts on its size.
bool _laidOut(RenderBox ro) {
  if (!ro.hasSize) return false;
  if (kDebugMode && ro.debugNeedsLayout) return false;
  return true;
}

double _round(double v) => (v * 10).roundToDouble() / 10;

/// Color as CSS #rrggbbaa.
String _css(Color c) {
  String byte(double v) =>
      (v.clamp(0.0, 1.0) * 255).round().toRadixString(16).padLeft(2, '0');
  return '#${byte(c.r)}${byte(c.g)}${byte(c.b)}${byte(c.a)}';
}

/// Icon fonts draw glyphs from the Unicode private use area, and the replay
/// has no copy of the font, so the glyph is sent as a picture. An emoji
/// (surrogate pairs) is sent as a picture too.
bool isIconGlyph(String text) {
  if (text.isEmpty || text.length > 4) return false;
  for (final unit in text.codeUnits) {
    final pua = unit >= 0xE000 && unit <= 0xF8FF;
    final surrogate = unit >= 0xD800 && unit <= 0xDFFF;
    if (!pua && !surrogate) return false;
  }
  return true;
}

/// Keyboards and autofill hints of inputs that are masked at every level,
/// as the native walkers of the React Native SDK define them.
final List<TextInputType> _sensitiveKeyboards = [
  TextInputType.emailAddress,
  TextInputType.phone,
  TextInputType.visiblePassword,
  TextInputType.streetAddress,
];

const Set<String> _sensitiveHints = {
  AutofillHints.password,
  AutofillHints.newPassword,
  AutofillHints.oneTimeCode,
  AutofillHints.email,
  AutofillHints.telephoneNumber,
  AutofillHints.creditCardNumber,
  AutofillHints.fullStreetAddress,
  AutofillHints.postalAddress,
};

bool _isSensitive(EditableText field) {
  if (field.obscureText) return true;
  if (_sensitiveKeyboards.contains(field.keyboardType)) return true;
  final hints = field.autofillHints;
  return hints != null && hints.any(_sensitiveHints.contains);
}

/// Widget types whose name says they are a web view. A web view plugin
/// draws in a platform view; this tells the replay what it is.
final Map<Type, bool> _webViewTypes = {};

bool _isWebViewWidget(Widget widget) {
  return _webViewTypes.putIfAbsent(
    widget.runtimeType,
    () => widget.runtimeType.toString().contains('WebView'),
  );
}

bool _isPlatformView(RenderObject ro) =>
    ro is PlatformViewRenderBox ||
    ro is RenderAndroidView ||
    ro is RenderDarwinPlatformView<DarwinPlatformViewController> ||
    ro is TextureBox;

/// The opacity that [ro] applies to itself and its children.
double _opacityOf(RenderObject ro) {
  if (ro is RenderOpacity) return ro.opacity;
  if (ro is RenderAnimatedOpacityMixin<RenderObject>) {
    return ro.opacity.value;
  }
  if (ro is RenderSliverOpacity) return ro.opacity;
  return 1;
}

/// True when [ro] cuts its children to its own box.
bool _clipsChildren(RenderObject ro) {
  if (ro is RenderClipRect) return ro.clipBehavior != Clip.none;
  if (ro is RenderClipRRect) return ro.clipBehavior != Clip.none;
  if (ro is RenderClipRSuperellipse) return ro.clipBehavior != Clip.none;
  if (ro is RenderClipOval) return ro.clipBehavior != Clip.none;
  if (ro is RenderClipPath) return ro.clipBehavior != Clip.none;
  if (ro is RenderPhysicalModel) return ro.clipBehavior != Clip.none;
  if (ro is RenderPhysicalShape) return ro.clipBehavior != Clip.none;
  if (ro is RenderStack) return ro.clipBehavior != Clip.none;
  if (ro is RenderAbstractViewport) return true;
  return false;
}

/// The value of a switch, a check box or a radio button, or null when
/// [e] is not one of them.
bool? _toggleValue(Element e) {
  final widget = e.widget;
  if (widget is Switch) return widget.value;
  if (widget is CupertinoSwitch) return widget.value;
  if (widget is Checkbox) return widget.value == true;
  if (e is StatefulElement) {
    final state = e.state;
    if (state is ToggleableStateMixin<StatefulWidget>) {
      return state.value == true;
    }
  }
  return null;
}

/// The size of the control that a toggle paints. Material and Cupertino
/// paint it at a fixed size in the middle of the box, and a parent can
/// stretch the box (a switch in a list is as wide as the list).
Size _toggleSize(Element e) {
  final widget = e.widget;
  if (widget is CupertinoSwitch) return const Size(51, 31);
  if (widget is Switch) {
    final material3 = _themeOf(e)?.useMaterial3 ?? true;
    return material3 ? const Size(52, 32) : const Size(33, 14);
  }
  if (widget is Checkbox) return const Size.square(Checkbox.width);
  if (widget is CupertinoCheckbox) {
    return const Size.square(CupertinoCheckbox.width);
  }
  if (widget is CupertinoRadio<Object?>) return const Size.square(14);
  // A Material radio button: a circle of radius 8, with a line of 2.
  return const Size.square(18);
}

ThemeData? _themeOf(Element e) =>
    e.findAncestorWidgetOfExactType<Theme>()?.data;

/// The radius and the side of a shape, for a box of [size].
({double radius, BorderSide? side}) _shape(ShapeBorder shape, Size size) {
  final side = shape is OutlinedBorder ? shape.side : null;
  final half = math.min(size.width, size.height) / 2;
  double radius = 0;
  if (shape is CircleBorder || shape is StadiumBorder) {
    radius = half;
  } else if (shape is RoundedRectangleBorder) {
    radius = shape.borderRadius.resolve(TextDirection.ltr).topLeft.x;
  } else if (shape is RoundedSuperellipseBorder) {
    radius = shape.borderRadius.resolve(TextDirection.ltr).topLeft.x;
  } else if (shape is ContinuousRectangleBorder) {
    // A continuous corner looks about half as round as a circular one.
    radius = shape.borderRadius.resolve(TextDirection.ltr).topLeft.x / 2;
  }
  return (radius: math.min(radius, half), side: side);
}

Color? _gradientColor(Gradient? g) =>
    g == null || g.colors.isEmpty ? null : g.colors.first;

/// The style of the first text that a span draws, with the styles of its
/// parents applied.
TextStyle _firstStyle(InlineSpan root) {
  TextStyle? found;
  void visit(InlineSpan span, TextStyle inherited) {
    if (found != null) return;
    final style = span.style == null ? inherited : inherited.merge(span.style);
    if (span is TextSpan) {
      final text = span.text;
      if (text != null && text.isNotEmpty) {
        found = style;
        return;
      }
      for (final child in span.children ?? const <InlineSpan>[]) {
        visit(child, style);
        if (found != null) return;
      }
    }
  }

  visit(root, const TextStyle());
  return found ?? root.style ?? const TextStyle();
}

bool _hasPlaceholder(InlineSpan span) {
  var found = false;
  span.visitChildren((s) {
    if (s is PlaceholderSpan) found = true;
    return !found;
  });
  return found;
}

String? _alignName(TextAlign align, TextDirection? direction) {
  final rtl = direction == TextDirection.rtl;
  switch (align) {
    case TextAlign.center:
      return 'center';
    case TextAlign.right:
      return 'right';
    case TextAlign.end:
      return rtl ? null : 'right';
    case TextAlign.start:
      return rtl ? 'right' : null;
    case TextAlign.left:
    case TextAlign.justify:
      return null;
  }
}

/// The text of a paragraph with the line breaks of its layout, as the
/// device drew it, and the height of its first line. The replay draws the
/// same lines and does not wrap them again in another font. The layout is
/// made again from the paragraph's own settings, because a render
/// paragraph does not show its lines.
({String lines, double? lineHeight})? _deviceLines(RenderParagraph p) {
  final constraints = p.constraints;
  final cached = _lineCache[p];
  if (cached != null &&
      identical(cached.text, p.text) &&
      cached.constraints == constraints &&
      cached.scaler == p.textScaler) {
    return cached.result;
  }
  ({String lines, double? lineHeight})? result;
  // A layout with placeholders needs the sizes of the inline widgets.
  if (!_hasPlaceholder(p.text)) {
    final painter = TextPainter(
      text: p.text,
      textAlign: p.textAlign,
      textDirection: p.textDirection,
      textScaler: p.textScaler,
      maxLines: p.maxLines,
      ellipsis: p.overflow == TextOverflow.ellipsis ? '…' : null,
      locale: p.locale,
      strutStyle: p.strutStyle,
      textWidthBasis: p.textWidthBasis,
      textHeightBehavior: p.textHeightBehavior,
    );
    try {
      final widthMatters = p.softWrap || p.overflow == TextOverflow.ellipsis;
      painter.layout(
        minWidth: constraints.minWidth,
        maxWidth: widthMatters ? constraints.maxWidth : double.infinity,
      );
      final metrics = painter.computeLineMetrics();
      final plain = p.text.toPlainText(includeSemanticsLabels: false);
      final lines = <String>[];
      var offset = 0;
      while (offset < plain.length && lines.length < metrics.length) {
        final range = painter.getLineBoundary(TextPosition(offset: offset));
        if (range.end <= offset) {
          // An empty line: a line break right after another one.
          lines.add('');
          offset++;
          continue;
        }
        lines.add(
          plain.substring(math.max(range.start, offset), range.end).trimRight(),
        );
        offset = range.end;
        if (offset < plain.length && plain.codeUnitAt(offset) == 0x0A) {
          offset++;
        }
      }
      if (lines.isNotEmpty) {
        if (painter.didExceedMaxLines &&
            p.overflow == TextOverflow.ellipsis &&
            !lines.last.endsWith('…')) {
          lines[lines.length - 1] = '${lines.last}…';
        }
        result = (
          lines: lines.join('\n'),
          lineHeight: metrics.isEmpty ? null : metrics.first.height,
        );
      }
    } finally {
      painter.dispose();
    }
  }
  _lineCache[p] = _Lines(p.text, constraints, p.textScaler, result);
  return result;
}

/// A box on the screen: the render object, its box in root coordinates,
/// the part of it that its clipping parents show, and its scale.
class _Geo {
  const _Geo(this.ro, this.rect, this.visible, this.scaleX, this.scaleY);
  final RenderBox ro;
  final Rect rect;
  final Rect visible;
  final double scaleX;
  final double scaleY;
}

/// An element still to visit, with what its parents give it.
class _Item {
  const _Item(
    this.element, {
    required this.clip,
    required this.alpha,
    required this.privacy,
    required this.parentRo,
    required this.parentTransform,
    required this.hint,
    required this.webView,
  });

  final Element element;
  final Rect clip;
  final double alpha;
  final String? privacy;

  /// The render object of the nearest render object element above, and
  /// its transform to the root. A child's transform is made from them, so
  /// the walk does not go up to the root for each node.
  final RenderObject? parentRo;
  final Matrix4? parentTransform;

  /// The hint of the input decoration above, while the input is empty.
  /// The input sends it as `ph`; the text that draws it is not sent twice.
  final String? hint;

  /// A web view widget is above.
  final bool webView;
}

class _Walk {
  _Walk(this.root, this.maxNodes, this.budgetUs, this.dpr);

  final RenderBox root;
  final int maxNodes;
  final int budgetUs;
  final double dpr;
  final int now = nowMs();
  final List<Wireframe> nodes = [];

  /// Visible areas of `OodlePrivacy` mask subtrees, [x, y, w, h]. Touches
  /// there are not recorded.
  final List<List<double>> masks = [];
  bool truncated = false;

  /// Elements to visit, last on top. Children go on in reverse, so the
  /// walk is in draw order.
  final List<_Item> _stack = [];

  void run(Element start) {
    final screen = Offset.zero & root.size;
    _stack.add(
      _Item(
        start,
        clip: screen,
        alpha: 1,
        privacy: null,
        parentRo: null,
        parentTransform: null,
        hint: null,
        webView: false,
      ),
    );
    final clock = Stopwatch()..start();
    while (_stack.isNotEmpty) {
      if (nodes.length >= maxNodes || clock.elapsedMicroseconds > budgetUs) {
        truncated = true;
        break;
      }
      final item = _stack.removeLast();
      try {
        _visit(item);
      } catch (_) {
        // A subtree that cannot be read (a render object in a state that
        // the walk does not expect) is left out; the rest is recorded.
      }
    }
  }

  Matrix4? _transform(RenderObject ro, RenderObject? parent, Matrix4? t) {
    if (identical(ro, root)) return Matrix4.identity();
    if (parent != null && t != null && identical(ro.parent, parent)) {
      if (!parent.paintsChild(ro)) return null;
      final out = t.clone();
      parent.applyPaintTransform(ro, out);
      return out;
    }
    return ro.getTransformTo(root);
  }

  /// The box of [ro] under [item], or null when it is not on the screen.
  _Geo? _box(RenderObject? ro, _Item item) {
    if (ro is! RenderBox || !ro.attached || !_laidOut(ro)) return null;
    final t = _transform(ro, item.parentRo, item.parentTransform);
    if (t == null) return null;
    return _geo(ro, t, item.clip);
  }

  _Geo? _geo(RenderBox ro, Matrix4 t, Rect clip) {
    final size = ro.size;
    if (size.isEmpty) return null;
    final rect = MatrixUtils.transformRect(t, Offset.zero & size);
    final visible = rect.intersect(clip);
    if (visible.width <= 0 || visible.height <= 0) return null;
    double scale(double a, double b) {
      final s = a / b;
      return s.isFinite && s > 0 ? s : 1;
    }

    return _Geo(
      ro,
      rect,
      visible,
      scale(rect.width, size.width),
      scale(rect.height, size.height),
    );
  }

  Wireframe _node(
    RenderObject ro,
    int slot,
    String kind,
    Rect rect,
    Rect visible,
    double alpha,
  ) {
    final n = Wireframe(
      id: _idOf(ro, slot),
      k: kind,
      x: _round(rect.left),
      y: _round(rect.top),
      w: _round(rect.width),
      h: _round(rect.height),
    );
    if (alpha < 0.99) n.o = _round(alpha);
    if (visible != rect) {
      n.c = [
        _round(visible.top - rect.top),
        _round(rect.right - visible.right),
        _round(rect.bottom - visible.bottom),
        _round(visible.left - rect.left),
      ];
    }
    return n;
  }

  Wireframe _boxNode(_Geo g, int slot, String kind, double alpha) =>
      _node(g.ro, slot, kind, g.rect, g.visible, alpha);

  void _children(Element e, _Item next) {
    final kids = <Element>[];
    try {
      // Offstage, Overlay, IndexedStack, viewports and lists give only the
      // children that are on the screen.
      e.debugVisitOnstageChildren(kids.add);
    } catch (_) {
      kids.clear();
      e.visitChildren(kids.add);
    }
    for (var i = kids.length - 1; i >= 0; i--) {
      _stack.add(
        _Item(
          kids[i],
          clip: next.clip,
          alpha: next.alpha,
          privacy: next.privacy,
          parentRo: next.parentRo,
          parentTransform: next.parentTransform,
          hint: next.hint,
          webView: next.webView,
        ),
      );
    }
  }

  void _visit(_Item item) {
    final e = item.element;
    if (!e.mounted) return;
    final widget = e.widget;
    var privacy = item.privacy;
    var hint = item.hint;
    var webView = item.webView;
    var clip = item.clip;
    var alpha = item.alpha;
    var parentRo = item.parentRo;
    var parentTransform = item.parentTransform;

    if (widget is OodlePrivacy) {
      final g = _box(e.renderObject, item);
      if (g == null) return;
      switch (widget.level) {
        case PrivacyLevel.hidden:
          nodes.add(_boxNode(g, _slotWidget, WireframeKind.hidden, alpha));
          return;
        case PrivacyLevel.mask:
          privacy = 'mask';
          masks.add([
            _round(g.visible.left),
            _round(g.visible.top),
            _round(g.visible.width),
            _round(g.visible.height),
          ]);
        case PrivacyLevel.allow:
          privacy = 'allow';
      }
    }
    if (widget is Visibility && !widget.visible) return;
    if (widget is SliverVisibility && !widget.visible) return;
    if (!webView && _isWebViewWidget(widget)) webView = true;
    if (widget is InputDecorator) {
      _decorator(e, widget, item, alpha);
      final text = widget.decoration.hintText;
      hint = widget.isEmpty && text != null && text.isNotEmpty ? text : null;
    }
    if (widget is EditableText) {
      _input(e, widget, item, privacy, hint);
      return;
    }
    final on = _toggleValue(e);
    if (on != null) {
      _toggle(e, on, item);
      return;
    }

    if (e is RenderObjectElement) {
      final ro = e.renderObject;
      if (!ro.attached) return;
      final t = _transform(ro, parentRo, parentTransform);
      if (t == null) return;
      if (ro is RenderBox) {
        if (!_laidOut(ro)) return;
        if (ro is RenderOffstage && ro.offstage) return;
        final g = _geo(ro, t, clip);
        if (g == null) return;
        alpha *= _opacityOf(ro);
        if (alpha <= 0.01) return;
        if (_describe(e, ro, g, alpha, privacy, hint, webView)) return;
        if (_clipsChildren(ro)) clip = g.visible;
      } else if (ro is RenderSliver) {
        final geometry = ro.geometry;
        if (geometry == null || !geometry.visible) return;
        alpha *= _opacityOf(ro);
        if (alpha <= 0.01) return;
      }
      parentRo = ro;
      parentTransform = t;
    }

    _children(
      e,
      _Item(
        e,
        clip: clip,
        alpha: alpha,
        privacy: privacy,
        parentRo: parentRo,
        parentTransform: parentTransform,
        hint: hint,
        webView: webView,
      ),
    );
  }

  /// Adds the wireframes of a render object. Returns true when its
  /// children are not walked.
  bool _describe(
    Element e,
    RenderBox ro,
    _Geo g,
    double alpha,
    String? privacy,
    String? hint,
    bool webView,
  ) {
    if (ro is RenderParagraph) {
      _text(ro, g, alpha, privacy, hint);
      // Inline widgets (WidgetSpan) are children of the paragraph.
      return false;
    }
    if (ro is RenderImage) {
      nodes.add(_boxNode(g, _slotOwn, WireframeKind.image, alpha));
      return true;
    }
    if (_isPlatformView(ro)) {
      final kind = webView ? WireframeKind.webView : WireframeKind.platform;
      nodes.add(_boxNode(g, _slotOwn, kind, alpha));
      return true;
    }
    if (ro is RenderCustomPaint) {
      final painter = ro.painter;
      // A painter behind a child that sizes itself decorates the child;
      // the child is walked. Only a foreground painter (a scroll bar, an
      // input border) draws nothing that the walk can show.
      if (painter != null &&
          !(ro.child != null && ro.preferredSize == Size.zero)) {
        _vector(g, alpha, privacy, null, painter.paint);
      }
      return false;
    }
    final widget = e.widget;
    if (widget is ColoredBox) {
      _paintedBox(g, alpha, bg: widget.color);
      return false;
    }
    if (ro is RenderDecoratedBox) {
      _decoration(ro.decoration, g, alpha);
      return false;
    }
    if (ro is RenderPhysicalModel) {
      final radius = ro.shape == BoxShape.circle
          ? math.min(ro.size.width, ro.size.height) / 2
          : (ro.borderRadius?.topLeft.x ?? 0);
      _paintedBox(g, alpha, bg: ro.color, radius: radius);
      return false;
    }
    if (ro is RenderPhysicalShape) {
      final clipper = ro.clipper;
      final shape = clipper is ShapeBorderClipper
          ? _shape(clipper.shape, ro.size)
          : (radius: 0.0, side: null);
      _paintedBox(
        g,
        alpha,
        bg: ro.color,
        radius: shape.radius,
        side: shape.side,
      );
      return false;
    }
    return false;
  }

  /// A box with a fill, a border or both. Nothing when it paints nothing.
  void _paintedBox(
    _Geo g,
    double alpha, {
    Color? bg,
    double radius = 0,
    BorderSide? side,
    String kind = WireframeKind.box,
    int slot = _slotOwn,
  }) {
    final hasBg = bg != null && bg.a > 0;
    final hasBorder =
        side != null &&
        side.style != BorderStyle.none &&
        side.width > 0 &&
        side.color.a > 0;
    if (!hasBg && !hasBorder && kind == WireframeKind.box) return;
    final n = _boxNode(g, slot, kind, alpha);
    if (hasBg) n.bg = _css(bg);
    if (hasBorder) {
      n.bw = _round(side.width * g.scaleX);
      n.bc = _css(side.color);
    }
    if (radius > 0) n.r = _round(radius * g.scaleX);
    nodes.add(n);
  }

  void _decoration(Decoration d, _Geo g, double alpha) {
    if (d is BoxDecoration) {
      final radius = d.shape == BoxShape.circle
          ? math.min(g.ro.size.width, g.ro.size.height) / 2
          : (d.borderRadius?.resolve(TextDirection.ltr).topLeft.x ?? 0);
      final bg = d.color ?? _gradientColor(d.gradient);
      final kind = d.image != null ? WireframeKind.image : WireframeKind.box;
      final border = d.border;
      BorderSide? uniform;
      if (border is Border && border.isUniform) uniform = border.top;
      if (border is BorderDirectional && border.isUniform) uniform = border.top;
      _paintedBox(g, alpha, bg: bg, radius: radius, side: uniform, kind: kind);
      if (uniform == null && border != null) _sides(border, g, alpha);
      return;
    }
    if (d is ShapeDecoration) {
      final shape = _shape(d.shape, g.ro.size);
      final kind = d.image != null ? WireframeKind.image : WireframeKind.box;
      _paintedBox(
        g,
        alpha,
        bg: d.color ?? _gradientColor(d.gradient),
        radius: shape.radius,
        side: shape.side,
        kind: kind,
      );
    }
  }

  /// The sides of a border that is not the same on all sides (a divider,
  /// an underline), each as a thin box of its color.
  void _sides(BoxBorder border, _Geo g, double alpha) {
    BorderSide left = BorderSide.none, right = BorderSide.none;
    if (border is Border) {
      left = border.left;
      right = border.right;
    } else if (border is BorderDirectional) {
      left = border.start;
      right = border.end;
    }
    final r = g.rect;
    final sides = <(BorderSide, Rect Function(double))>[
      (border.top, (w) => Rect.fromLTWH(r.left, r.top, r.width, w)),
      (border.bottom, (w) => Rect.fromLTWH(r.left, r.bottom - w, r.width, w)),
      (left, (w) => Rect.fromLTWH(r.left, r.top, w, r.height)),
      (right, (w) => Rect.fromLTWH(r.right - w, r.top, w, r.height)),
    ];
    for (var i = 0; i < sides.length; i++) {
      final (side, place) = sides[i];
      if (side.style == BorderStyle.none || side.width <= 0) continue;
      if (side.color.a <= 0) continue;
      final scale = i < 2 ? g.scaleY : g.scaleX;
      _line(
        g.ro,
        _slotSides + i,
        place(side.width * scale),
        g,
        side.color,
        alpha,
      );
    }
  }

  void _line(
    RenderObject ro,
    int slot,
    Rect rect,
    _Geo g,
    Color color,
    double alpha,
  ) {
    // The clip of the box is the clip of its line.
    final clip = g.visible == g.rect ? rect : g.visible;
    final visible = rect.intersect(clip);
    if (visible.width <= 0 || visible.height <= 0) return;
    final n = _node(ro, slot, WireframeKind.box, rect, visible, alpha);
    n.bg = _css(color);
    nodes.add(n);
  }

  void _text(
    RenderParagraph p,
    _Geo g,
    double alpha,
    String? privacy,
    String? hint,
  ) {
    final raw = p.text.toPlainText(includeSemanticsLabels: false);
    final text = raw.replaceAll('￼', '');
    if (hint != null && text == hint) return;
    final style = _firstStyle(p.text);
    final color =
        style.color ?? style.foreground?.color ?? const Color(0xFF000000);
    final fontSize = p.textScaler.scale(style.fontSize ?? kDefaultFontSize);
    if (isIconGlyph(text)) {
      final content =
          '$text|${_css(color)}|${style.fontFamily ?? ''}|$fontSize';
      _vector(g, alpha, privacy, content, (canvas, size) {
        final painter = TextPainter(
          text: p.text,
          textAlign: p.textAlign,
          textDirection: p.textDirection,
          textScaler: p.textScaler,
        );
        try {
          painter.layout(minWidth: size.width, maxWidth: size.width);
          painter.paint(canvas, Offset.zero);
        } finally {
          painter.dispose();
        }
      });
      return;
    }
    if (text.trim().isEmpty) return;
    final n = _boxNode(g, _slotOwn, WireframeKind.text, alpha);
    final laid = _deviceLines(p);
    n.tx = laid?.lines ?? text;
    if (laid != null) n.ln = true;
    n.tc = _css(color);
    n.fs = _round(fontSize * g.scaleY);
    final weight = style.fontWeight?.value ?? 400;
    if (weight != 400) n.fw = weight;
    final spacing = style.letterSpacing;
    if (spacing != null && spacing != 0) n.ls = _round(spacing * g.scaleX);
    final lineHeight =
        laid?.lineHeight ??
        (style.height != null ? style.height! * fontSize : null);
    if (lineHeight != null && lineHeight > 0) {
      n.lh = _round(lineHeight * g.scaleY);
    }
    final align = _alignName(p.textAlign, p.textDirection);
    if (align != null) n.ta = align;
    if (privacy != null) n.pv = privacy;
    nodes.add(n);
  }

  void _input(
    Element e,
    EditableText field,
    _Item item,
    String? privacy,
    String? hint,
  ) {
    final g = _box(e.renderObject, item);
    if (g == null) return;
    final n = _boxNode(g, _slotWidget, WireframeKind.input, item.alpha);
    n.tx = field.controller.text;
    if (hint != null) n.ph = hint;
    final style = field.style;
    final scaler = field.textScaler ?? TextScaler.noScaling;
    n.tc = _css(style.color ?? const Color(0xFF000000));
    n.fs = _round(scaler.scale(style.fontSize ?? kDefaultFontSize) * g.scaleY);
    final weight = style.fontWeight?.value ?? 400;
    if (weight != 400) n.fw = weight;
    final direction =
        field.textDirection ??
        e.findAncestorWidgetOfExactType<Directionality>()?.textDirection;
    final align = _alignName(field.textAlign, direction);
    if (align != null) n.ta = align;
    if (_isSensitive(field)) n.sen = true;
    if (privacy != null) n.pv = privacy;
    nodes.add(n);
  }

  void _toggle(Element e, bool on, _Item item) {
    final g = _box(e.renderObject, item);
    if (g == null) return;
    final control = _toggleSize(e);
    final rect = Rect.fromCenter(
      center: g.rect.center,
      width: math.min(control.width * g.scaleX, g.rect.width),
      height: math.min(control.height * g.scaleY, g.rect.height),
    );
    final visible = rect.intersect(item.clip);
    if (visible.width <= 0 || visible.height <= 0) return;
    final n = _node(
      g.ro,
      _slotWidget,
      WireframeKind.toggle,
      rect,
      visible,
      item.alpha,
    );
    n.on = on;
    final widget = e.widget;
    Color? color;
    if (widget is CupertinoSwitch) {
      color = widget.activeTrackColor;
    } else {
      if (widget is Switch) color = widget.activeTrackColor;
      if (widget is Checkbox) color = widget.activeColor;
      color ??= _themeOf(e)?.colorScheme.primary;
    }
    if (color != null) n.bg = _css(color);
    nodes.add(n);
  }

  /// The fill and the border of a text field. The decorator paints them
  /// with a foreground painter, which the walk cannot read, so they come
  /// from the decoration and the theme.
  void _decorator(Element e, InputDecorator widget, _Item item, double a) {
    final g = _box(e.renderObject, item);
    if (g == null) return;
    final d = widget.decoration;
    final theme = _themeOf(e);
    final themeDecoration = theme?.inputDecorationTheme;
    final scheme = theme?.colorScheme;
    final error = d.errorText != null;
    var border = widget.isFocused
        ? (error ? d.focusedErrorBorder : d.focusedBorder)
        : (error ? d.errorBorder : d.enabledBorder);
    border ??= d.border ?? themeDecoration?.border;
    border ??= const UnderlineInputBorder();
    final filled = d.filled ?? themeDecoration?.filled ?? false;
    final fill = filled
        ? (d.fillColor ??
              themeDecoration?.fillColor ??
              scheme?.surfaceContainerHighest)
        : null;
    var side = border.borderSide;
    if (border.isOutline || border is UnderlineInputBorder) {
      // The decorator draws a border of the default side in the colors of
      // the theme.
      if (side == const BorderSide()) {
        final themed = error
            ? scheme?.error
            : widget.isFocused
            ? scheme?.primary
            : (border.isOutline ? scheme?.outline : scheme?.onSurfaceVariant);
        side = BorderSide(
          color: themed ?? side.color,
          width: widget.isFocused ? 2 : 1,
        );
      }
    }
    if (border is OutlineInputBorder) {
      _paintedBox(
        g,
        a,
        bg: fill,
        radius: border.borderRadius.topLeft.x,
        side: side,
        slot: _slotWidget,
      );
      return;
    }
    _paintedBox(g, a, bg: fill, slot: _slotWidget);
    if (border is UnderlineInputBorder &&
        side.style != BorderStyle.none &&
        side.width > 0) {
      final r = g.rect;
      final h = side.width * g.scaleY;
      _line(
        g.ro,
        _slotSides + 1,
        Rect.fromLTWH(r.left, r.bottom - h, r.width, h),
        g,
        side.color,
        a,
      );
    }
  }

  /// A drawing as a PNG, at most twice its size in logical pixels: a
  /// `CustomPaint`, or a glyph of an icon font, which the replay could not
  /// draw without the font. Drawings and icons are the app's own graphics,
  /// not user content, so they are recorded as they are; a mask or a
  /// hidden subtree over them still applies.
  ///
  /// [content] names what the view draws, when it is known (an icon's glyph
  /// and color): the picture is then drawn again only when that changes. A
  /// `CustomPaint` has no such name and is drawn again at most every
  /// [vectorRefreshMs].
  ///
  /// The drawing is recorded now, while the screen shows it, and encoded
  /// as a PNG asynchronously. Until then the node keeps the last picture
  /// of the view, or none. When the encode ends, the next capture walks
  /// again ([screenChangedSinceWalk]) and sends it.
  void _vector(
    _Geo g,
    double alpha,
    String? privacy,
    String? content,
    void Function(Canvas canvas, Size size) paint,
  ) {
    final ro = g.ro;
    final n = _boxNode(g, _slotOwn, WireframeKind.vector, alpha);
    nodes.add(n);
    if (privacy == 'mask') return;
    final size = ro.size;
    if (size.width > vectorMaxDp || size.height > vectorMaxDp) return;
    final scale = math.min(dpr, vectorMaxScale);
    final bw = math.max(1, (size.width * scale).round());
    final bh = math.max(1, (size.height * scale).round());
    final key = '${bw}x$bh|${content ?? ''}';
    final cached = _pictures[ro];
    if (cached != null) n.img = cached.data;
    if (cached != null &&
        cached.key == key &&
        (content != null || now - cached.at < vectorRefreshMs)) {
      return;
    }
    if (_encoding[ro] == true) return;
    try {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(bw / size.width, bh / size.height);
      try {
        paint(canvas, size);
      } catch (_) {
        // The recording must end, or the recorder holds its memory.
        recorder.endRecording().dispose();
        rethrow;
      }
      final picture = recorder.endRecording();
      _encoding[ro] = true;
      guardFuture(_encode(ro, key, picture, bw, bh));
    } catch (_) {
      // The placeholder, or the last picture, stays.
    }
  }
}

Future<void> _encode(
  RenderObject ro,
  String key,
  ui.Picture picture,
  int width,
  int height,
) async {
  String? data;
  try {
    final image = await picture.toImage(width, height);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes != null) {
        data =
            _pngDataUrl +
            base64Encode(
              bytes.buffer.asUint8List(
                bytes.offsetInBytes,
                bytes.lengthInBytes,
              ),
            );
      }
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
    _encoding[ro] = null;
  }
  if (data == null) return;
  final previous = _pictures[ro]?.data;
  _pictures[ro] = _Picture(key, data, nowMs());
  // The screen may not draw again: walk again to send the picture.
  if (data != previous) _changed = true;
}
