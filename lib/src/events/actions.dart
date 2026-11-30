/// Actions: taps, custom actions, custom events, timings and operations.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../core/clock.dart';
import '../core/config.dart';
import '../core/context.dart';
import '../core/ids.dart';
import '../core/telemetry.dart';
import '../replay/recorder.dart';
import 'emit.dart';
import 'held_tap.dart';
import 'tap_target.dart';
import 'view_state.dart';

/// Taps on one target within this window count toward a rage tap.
const int rageWindowMs = 1000;
const int rageTaps = 3;

/// A touch that moves farther than this is a scroll or a swipe, not a
/// tap.
const double tapSlopDp = 12;
const int maxTapMs = 1500;

void addAction(String name, [Map<String, Object?>? attributes]) {
  if (name.isEmpty) return;
  final data = <String, Object?>{
    'event_type': 'action',
    'action_id': uuid(),
    'action_name': name,
    'action_type': 'custom',
    'is_frustration': 0,
  };
  final attrs = attributesJson(attributes);
  if (attrs.isNotEmpty) data['event_attributes'] = attrs;
  emit(data);
}

List<({String name, int t})> _recentTaps = [];

/// An id for each target element, for rage taps.
final Expando<int> _targetIds = Expando('oodle-tap-target');
int _nextTargetId = 1;

/// Rage taps count the taps on one target: one element. The React Native
/// SDK counts by name, and its names keep the component that owns the
/// handler. Under `maskAll` the names here lose their text, so different
/// buttons have one name (`Button(unknown)`), and taps on three of them
/// would be a rage tap.
int _targetId(Element? element) {
  if (element == null) return 0;
  return _targetIds[element] ??= _nextTargetId++;
}

bool _trackRage(String name, int at) {
  _recentTaps = _recentTaps.where((x) => at - x.t <= rageWindowMs).toList()
    ..add((name: name, t: at));
  final same = _recentTaps.where((x) => x.name == name).length;
  if (same >= rageTaps) {
    _recentTaps = _recentTaps.where((x) => x.name != name).toList();
    return true;
  }
  return false;
}

/// One point of a touch, in global logical pixels, at device time [t].
class TouchPoint {
  const TouchPoint(this.x, this.y, this.t);
  final double x;
  final double y;
  final int t;
}

bool isTapGesture(TouchPoint start, TouchPoint end) {
  final dx = end.x - start.x;
  final dy = end.y - start.y;
  return end.t - start.t <= maxTapMs &&
      math.sqrt(dx * dx + dy * dy) <= tapSlopDp;
}

/// Called by `OodleRumApp` when one finger lifts. The touch is a tap when
/// it moved little and a widget with a live tap handler is under it, as
/// in the reference SDK. The target is found at the start of the touch,
/// in the tree under [root].
void touchEnded(Element root, TouchPoint start, TouchPoint end) {
  final config = getConfig();
  if (config == null || !config.trackInteractions) return;
  if (!isTapGesture(start, end)) return;
  final hit = hitTestElement(root, Offset(start.x, start.y));
  if (!hit.hit) return;
  final element = hit.element;
  if (element == null) {
    incrTelemetry('tap_fiber_missing');
    return;
  }
  recordTap(element, start, end, root: root);
}

/// Records a tap on [element], at [at] (the end of the touch by default).
/// Exported for tests.
void recordTap(
  Element element,
  TouchPoint start,
  TouchPoint end, {
  Element? root,
  int? at,
}) {
  final config = getConfig();
  if (config == null || !config.trackInteractions) return;
  if (!isTapGesture(start, end)) return;
  TapTarget? target;
  try {
    target = resolveTapTarget(
      element,
      root: root,
      useSemanticsLabel: config.useSemanticsLabel,
      maskText: masksTapText(config.replay),
    );
  } catch (_) {
    target = null;
  }
  if (target == null) return;
  final d = deviceInfo();
  final base = <String, Object?>{
    'event_type': 'action',
    'app_widget_name': target.name,
    'app_widget_id': target.path,
    'action_text': target.label,
    'viewport_width': d.screenWidth.round(),
    'viewport_height': d.screenHeight.round(),
  };
  // The replay touch privacy applies to the tap position too.
  final hidePosition =
      target.private ||
      config.replay.touchPrivacy == TouchPrivacy.hide ||
      isOverPrivateArea(end.x, end.y);
  if (!hidePosition) {
    base['app_screen_coordinate_x'] = end.x.round();
    base['app_screen_coordinate_y'] = end.y.round();
  }
  // Held for the error tap window, then sent with its own time.
  holdTap({
    ...base,
    'action_id': uuid(),
    'action_name': target.name,
    'action_type': 'tap',
    'is_frustration': 0,
  }, at ?? end.t);
  final view = getCurrentViewInfo();
  final targetId = _targetId(target.element);
  if (_trackRage('${view?.id ?? ''}:${target.name}:$targetId', end.t)) {
    emit({
      ...base,
      'action_id': uuid(),
      'action_name': target.name,
      'action_type': 'rage_tap',
      'action_frustration_types': 'rage_click',
      'is_frustration': 1,
    });
  }
}

// --- Operations: a named piece of work that succeeds or fails ---

final Map<String, int> _operations = {};

String _opKey(String name, String? key) => '$name\u0000${key ?? ''}';

void startOperation(String name, {String? key}) {
  if (name.isEmpty) return;
  _operations[_opKey(name, key)] = nowMs();
}

void _endOperation(
  String name,
  String? key,
  String status,
  String? failureReason,
  Map<String, Object?>? attributes,
) {
  final k = _opKey(name, key);
  final started = _operations.remove(k);
  final props = <String, Object?>{
    ...?attributes,
    'operation_key': key ?? '',
    'status': status,
  };
  if (started != null) props['duration_ms'] = nowMs() - started;
  if (failureReason != null && failureReason.isNotEmpty) {
    props['failure_reason'] = failureReason;
  }
  emit({
    'event_type': 'custom',
    'custom_event_name': name,
    'custom_event_properties': _json(props),
  });
}

String _json(Map<String, Object?> props) {
  try {
    return jsonEncode(props, toEncodable: (Object? v) => v.toString());
  } catch (_) {
    return attributesJson(props);
  }
}

void succeedOperation(
  String name, {
  String? key,
  Map<String, Object?>? attributes,
}) {
  _endOperation(name, key, 'succeeded', null, attributes);
}

void failOperation(
  String name, {
  String? key,
  String reason = 'error',
  Map<String, Object?>? attributes,
}) {
  _endOperation(name, key, 'failed', reason, attributes);
}

void trackEvent(String name, [Map<String, Object?>? properties]) {
  if (name.isEmpty) return;
  emit({
    'event_type': 'custom',
    'custom_event_name': name,
    'custom_event_properties': attributesJson(properties),
  });
}

/// Records the time since the current view started, under a name.
void addTiming(String name) {
  if (name.isEmpty) return;
  final view = getCurrentViewInfo();
  if (view == null) return;
  final elapsed = nowMs() - view.startMs;
  if (elapsed < 0) return;
  trackEvent('timing:$name', {'value_ms': elapsed});
}

/// Test hook.
void resetActions() {
  _recentTaps = [];
  _operations.clear();
}
