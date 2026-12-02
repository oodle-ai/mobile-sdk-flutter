/// Screen views, sent as numbered updates (`view_update_seq`).
///
/// The first update has `view_is_new: 1`, the last `view_is_active: 0`.
/// Readers keep the highest update per `view_id`, and take the vitals of
/// a view from its closing update, so a view is closed exactly once.
library;

import 'dart:async';

import '../core/clock.dart';
import '../core/config.dart';
import '../core/context.dart';
import '../core/guard.dart';
import '../core/ids.dart';
import '../core/session.dart';
import '../core/timers.dart';
import '../replay/recorder.dart' as recorder;
import 'emit.dart';
import 'view_state.dart';
import 'vitals.dart' as vitals;

/// How often an open view is sent again with its time spent so far.
const int viewRefreshMs = 30000;

/// A change in the counts of a view is sent at most this often.
const int _updateThrottleMs = 3000;

/// A first view later than this after process start is not a cold start.
const int _coldStartWindowMs = 60000;

class _VitalsAcc {
  int durationMs = 0;
  double refreshSum = 0;
  double? refreshMin;
  int slow = 0;
  int frozen = 0;
  double memSum = 0;
  int memDuration = 0;
  int memMax = 0;
  double cpuSum = 0;
  int cpuDuration = 0;
}

class _ActiveView extends ViewInfo {
  _ActiveView({
    required super.id,
    required super.key,
    required super.name,
    required super.startMs,
    required super.url,
    required super.path,
    required this.sessionId,
    required this.sampled,
    required this.loadingType,
    required this.attributes,
    required this.vitalsSince,
  });

  final String sessionId;

  /// The session of the view is sampled; its updates are sent.
  final bool sampled;

  /// initial_load or route_change.
  final String loadingType;

  /// Update number; readers keep the highest per view.
  int seq = 0;
  Map<String, Object?>? attributes;
  int? loadingTimeMs;

  /// [loadingTimeMs] is the time to the first frame, which the SDK took.
  /// A time that the app reports replaces it.
  bool loadingTimeAuto = false;

  /// The app went to the background after the view started. A first
  /// frame after that is not the load time of the view.
  bool wasPaused = false;

  /// When the app went to the background, while it is away. The time of
  /// the view stops there.
  int? pausedAtMs;

  /// The time that the app was away from this view, in earlier trips to
  /// the background. It is not time on the screen.
  int awayMs = 0;
  int? appStartMs;
  String? appStartType;
  int? ttfdMs;
  int actionCount = 0;
  int errorCount = 0;
  int resourceCount = 0;
  int longTaskCount = 0;
  int frustrationCount = 0;
  final _VitalsAcc vitals = _VitalsAcc();

  /// When the vitals were last taken for this view.
  int vitalsSince;
}

_ActiveView? _active;

/// The view that the app left when it went to the background. It goes on
/// when the app returns ([resumeViews]), as one view. Its time stops while
/// the app is away.
_ActiveView? _paused;
Timer? _refreshTimer;
Timer? _throttleTimer;
bool _firstViewSeen = false;
bool _fullyDisplayedReported = false;
({int ms, String viewId})? _coldStart;
final List<void Function(ViewInfo view)> _startListeners = [];
void Function()? _tapReleaser;
bool _counterSet = false;

/// [fn] sends the open tap. A tap belongs to the screen that it was made
/// on, so it goes out before the screen changes.
void setTapReleaser(void Function()? fn) {
  _tapReleaser = fn;
}

/// Sends the open tap, if there is one ([setTapReleaser]).
void releaseHeldTap() {
  final fn = _tapReleaser;
  if (fn != null) guardVoid(fn);
}

void onViewStart(void Function(ViewInfo view) fn) {
  _startListeners.add(fn);
}

int? _intOf(Object? v) => v is num && v.isFinite ? v.toInt() : null;
double? _doubleOf(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

/// Adds the vitals since the last take to the view. The vitals module
/// gives the stats since its last call; the time they cover is
/// `duration_ms` when it gives one, else the time since the last take.
void _mergeVitals(_ActiveView v, Map<String, Object?> m) {
  final now = nowMs();
  final d = _intOf(m['duration_ms']) ?? (now - v.vitalsSince);
  v.vitalsSince = now;
  if (d <= 0 || m.isEmpty) return;
  final acc = v.vitals;
  acc.durationMs += d;
  final refreshAvg = _doubleOf(m['refresh_rate_avg']);
  if (refreshAvg != null) acc.refreshSum += refreshAvg * d;
  final refreshMin = _doubleOf(m['refresh_rate_min']);
  if (refreshMin != null && refreshMin > 0) {
    final min = acc.refreshMin;
    acc.refreshMin = min == null || refreshMin < min ? refreshMin : min;
  }
  acc.slow += _intOf(m['slow_frame_count']) ?? 0;
  acc.frozen += _intOf(m['frozen_frame_count']) ?? 0;
  final memAvg = _doubleOf(m['memory_avg_bytes']);
  if (memAvg != null && memAvg > 0) {
    acc.memSum += memAvg * d;
    acc.memDuration += d;
  }
  final memMax = _intOf(m['memory_max_bytes']) ?? 0;
  if (memMax > acc.memMax) acc.memMax = memMax;
  final cpu = _doubleOf(m['cpu_ms_per_sec']);
  if (cpu != null) {
    acc.cpuSum += cpu * d;
    acc.cpuDuration += d;
  }
}

void _collectVitals(_ActiveView v) {
  if (getConfig()?.vitals != true) return;
  final m = guard(vitals.takeVitals, const <String, Object?>{});
  _mergeVitals(v, m);
}

/// Starts a new vitals interval: the stats until now are not the view's.
void _resetVitals(_ActiveView? v) {
  if (getConfig()?.vitals != true) return;
  guard(vitals.takeVitals, const <String, Object?>{});
  if (v != null) v.vitalsSince = nowMs();
}

double _round(double n, int digits) {
  var f = 1.0;
  for (var i = 0; i < digits; i++) {
    f *= 10;
  }
  return (n * f).round() / f;
}

Map<String, Object?> _vitalsFields(_VitalsAcc acc) {
  final out = <String, Object?>{};
  if (acc.durationMs <= 0) return out;
  if (acc.refreshSum > 0) {
    out['refresh_rate_avg'] = _round(acc.refreshSum / acc.durationMs, 1);
  }
  final min = acc.refreshMin;
  if (min != null) out['refresh_rate_min'] = _round(min, 1);
  out['slow_frame_count'] = acc.slow;
  out['frozen_frame_count'] = acc.frozen;
  if (acc.memDuration > 0) {
    out['memory_avg_bytes'] = (acc.memSum / acc.memDuration).round();
  }
  if (acc.memMax > 0) out['memory_max_bytes'] = acc.memMax;
  if (acc.cpuDuration > 0) {
    out['cpu_ms_per_sec'] = _round(acc.cpuSum / acc.cpuDuration, 1);
  }
  return out;
}

/// Time on the screen since the view started. The time that the app was
/// in the background is not in it: the view goes on when the app returns
/// ([resumeViews]), but its time stops while the app is away, as the
/// reference SDK counts it (it closes the view at the background).
int _timeSpentMs(_ActiveView v, int now) {
  final end = v.pausedAtMs ?? now;
  final d = end - v.startMs - v.awayMs;
  return d < 0 ? 0 : d;
}

/// Sends an update of [v]. A view that the app left in the background
/// ([fromBackground]) takes no vitals: the time away has no frames, and
/// readers take the vitals of a view from its last update.
void _send(_ActiveView v, bool last, {bool fromBackground = false}) {
  if (!fromBackground) _collectVitals(v);
  v.seq++;
  final now = nowMs();
  final d = deviceInfo();
  final data = <String, Object?>{
    'event_type': 'view',
    'timestamp': isoTime(now),
    'view_id': v.id,
    'app_screen_name': v.name,
    'view_loading_type': v.loadingType,
    'view_update_seq': v.seq,
    'view_is_active': last ? 0 : 1,
    'view_start': isoTime(v.startMs),
    'view_time_spent_ms': _timeSpentMs(v, now),
    'view_action_count': v.actionCount,
    'view_error_count': v.errorCount,
    'view_resource_count': v.resourceCount,
    'view_long_task_count': v.longTaskCount,
    'view_frustration_count': v.frustrationCount,
    'screen_width': d.screenWidth.isFinite ? d.screenWidth.round() : 0,
    'screen_height': d.screenHeight.isFinite ? d.screenHeight.round() : 0,
    ..._vitalsFields(v.vitals),
  };
  final loading = v.loadingTimeMs;
  if (loading != null) data['view_loading_time_ms'] = loading;
  final appStart = v.appStartMs;
  if (appStart != null) {
    data['app_start_ms'] = appStart;
    data['app_start_type'] = v.appStartType;
  }
  final ttfd = v.ttfdMs;
  if (ttfd != null) data['app_ttfd_ms'] = ttfd;
  final attrs = attributesJson(v.attributes);
  if (attrs.isNotEmpty) data['event_attributes'] = attrs;
  // Only the active view is sent, and the last update of a view is sent
  // before the next view becomes current, so the event context is this
  // view.
  emitViewUpdate(
    data,
    ViewOwner(sessionId: v.sessionId, sampled: v.sampled, closing: last),
  );
}

/// Counts an event in the view it happened in, and sends the view soon.
void _countInView(EventData data) {
  final view = _active;
  if (view == null) return;
  switch (data['event_type']) {
    case 'action':
      if (data['is_frustration'] == 1) view.frustrationCount++;
      // An error tap is a tap and a frustration. A rage tap is sent in
      // addition to the taps that it counts, so it is a frustration only.
      if (data['is_frustration'] != 1 || data['action_type'] != 'rage_tap') {
        view.actionCount++;
      }
    case 'error':
      view.errorCount++;
    case 'resource':
      view.resourceCount++;
    case 'long_task':
      view.longTaskCount++;
    default:
      return;
  }
  if (_throttleTimer != null) return;
  _throttleTimer = runLater(
    const Duration(milliseconds: _updateThrottleMs),
    () {
      _throttleTimer = null;
      if (identical(_active, view)) _send(view, false);
    },
  );
}

/// Connects the view counter of `emit.dart`. The views module calls it
/// itself when a view starts; `init` calls it too.
void installViewCounter() {
  if (_counterSet) return;
  _counterSet = true;
  setViewCounter(_countInView);
}

void _ensureRefresh() {
  if (_refreshTimer != null) return;
  _refreshTimer = runEvery(const Duration(milliseconds: viewRefreshMs), () {
    final v = _active;
    if (v != null) _send(v, false);
  });
}

void _stopRefresh() {
  _refreshTimer?.cancel();
  _refreshTimer = null;
  _throttleTimer?.cancel();
  _throttleTimer = null;
}

void _measureColdStart(_ActiveView view) {
  final processStart = deviceInfo().processStartMs;
  if (processStart <= 0 || view.startMs - processStart > _coldStartWindowMs) {
    return;
  }
  // The frame after the first view is built is the first one that the
  // user sees.
  afterFrame(() {
    final ms = nowMs() - processStart;
    _coldStart = (ms: ms, viewId: view.id);
    view.appStartMs = ms;
    view.appStartType = 'cold';
    if (identical(_active, view)) _send(view, false);
  });
}

/// The time to the first frame of the view (time to initial display),
/// when the app does not report its own load time. Without it a view has
/// a load time only in apps that call `reportViewLoaded`.
void _measureLoading(_ActiveView view) {
  afterFrame(() {
    // The view is still the one on screen, the app was not away, and the
    // app did not report a load time first.
    if (!identical(_active, view) ||
        view.wasPaused ||
        view.loadingTimeMs != null) {
      return;
    }
    view.loadingTimeMs = nowMs() - view.startMs;
    view.loadingTimeAuto = true;
    _send(view, false);
  });
}

/// Starts a screen view. A view with another key stops the current one.
void startView(
  String key, {
  String? name,
  Map<String, Object?>? attributes,
  int? startMs,
}) {
  if (!canRecord()) return;
  installViewCounter();
  final current = _active;
  if (current != null) {
    if (current.key == key) return;
    stopView(current.key);
  }
  // A tap that is still open belongs to the screen it was made on.
  releaseHeldTap();
  // A new screen ends the view that the app left in the background.
  final left = _paused;
  if (left != null) {
    _paused = null;
    _send(left, true, fromBackground: true);
  }
  final viewName = name == null || name.isEmpty ? key : name;
  final url = viewUrlFor(viewName);
  // Start or renew the session first, so a renewal cannot restart the
  // view that is made here.
  final session = getSession(true);
  _resetVitals(null);
  final view = _ActiveView(
    id: uuid(),
    sessionId: session.id,
    sampled: session.sampled,
    key: key,
    name: viewName,
    url: url.url,
    path: url.path,
    startMs: startMs ?? nowMs(),
    loadingType: _firstViewSeen ? 'route_change' : 'initial_load',
    attributes: attributes,
    vitalsSince: nowMs(),
  );
  _active = view;
  setCurrentViewInfo(view);
  _send(view, false);
  saveLastContext();
  _ensureRefresh();
  if (!_firstViewSeen) {
    _firstViewSeen = true;
    _measureColdStart(view);
  }
  _measureLoading(view);
  guardVoid(recorder.onViewChanged);
  for (final fn in List.of(_startListeners)) {
    try {
      fn(view);
    } catch (_) {
      // Listeners are best effort.
    }
  }
}

/// Stops the view with [key], or the current view.
void stopView([String? key]) {
  releaseHeldTap();
  final left = _paused;
  if (_active == null && left != null && (key == null || left.key == key)) {
    _paused = null;
    _send(left, true, fromBackground: true);
    return;
  }
  final v = _active;
  if (v == null || (key != null && v.key != key)) return;
  _active = null;
  _send(v, true);
  _stopRefresh();
}

ViewInfo? getActiveView() => _active;

/// Marks the current view as loaded. Sets `view_loading_time_ms`. The
/// app's time replaces the time to the first frame that the SDK took.
void reportViewLoaded({bool overwrite = false}) {
  final v = _active;
  if (v == null) return;
  if (v.loadingTimeMs != null && !v.loadingTimeAuto && !overwrite) return;
  v.loadingTimeMs = nowMs() - v.startMs;
  v.loadingTimeAuto = false;
  _send(v, false);
}

/// Time to full display: the app start until its first screen has its
/// data.
void reportAppFullyDisplayed() {
  if (_fullyDisplayedReported) return;
  final processStart = deviceInfo().processStartMs;
  if (processStart <= 0 || _coldStart == null) return;
  _fullyDisplayedReported = true;
  final ms = nowMs() - processStart;
  final v = _active;
  if (v != null) {
    v.ttfdMs = ms;
    _send(v, false);
  }
}

/// Time since the current view started, or -1 when there is none.
int viewElapsedMs() {
  final v = _active;
  return v == null ? -1 : nowMs() - v.startMs;
}

void addViewAttributes(Map<String, Object?> attributes) {
  final v = _active;
  if (v == null) return;
  v.attributes = {...?v.attributes, ...attributes};
}

/// Holds the view while the app is in the background. Its time so far is
/// sent now: the OS can end a background app.
///
/// The update keeps the view open (`view_is_active` 1). The last update
/// of a view closes it, and readers take the vitals of a view from its
/// closing update, so a view closed here and again later would count
/// twice.
void pauseViews() {
  final v = _active;
  if (v == null) return;
  _send(v, false);
  v.wasPaused = true;
  v.pausedAtMs = nowMs();
  _paused = v;
  _active = null;
  _stopRefresh();
}

/// The app is back: the view that it left goes on, with its id and
/// start, as the React Native reference SDK does. Its time spent does not
/// include the time away ([_timeSpentMs]). When the session ended while the app was
/// away, a new view starts, which starts the new session.
void resumeViews() {
  final v = _paused;
  if (v == null || _active != null) return;
  _paused = null;
  if (isSessionExpired() || peekSession()?.id != v.sessionId) {
    // The view that the app left closes in its own session, which has
    // ended.
    _send(v, true, fromBackground: true);
    startView(v.key, name: v.name, attributes: v.attributes);
    return;
  }
  // A return to the app is activity, and the vitals and the time away are
  // not the view's.
  getSession(true);
  _resetVitals(v);
  final pausedAt = v.pausedAtMs;
  if (pausedAt != null) {
    final away = nowMs() - pausedAt;
    if (away > 0) v.awayMs += away;
    v.pausedAtMs = null;
  }
  _active = v;
  setCurrentViewInfo(v);
  _send(v, false);
  _ensureRefresh();
}

/// The session ended: the open view belongs to the old session.
void restartViewForNewSession(String sessionId) {
  final old = _active;
  if (old == null || old.sessionId == sessionId) return;
  _active = null;
  _stopRefresh();
  // The old view closes in the old session, then the screen starts again
  // as a view of the new one.
  _send(old, true);
  startView(old.key, name: old.name, attributes: old.attributes);
}

void flushActiveView() {
  final v = _active;
  if (v != null) _send(v, false);
}

/// Test hook.
void resetViews() {
  _stopRefresh();
  _active = null;
  _paused = null;
  _firstViewSeen = false;
  _fullyDisplayedReported = false;
  _coldStart = null;
  _startListeners.clear();
  _tapReleaser = null;
  _counterSet = false;
  setViewCounter(null);
  setCurrentViewInfo(null);
  resetViewInfo();
}
