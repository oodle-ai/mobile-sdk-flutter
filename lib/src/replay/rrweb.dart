/// Turns wireframe snapshots into rrweb events, so the replay player that
/// plays browser sessions plays mobile sessions without change.
///
/// Each wireframe becomes one absolutely positioned `<div>` under `<body>`, in
/// draw order. The picture of a vector drawing is a child `<div>` of its own,
/// so a drawing that moves changes only the style of its parent, and the
/// picture is sent again only when it changes. The first snapshot is an
/// rrweb full snapshot. Later snapshots are compared with the one before
/// and sent as a mutation: removed views, added views, changed styles and
/// changed text.
///
/// The output must have the same form as the output of the React Native
/// SDK, byte for byte where the values are the same: the Oodle player reads
/// both. `tool/rrweb-check.mjs` replays the event streams of the tests with
/// rrweb's own `Replayer`.
library;

import '../core/config.dart';

/// s: a painted box, t: text, i: an image, v: a vector drawing, in: an
/// input, p: a platform view, h: hidden, sw: a switch, wv: a web view.
abstract final class WireframeKind {
  static const String box = 's';
  static const String text = 't';
  static const String image = 'i';
  static const String vector = 'v';
  static const String input = 'in';
  static const String platform = 'p';
  static const String hidden = 'h';
  static const String toggle = 'sw';
  static const String webView = 'wv';

  static const Set<String> all = {
    box,
    text,
    image,
    vector,
    input,
    platform,
    hidden,
    toggle,
    webView,
  };
}

/// One view on the screen. Positions and sizes are in logical pixels, from
/// the top left corner of the replay root.
class Wireframe {
  Wireframe({
    required this.id,
    required this.k,
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    this.c,
    this.bg,
    this.bc,
    this.bw,
    this.r,
    this.o,
    this.tx,
    this.ph,
    this.tc,
    this.fs,
    this.fw,
    this.ls,
    this.lh,
    this.ln,
    this.ta,
    this.img,
    this.on,
    this.pv,
    this.sen,
  });

  /// Stable for the life of the render object.
  final int id;
  final String k;
  final double x;
  final double y;
  final double w;
  final double h;

  /// Insets (top, right, bottom, left) that a clipping parent hides.
  List<double>? c;
  String? bg;
  String? bc;
  double? bw;
  double? r;
  double? o;
  String? tx;

  /// Hint shown by an empty text input.
  String? ph;
  String? tc;
  double? fs;
  int? fw;

  /// Letter spacing, in logical pixels.
  double? ls;

  /// Line height, in logical pixels.
  double? lh;

  /// The text holds the device's line breaks: the replay draws those lines
  /// and does not wrap them again, in a font that is not the device's.
  bool? ln;

  /// left, center or right.
  String? ta;

  /// The picture of a vector drawing, as a data URL.
  String? img;

  /// Switch state.
  bool? on;

  /// Privacy override from an `OodlePrivacy` wrapper: mask or allow.
  String? pv;

  /// Password, email, phone and similar inputs.
  bool? sen;

  Map<String, Object?> toJson() => {
    'id': id,
    'k': k,
    'x': x,
    'y': y,
    'w': w,
    'h': h,
    'c': ?c,
    'bg': ?bg,
    'bc': ?bc,
    'bw': ?bw,
    'r': ?r,
    'o': ?o,
    'tx': ?tx,
    'ph': ?ph,
    'tc': ?tc,
    'fs': ?fs,
    'fw': ?fw,
    'ls': ?ls,
    'lh': ?lh,
    'ln': ?ln,
    'ta': ?ta,
    'img': ?img,
    'on': ?on,
    'pv': ?pv,
    'sen': ?sen,
  };

  /// A wireframe from its JSON form, or null when the required fields are
  /// missing or of the wrong type. Optional fields of the wrong type are
  /// dropped.
  static Wireframe? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final k = raw['k'];
    double? d(String key) {
      final v = raw[key];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    String? s(String key) {
      final v = raw[key];
      return v is String ? v : null;
    }

    bool? b(String key) {
      final v = raw[key];
      return v is bool ? v : null;
    }

    final x = d('x');
    final y = d('y');
    final w = d('w');
    final h = d('h');
    if (id is! int || k is! String || !WireframeKind.all.contains(k)) {
      return null;
    }
    if (x == null || y == null || w == null || h == null) return null;
    final c = raw['c'];
    final fw = raw['fw'];
    return Wireframe(
      id: id,
      k: k,
      x: x,
      y: y,
      w: w,
      h: h,
      c: c is List && c.length == 4 && c.every((n) => n is num)
          ? [for (final n in c) (n as num).toDouble()]
          : null,
      bg: s('bg'),
      bc: s('bc'),
      bw: d('bw'),
      r: d('r'),
      o: d('o'),
      tx: s('tx'),
      ph: s('ph'),
      tc: s('tc'),
      fs: d('fs'),
      fw: fw is num && fw.isFinite ? fw.toInt() : null,
      ls: d('ls'),
      lh: d('lh'),
      ln: b('ln'),
      ta: s('ta'),
      img: s('img'),
      on: b('on'),
      pv: s('pv'),
      sen: b('sen'),
    );
  }

  /// A copy with [img] in place of this picture (null: no picture).
  Wireframe _withImg(String? picture) {
    final copy = fromJson(toJson())!;
    copy.img = picture;
    return copy;
  }
}

class WireframeSnapshot {
  WireframeSnapshot({
    required this.width,
    required this.height,
    required this.nodes,
    this.truncated = false,
    this.masks,
  });

  final double width;
  final double height;
  final List<Wireframe> nodes;

  /// The walk stopped early (its time budget or the node limit), so the
  /// views after the last node are missing, not removed.
  final bool truncated;

  /// Visible areas of `OodlePrivacy` mask subtrees, as [x, y, w, h].
  final List<List<double>>? masks;

  Map<String, Object?> toJson() => {
    'width': width,
    'height': height,
    'nodes': [for (final n in nodes) n.toJson()],
    if (truncated) 'truncated': true,
    'masks': ?masks,
  };
}

/// The areas where touches are not recorded: hidden views and mask views.
/// A touch on a custom PIN pad would show which digit was typed.
List<List<double>> privateAreas(WireframeSnapshot snapshot) {
  final out = <List<double>>[];
  for (final w in snapshot.nodes) {
    if (w.k != WireframeKind.hidden) continue;
    final c = w.c ?? const [0.0, 0.0, 0.0, 0.0];
    final t = c[0], r = c[1], b = c[2], l = c[3];
    out.add([w.x + l, w.y + t, w.w - l - r, w.h - t - b]);
  }
  for (final m in snapshot.masks ?? const <List<double>>[]) {
    if (m.length == 4) out.add([m[0], m[1], m[2], m[3]]);
  }
  return out;
}

/// rrweb event types (rrweb 2.x, @rrweb/types).
abstract final class EventType {
  static const int fullSnapshot = 2;
  static const int incrementalSnapshot = 3;
  static const int meta = 4;
}

abstract final class IncrementalSource {
  static const int mutation = 0;
  static const int mouseMove = 1;
  static const int mouseInteraction = 2;
  static const int viewportResize = 4;
  static const int touchMove = 6;
}

abstract final class MouseInteraction {
  static const int click = 2;
  static const int touchStart = 7;
  static const int touchEnd = 9;
}

abstract final class _NodeType {
  static const int document = 0;
  static const int documentType = 1;
  static const int element = 2;
  static const int text = 3;
}

class RRWebEvent {
  RRWebEvent({required this.type, required this.data, required this.timestamp});

  final int type;
  final Map<String, Object?> data;

  /// Milliseconds since the epoch. The recorder adds the clock offset.
  int timestamp;

  Map<String, Object?> toJson() => {
    'type': type,
    'data': data,
    'timestamp': timestamp,
  };
}

/// An rrweb serialized node, in its JSON form.
typedef SerializedNode = Map<String, Object?>;

const int _documentId = 1;
const int _doctypeId = 2;
const int _htmlId = 3;
const int _headId = 4;
const int bodyId = 5;
const int _firstNodeId = 6;

const String _font =
    "-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif";

class PrivacyOptions {
  const PrivacyOptions({required this.textAndInputPrivacy});
  final TextAndInputPrivacy textAndInputPrivacy;
}

class _Rendered {
  _Rendered({
    required this.nid,
    required this.kind,
    required this.style,
    required this.text,
    required this.img,
  });

  final int nid;
  final String kind;
  final String style;
  final String? text;

  /// The picture of a vector drawing, as a PNG data URL.
  final String? img;
}

class _Tracked {
  _Tracked(_Rendered r, this.rid, this.tid, this.pid)
    : kind = r.kind,
      style = r.style,
      text = r.text,
      img = r.img;

  final int rid;
  final String kind;
  String style;
  String? text;
  String? img;
  int? tid;

  /// The id of the picture child.
  int? pid;
}

const String _pngDataUrl = 'data:image/png;base64,';

/// Characters of new pictures in one snapshot or mutation. The pictures
/// after the budget wait for the next capture, so one event does not carry
/// megabytes of pictures. One picture is always sent, whatever its size.
const int pictureBudgetChars = 256000;

/// The picture of a wireframe, and only a PNG data URL.
String? _pictureOf(Wireframe w) {
  final img = w.img;
  return w.k == WireframeKind.vector &&
          img != null &&
          img.startsWith(_pngDataUrl)
      ? img
      : null;
}

/// The style of the picture child, which fills its parent.
String pictureStyle(String img) {
  return [
    'width:100%',
    'height:100%',
    'background-image:url($img)',
    'background-size:100% 100%',
    'background-repeat:no-repeat',
  ].join(';');
}

/// JavaScript's `Math.round`: halves go up, also below zero.
double _jsRound(double v) => (v + 0.5).floorToDouble();

/// A number as JavaScript writes it: no ".0" on a whole number, and 0 for
/// -0. The style strings must be the same as the React Native SDK's.
String jsNumber(num n) {
  if (n is int) return n.toString();
  final d = n.toDouble();
  if (d.isFinite && d == d.truncateToDouble() && d.abs() < 1e21) {
    return d.toInt().toString();
  }
  return d.toString();
}

String _px(double n) => '${jsNumber(_jsRound(n * 10) / 10)}px';

/// True when a text without the device's lines has a box that holds one
/// line, and no line break of its own: the device drew it on one line.
bool _isOneLine(Wireframe w) {
  if (w.tx?.contains('\n') ?? false) return false;
  final lineHeight = w.lh ?? (w.fs ?? 14) * 1.2;
  return w.h < lineHeight * 1.5;
}

final RegExp _notSpace = RegExp(r'[^\s]');

String _maskText(String s) => s.replaceAll(_notSpace, 'x');

/// Applies the privacy level to the text a wireframe would show.
String? visibleText(Wireframe w, PrivacyOptions privacy) {
  final level = privacy.textAndInputPrivacy;
  if (w.k == WireframeKind.text) {
    final text = w.tx ?? '';
    if (text.isEmpty) return null;
    final masked =
        w.pv == 'mask' ||
        (level == TextAndInputPrivacy.maskAll && w.pv != 'allow');
    return masked ? _maskText(text) : text;
  }
  if (w.k == WireframeKind.input) {
    final value = w.tx ?? '';
    if (value.isNotEmpty) {
      // A sensitive field is masked at every level, allow included.
      final masked =
          w.sen == true ||
          w.pv == 'mask' ||
          (level != TextAndInputPrivacy.maskSensitiveInputs && w.pv != 'allow');
      return masked ? '***' : value;
    }
    final hint = w.ph ?? '';
    if (hint.isEmpty) return null;
    final maskHint =
        w.pv == 'mask' ||
        (level == TextAndInputPrivacy.maskAll && w.pv != 'allow');
    return maskHint ? _maskText(hint) : hint;
  }
  if (w.k == WireframeKind.hidden) return 'Hidden';
  if (w.k == WireframeKind.webView) return 'Web view';
  return null;
}

/// A number that is set and not 0, as a JavaScript truth test reads it.
bool _set(double? v) => v != null && v != 0 && !v.isNaN;

String styleFor(Wireframe w) {
  final parts = <String>[
    'position:absolute',
    'left:${_px(w.x)}',
    'top:${_px(w.y)}',
    'width:${_px(w.w)}',
    'height:${_px(w.h)}',
    'box-sizing:border-box',
    'margin:0',
  ];
  final o = w.o;
  if (o != null && o < 1) {
    parts.add('opacity:${jsNumber(_jsRound(o * 100) / 100)}');
  }
  if (_set(w.r)) parts.add('border-radius:${_px(w.r!)}');
  final c = w.c;
  if (c != null) {
    parts.add(
      'clip-path:inset(${_px(c[0])} ${_px(c[1])} ${_px(c[2])} ${_px(c[3])})',
    );
  }
  switch (w.k) {
    case WireframeKind.image:
      parts.add('background-color:rgba(127,127,127,0.25)');
    case WireframeKind.vector:
      // A child draws the picture (pictureStyle); without one, a placeholder.
      if (_pictureOf(w) == null) {
        parts.add('background-color:rgba(127,127,127,0.25)');
      }
    case WireframeKind.platform:
    case WireframeKind.hidden:
    case WireframeKind.webView:
      parts.addAll([
        'background-color:rgba(127,127,127,0.18)',
        'border:1px dashed rgba(127,127,127,0.6)',
        'color:rgba(80,80,80,0.9)',
        'font-size:11px',
        'font-family:$_font',
        'display:flex',
        'align-items:center',
        'justify-content:center',
        'overflow:hidden',
      ]);
    case WireframeKind.toggle:
      parts.addAll([
        'background-color:${w.on == true ? (w.bg ?? '#34c759') : '#c7c7cc'}',
        'border-radius:${_px(w.h / 2)}',
      ]);
    default:
      if (w.bg != null && w.bg!.isNotEmpty) {
        parts.add('background-color:${w.bg}');
      }
  }
  final bw = w.bw;
  if ((w.k == WireframeKind.box ||
          w.k == WireframeKind.text ||
          w.k == WireframeKind.input) &&
      bw != null &&
      bw > 0) {
    parts.add('border:${_px(bw)} solid ${w.bc ?? 'transparent'}');
  }
  if (w.k == WireframeKind.text || w.k == WireframeKind.input) {
    final align = w.ta ?? 'left';
    parts.addAll([
      'color:${w.tc ?? '#000000'}',
      'font-size:${_px(w.fs ?? 14)}',
      'font-weight:${w.fw ?? 400}',
      'font-family:$_font',
      'text-align:$align',
      'line-height:${_set(w.lh) ? _px(w.lh!) : '1.2'}',
    ]);
    if (_set(w.ls)) parts.add('letter-spacing:${_px(w.ls!)}');
    if (w.k == WireframeKind.text && (w.ln == true || _isOneLine(w))) {
      // The device's lines, as it drew them. The browser's font is a
      // little wider or narrower, so a line may overhang its box; a clip
      // would cut its last letters. A box that holds one line is drawn the
      // same way: wrapped again, its last word went to a second line below
      // the box.
      parts.addAll(['white-space:pre', 'overflow:visible']);
    } else {
      parts.addAll([
        'white-space:pre-wrap',
        'overflow:hidden',
        'word-break:break-word',
      ]);
    }
    if (w.k == WireframeKind.input) {
      final justify = align == 'center'
          ? 'center'
          : align == 'right'
          ? 'flex-end'
          : 'flex-start';
      parts.addAll([
        'display:flex',
        'align-items:center',
        'justify-content:$justify',
        'padding:0 4px',
      ]);
      if ((w.tx ?? '').isEmpty && (w.ph ?? '').isNotEmpty) {
        parts.add('opacity:0.6');
      }
    }
  }
  return parts.join(';');
}

String bodyStyle(double width, double height) {
  return [
    'margin:0',
    'padding:0',
    'position:relative',
    'overflow:hidden',
    'width:${_px(width)}',
    'height:${_px(height)}',
    'background-color:#ffffff',
  ].join(';');
}

/// The wireframes that draw, each id once.
List<Wireframe> _drawn(WireframeSnapshot snapshot) {
  final out = <Wireframe>[];
  final seen = <int>{};
  for (final w in snapshot.nodes) {
    if (seen.contains(w.id)) continue;
    if (!(w.w > 0 && w.h > 0)) continue;
    seen.add(w.id);
    out.add(w);
  }
  return out;
}

SerializedNode _pictureNode(int id, String img) {
  return {
    'type': _NodeType.element,
    'tagName': 'div',
    'attributes': {'style': pictureStyle(img)},
    'childNodes': <SerializedNode>[],
    'id': id,
  };
}

class DiffResult {
  const DiffResult({required this.full, required this.events});

  /// True when the result is a full snapshot rather than a mutation.
  final bool full;
  final List<RRWebEvent> events;
}

class WireframeRecorder {
  WireframeRecorder(this._privacy);

  PrivacyOptions _privacy;
  int _nextId = _firstNodeId;
  final Map<int, _Tracked> _tracked = {};
  List<int> _order = [];
  double _width = 0;
  double _height = 0;
  bool _hasFull = false;
  bool _deferred = false;

  /// True when the last snapshot left pictures for later
  /// ([pictureBudgetChars]). The next capture must then not skip an
  /// unchanged screen.
  bool get hasDeferredPictures => _deferred;

  void setPrivacy(PrivacyOptions p) {
    _privacy = p;
  }

  /// Forgets the screen so the next snapshot is a full one.
  void reset() {
    _tracked.clear();
    _order = [];
    _hasFull = false;
  }

  bool get initialized => _hasFull;

  int _alloc() => _nextId++;

  /// The element of a view and its children. A full snapshot nests the
  /// children in the element. A mutation must add each child on its own:
  /// rrweb builds an added node without its childNodes.
  ({SerializedNode node, List<SerializedNode> children, _Tracked tracked})
  _serialize(_Rendered r) {
    final rid = _alloc();
    final pid = r.img != null ? _alloc() : null;
    final tid = r.text != null ? _alloc() : null;
    final children = <SerializedNode>[];
    if (pid != null) children.add(_pictureNode(pid, r.img ?? ''));
    if (tid != null) {
      children.add({
        'type': _NodeType.text,
        'textContent': r.text ?? '',
        'id': tid,
      });
    }
    final node = <String, Object?>{
      'type': _NodeType.element,
      'tagName': 'div',
      'attributes': {'style': r.style},
      'childNodes': <SerializedNode>[],
      'id': rid,
    };
    return (
      node: node,
      children: children,
      tracked: _Tracked(r, rid, tid, pid),
    );
  }

  /// Returns the events for this snapshot: a Meta event and a full
  /// snapshot when [forceFull] is set, nothing is recorded yet, or the
  /// screen size or draw order changed; otherwise one mutation, or none
  /// when nothing changed.
  ///
  /// A truncated snapshot holds the first views in draw order only. Views
  /// that it does not reach stay as they are: they are not removed, or the
  /// replay would show them gone and back again on the next snapshot.
  DiffResult apply(
    WireframeSnapshot snapshot,
    int timestamp,
    String href, [
    bool forceFull = false,
  ]) {
    final partial = snapshot.truncated;
    final nodes = _drawn(snapshot);
    final sizeChanged = snapshot.width != _width || snapshot.height != _height;
    final full = forceFull || !_hasFull || sizeChanged || _orderChanged(nodes);
    final rendered = _render(nodes, full);
    if (full) {
      final events = <RRWebEvent>[];
      if (_hasFull && sizeChanged) {
        events.add(
          RRWebEvent(
            type: EventType.incrementalSnapshot,
            data: {
              'source': IncrementalSource.viewportResize,
              'width': snapshot.width,
              'height': snapshot.height,
            },
            timestamp: timestamp,
          ),
        );
      }
      events.addAll(_full(snapshot, rendered, timestamp, href));
      return DiffResult(full: true, events: events);
    }
    final mutation = _diff(rendered, partial);
    if (mutation == null) return const DiffResult(full: false, events: []);
    return DiffResult(
      full: false,
      events: [
        RRWebEvent(
          type: EventType.incrementalSnapshot,
          data: {'source': IncrementalSource.mutation, ...mutation},
          timestamp: timestamp,
        ),
      ],
    );
  }

  /// Applies the privacy level and the picture budget. A picture over the
  /// budget is left for the next capture: the view keeps the picture it
  /// has in the replay, or none.
  List<_Rendered> _render(List<Wireframe> nodes, bool full) {
    var spent = 0;
    _deferred = false;
    return [
      for (final w in nodes)
        () {
          final own = _pictureOf(w);
          var img = own;
          final before = full ? null : _tracked[w.id]?.img;
          if (img != null && img != before) {
            if (spent > 0 && spent + img.length > pictureBudgetChars) {
              img = before;
              _deferred = true;
            } else {
              spent += img.length;
            }
          }
          final shown = img == own ? w : w._withImg(img);
          return _Rendered(
            nid: w.id,
            kind: w.k,
            style: styleFor(shown),
            text: visibleText(w, _privacy),
            img: img,
          );
        }(),
    ];
  }

  bool _orderChanged(List<Wireframe> next) {
    final nextIds = {for (final w in next) w.id};
    final prevCommon = _order.where(nextIds.contains).toList();
    var i = 0;
    for (final w in next) {
      if (!_tracked.containsKey(w.id)) continue;
      if (i >= prevCommon.length || prevCommon[i] != w.id) return true;
      i++;
    }
    return false;
  }

  List<RRWebEvent> _full(
    WireframeSnapshot snapshot,
    List<_Rendered> rendered,
    int timestamp,
    String href,
  ) {
    _tracked.clear();
    _order = [];
    final children = <SerializedNode>[];
    for (final r in rendered) {
      final s = _serialize(r);
      s.node['childNodes'] = s.children;
      children.add(s.node);
      _tracked[r.nid] = s.tracked;
      _order.add(r.nid);
    }
    _width = snapshot.width;
    _height = snapshot.height;
    _hasFull = true;
    final doc = <String, Object?>{
      'type': _NodeType.document,
      'id': _documentId,
      'childNodes': [
        {
          'type': _NodeType.documentType,
          'name': 'html',
          'publicId': '',
          'systemId': '',
          'id': _doctypeId,
        },
        {
          'type': _NodeType.element,
          'tagName': 'html',
          'attributes': <String, String>{},
          'id': _htmlId,
          'childNodes': [
            {
              'type': _NodeType.element,
              'tagName': 'head',
              'attributes': <String, String>{},
              'childNodes': <SerializedNode>[],
              'id': _headId,
            },
            {
              'type': _NodeType.element,
              'tagName': 'body',
              'attributes': {
                'style': bodyStyle(snapshot.width, snapshot.height),
              },
              'childNodes': children,
              'id': bodyId,
            },
          ],
        },
      ],
    };
    return [
      RRWebEvent(
        type: EventType.meta,
        data: {
          'href': href,
          'width': _jsRound(snapshot.width).toInt(),
          'height': _jsRound(snapshot.height).toInt(),
        },
        timestamp: timestamp,
      ),
      RRWebEvent(
        type: EventType.fullSnapshot,
        data: {
          'node': doc,
          'initialOffset': {'top': 0, 'left': 0},
        },
        timestamp: timestamp,
      ),
    ];
  }

  Map<String, List<Object?>>? _diff(List<_Rendered> next, bool partial) {
    final removes = <Map<String, Object?>>[];
    final adds = <Map<String, Object?>>[];
    final attributes = <Map<String, Object?>>[];
    final texts = <Map<String, Object?>>[];

    final nextIds = {for (final r in next) r.nid};
    // A truncated walk reached the views up to the last one it shares
    // with the screen before. A view before that one that it did not
    // find is gone. Views after it were not reached, and are kept.
    var reached = _order.length - 1;
    if (partial) {
      reached = -1;
      for (var i = 0; i < _order.length; i++) {
        if (nextIds.contains(_order[i])) reached = i;
      }
    }
    final kept = <int>[];
    for (var i = 0; i < _order.length; i++) {
      final id = _order[i];
      if (nextIds.contains(id)) continue;
      if (i > reached) {
        kept.add(id);
        continue;
      }
      final t = _tracked[id]!;
      removes.add({'parentId': bodyId, 'id': t.rid});
      _tracked.remove(id);
    }
    // Kept views are after all views of this snapshot in the DOM.
    final firstKept = kept.isNotEmpty ? _tracked[kept[0]]!.rid : null;

    // A view whose kind changed is replaced, not edited.
    for (final r in next) {
      final t = _tracked[r.nid];
      if (t != null && t.kind != r.kind) {
        removes.add({'parentId': bodyId, 'id': t.rid});
        _tracked.remove(r.nid);
      }
    }

    // Adds go last to first, so each one's next sibling is already in place.
    for (var i = next.length - 1; i >= 0; i--) {
      final r = next[i];
      if (_tracked.containsKey(r.nid)) continue;
      final following = i + 1 < next.length ? _tracked[next[i + 1].nid] : null;
      final s = _serialize(r);
      adds.add({
        'parentId': bodyId,
        'nextId': following != null ? following.rid : firstKept,
        'node': s.node,
      });
      for (final child in s.children) {
        adds.add({'parentId': s.tracked.rid, 'nextId': null, 'node': child});
      }
      _tracked[r.nid] = s.tracked;
    }

    for (final r in next) {
      final t = _tracked[r.nid]!;
      if (t.style != r.style) {
        attributes.add({
          'id': t.rid,
          'attributes': {'style': r.style},
        });
        t.style = r.style;
      }
      if (t.text == r.text) continue;
      final tid = t.tid;
      final text = r.text;
      if (tid != null && text != null) {
        texts.add({'id': tid, 'value': text});
      } else if (tid != null) {
        removes.add({'parentId': t.rid, 'id': tid});
        t.tid = null;
      } else if (text != null) {
        final newTid = _alloc();
        adds.add({
          'parentId': t.rid,
          'nextId': null,
          'node': {'type': _NodeType.text, 'textContent': text, 'id': newTid},
        });
        t.tid = newTid;
      }
      t.text = r.text;
    }

    for (final r in next) {
      final t = _tracked[r.nid]!;
      if (t.img == r.img) continue;
      final pid = t.pid;
      final img = r.img;
      if (pid != null && img != null) {
        attributes.add({
          'id': pid,
          'attributes': {'style': pictureStyle(img)},
        });
      } else if (pid != null) {
        removes.add({'parentId': t.rid, 'id': pid});
        t.pid = null;
      } else if (img != null) {
        // The picture goes before the text, as in a full snapshot.
        final newPid = _alloc();
        adds.add({
          'parentId': t.rid,
          'nextId': t.tid,
          'node': _pictureNode(newPid, img),
        });
        t.pid = newPid;
      }
      t.img = r.img;
    }

    _order = [for (final r in next) r.nid, ...kept];
    if (removes.isEmpty &&
        adds.isEmpty &&
        attributes.isEmpty &&
        texts.isEmpty) {
      return null;
    }
    return {
      'texts': texts,
      'attributes': attributes,
      'removes': removes,
      'adds': adds,
    };
  }
}
