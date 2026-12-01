/// Records the session replay: captures of the screen as wireframes
/// (`walker.dart`), turned into rrweb events (`rrweb.dart`), and the
/// touches, sent in segments on the replay batch key.
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../core/clock.dart';
import '../core/config.dart';
import '../core/consent.dart' as consent;
import '../core/context.dart' as context;
import '../core/guard.dart';
import '../core/logger.dart';
import '../core/session.dart' as session;
import '../core/size.dart' as size;
import '../core/telemetry.dart';
import '../core/transport.dart' as transport;
import '../events/view_state.dart';
import 'rrweb.dart';
import 'walker.dart';

/// Snapshot interval while nothing prompts one. Unchanged screens send
/// nothing.
const int captureIntervalMs = 1000;

/// Captures after a touch or a screen change, to catch the result and its
/// animation.
const List<int> followUpDelaysMs = [120, 600];
const int dragFollowUpMs = 600;

/// A full snapshot at least this often, so a seek never replays a long
/// chain.
const int fullSnapshotEveryMs = 5 * 60 * 1000;
const int segmentMaxEvents = 200;
const int segmentMaxBytes = 60000;
const int segmentMaxAgeMs = 5000;
const int touchMoveThrottleMs = 50;

/// A touch that moves further than this (logical pixels) is a drag or a
/// scroll. It gets one follow-up capture, at [dragFollowUpMs], not the two
/// of a tap: a list can still move after the finger lifts, and each capture
/// during that motion costs UI isolate time when frames matter most. The
/// one capture shows where a fling stopped, which the next tick of the loop
/// can be up to a second late for.
const double dragSlopDp = 10;
const int maxNodes = 2000;
const int maxHiddenAreas = 200;

/// A capture that waits for a frame longer than this is given up, and the
/// next one can start. With no change on the screen, no frame comes.
const int _captureWaitMs = 2000;

/// Runs [fn] in a later turn of the event loop. Each slice of a walk, and
/// the diff and serialization after it, run in a turn of their own, so a
/// frame does not wait for a whole capture. Tests replace it to run the
/// steps of a capture at once.
@visibleForTesting
void Function(void Function() fn) replayLater = _nextTurn;

void _nextTurn(void Function() fn) {
  safeTimer(Duration.zero, fn);
}

/// What the recorder needs from the rest of the SDK. Tests replace
/// [replayHost].
class ReplayHost {
  const ReplayHost();

  ResolvedConfig? config() => getConfig();
  TrackingConsent trackingConsent() => consent.getConsent();
  session.SessionData? peekSession() => session.peekSession();
  bool isSessionExpired() => session.isSessionExpired();

  /// The id of the live session. Not activity: replay does not keep a
  /// session open.
  String sessionId() => session.getSession(false).id;

  /// The next segment index of the live session.
  int nextSegmentIndex() => session.nextReplaySegmentIndex();

  /// The next segment index of [ended], a session that just ended. The
  /// live counter belongs to the new session then.
  int endedSegmentIndex(session.SessionData ended) => ended.replaySegmentSeq++;

  void enqueue(Map<String, Object?> item, int bytes) =>
      transport.enqueue(transport.replayBatchKey, item, bytes);

  int jsonBytes(Object? value) => size.estimateJsonBytes(value);

  /// `app://<service>/<Screen>`, or `app://<service>` before the first
  /// screen.
  String href() {
    final url = getCurrentViewInfo()?.url ?? '';
    return url.isNotEmpty ? url : 'app://${getConfig()?.service ?? 'app'}';
  }
}

ReplayHost replayHost = const ReplayHost();

WireframeRecorder? _recorder;
bool _wanted = false;
bool _recording = false;
bool _foreground = true;
Element? _root;
Timer? _captureTimer;
List<Timer> _followUps = [];

/// The capture that waits for a frame: its token and when it was asked.
int _captureToken = 0;
int _captureAskedAt = 0;

/// A walk, or the diff after it, runs. A new capture waits for it.
bool _busy = false;
bool _pendingFull = true;
int _lastFullAt = 0;
List<Map<String, Object?>> _segment = [];
int _segmentBytes = 0;
Timer? _segmentTimer;
String _segmentSessionId = '';
String _flushedSessionId = '';
int _lastTouchMove = 0;
({double x, double y})? _touchStart;

/// Hidden and masked areas of the last snapshot, as [x, y, w, h].
List<List<double>> _hiddenAreas = [];
bool _dragging = false;

bool _eligible() {
  final c = replayHost.config();
  if (c == null || !c.replay.enabled || !_wanted || !_foreground) {
    return false;
  }
  if (replayHost.trackingConsent() != TrackingConsent.granted) return false;
  final s = replayHost.peekSession();
  return s != null && s.sampled && s.replaySampled;
}

/// The session id once part of its replay is queued, for `replay_id` on
/// events.
String replayIdForEvents() {
  return guard(() {
    final s = replayHost.peekSession();
    return s != null && _flushedSessionId == s.id && _recording ? s.id : '';
  }, '');
}

/// [ended] is the session that just ended, when the segment belongs to it.
/// Its counter is used then, because the live counter now belongs to the
/// new session.
void _flushSegment([session.SessionData? ended]) {
  _segmentTimer?.cancel();
  _segmentTimer = null;
  if (_segment.isEmpty) return;
  if (replayHost.trackingConsent() == TrackingConsent.notGranted) {
    // Consent was withdrawn: what was recorded is dropped, not queued.
    _segment = [];
    _segmentBytes = 0;
    return;
  }
  final events = _segment;
  final bytes = _segmentBytes;
  final sessionId = _segmentSessionId;
  _segment = [];
  _segmentBytes = 0;
  final index = ended != null && ended.id == sessionId
      ? replayHost.endedSegmentIndex(ended)
      : replayHost.nextSegmentIndex();
  replayHost.enqueue({
    'session_id': sessionId,
    'segment_index': index,
    'events': events,
  }, bytes);
  _flushedSessionId = sessionId;
}

void _push(List<RRWebEvent> events) {
  if (events.isEmpty) return;
  // An idle screen is still captured; the next activity starts a session
  // and a full snapshot (onReplaySessionRenew).
  if (replayHost.isSessionExpired()) return;
  final sessionId = replayHost.sessionId();
  if (_segment.isNotEmpty && _segmentSessionId != sessionId) _flushSegment();
  _segmentSessionId = sessionId;
  final offset = clockOffset();
  for (final e in events) {
    // Replay time must match event time, or the player puts taps and
    // errors at the wrong place.
    if (offset != 0) e.timestamp += offset;
    final json = e.toJson();
    _segment.add(json);
    // Measured in full: the transport counts these bytes toward its batch
    // size, and a full snapshot with pictures can be far larger than a
    // segment.
    _segmentBytes += replayHost.jsonBytes(json);
  }
  if (_segment.length >= segmentMaxEvents || _segmentBytes >= segmentMaxBytes) {
    _flushSegment();
  } else {
    _segmentTimer ??= safeTimer(
      const Duration(milliseconds: segmentMaxAgeMs),
      _flushSegment,
    );
  }
}

/// Asks for a capture. On an idle screen the walk is skipped, unless a
/// full snapshot is due, which needs the whole screen, or pictures wait to
/// be sent.
void _capture() {
  final recorder = _recorder;
  if (!_recording || recorder == null || _busy) return;
  final now = nowMs();
  if (_captureAskedAt != 0 && now - _captureAskedAt < _captureWaitMs) return;
  final full = _pendingFull || now - _lastFullAt > fullSnapshotEveryMs;
  final skipUnchanged = !full && !recorder.hasDeferredPictures;
  if (skipUnchanged && !screenChangedSinceWalk()) return;
  final token = ++_captureToken;
  _captureAskedAt = now;
  void run() {
    if (token != _captureToken) return;
    _captureAskedAt = 0;
    _walkAndApply();
  }

  // The walk reads the trees as the last frame left them. When a frame is
  // due (something changed), the walk waits for it, so it does not read a
  // tree that waits for build or layout. It starts in a turn after that
  // frame, not in its post-frame callback, so it does not make the frame
  // longer. With no frame due, the trees are as the screen shows them, and
  // the walk starts now.
  var idle = true;
  try {
    final binding = SchedulerBinding.instance;
    idle =
        binding.schedulerPhase == SchedulerPhase.idle &&
        !binding.hasScheduledFrame;
  } catch (_) {
    // No binding: nothing draws, and the walk finds no root.
  }
  if (idle) {
    run();
  } else {
    safeFrame(run);
  }
}

void _captureFailed(Object e) {
  incrTelemetry('replay_capture_failures');
  logger.debug('wireframe capture failed', e);
}

/// Starts a walk. Its slices run in turns of their own ([replayLater]).
void _walkAndApply() {
  final recorder = _recorder;
  final root = _root;
  if (!_recording || recorder == null || root == null || _busy) return;
  final token = _captureToken;
  final at = nowMs();
  final WireframeWalk? walk;
  try {
    walk = startWireframeWalk(
      root,
      maxNodes: maxNodes,
      maskDrawings:
          replayHost.config()?.replay.textAndInputPrivacy ==
          TextAndInputPrivacy.maskAll,
      privacyRules: replayHost.config()?.replay.privacyByWidgetType ?? const {},
    );
  } catch (e) {
    _captureFailed(e);
    return;
  }
  if (walk == null) return;
  _busy = true;
  _stepWalk(walk, at, token);
}

/// Runs one slice of [walk]. When the walk is done, the diff and the
/// serialization run in a later turn.
void _stepWalk(WireframeWalk walk, int at, int token) {
  // The loop stopped (background, a new session, consent): `_stopLoop`
  // made the recorder free again.
  if (token != _captureToken || !_recording) return;
  final WireframeSnapshot? snapshot;
  try {
    if (!walk.step()) {
      replayLater(() => _stepWalk(walk, at, token));
      return;
    }
    snapshot = walk.finish();
  } catch (e) {
    _busy = false;
    _captureFailed(e);
    return;
  }
  if (snapshot == null || !(snapshot.width > 0)) {
    _busy = false;
    return;
  }
  try {
    final areas = privateAreas(snapshot);
    // A cut walk did not reach every view: keep the areas known before,
    // up to a limit, as repeated cut walks would add the same areas again.
    _hiddenAreas = snapshot.truncated
        ? [...areas, ..._hiddenAreas].take(maxHiddenAreas).toList()
        : areas;
  } catch (e) {
    _captureFailed(e);
  }
  replayLater(() => _applySnapshot(snapshot!, at, token));
}

/// Turns a snapshot into replay events, and queues them.
void _applySnapshot(WireframeSnapshot snapshot, int at, int token) {
  if (token != _captureToken) return;
  _busy = false;
  final recorder = _recorder;
  if (!_recording || recorder == null) return;
  try {
    final full = _pendingFull || at - _lastFullAt > fullSnapshotEveryMs;
    final result = recorder.apply(snapshot, at, replayHost.href(), full);
    if (result.full) {
      _pendingFull = false;
      _lastFullAt = at;
    }
    _push(result.events);
  } catch (e) {
    _captureFailed(e);
  }
}

void _scheduleFollowUps([List<int> delays = followUpDelaysMs]) {
  if (!_recording) return;
  for (final t in _followUps) {
    t.cancel();
  }
  _followUps = [
    for (final d in delays) safeTimer(Duration(milliseconds: d), _capture),
  ];
}

void _startLoop() {
  _captureTimer ??= safePeriodic(
    const Duration(milliseconds: captureIntervalMs),
    _capture,
  );
}

void _stopLoop() {
  _captureTimer?.cancel();
  _captureTimer = null;
  for (final t in _followUps) {
    t.cancel();
  }
  _followUps = [];
  // A capture that waits for a frame, or a walk in slices, does not go on.
  _captureToken++;
  _captureAskedAt = 0;
  _busy = false;
}

/// Starts or stops recording to match the settings, consent and app state.
void syncRecording() {
  final should = _eligible();
  if (should == _recording) return;
  if (should) {
    final c = replayHost.config()!;
    _recorder ??= WireframeRecorder(
      PrivacyOptions(textAndInputPrivacy: c.replay.textAndInputPrivacy),
    );
    _recording = true;
    _pendingFull = true;
    _startLoop();
    _capture();
  } else {
    _recording = false;
    _stopLoop();
    _flushSegment();
    _recorder?.reset();
    _hiddenAreas = [];
  }
}

void initReplay() {
  context.setReplayIdProvider(replayIdForEvents);
  transport.setReplayDropHandler(onSegmentDropped);
  final c = replayHost.config();
  if (c == null || !c.replay.enabled) return;
  _wanted = c.replay.startRecordingImmediately;
  syncRecording();
}

void startRecording() {
  _wanted = true;
  syncRecording();
}

void stopRecording() {
  _wanted = false;
  syncRecording();
}

bool isRecording() => _recording;

/// A lost segment breaks the deltas after it; the next capture is a full
/// snapshot.
void onSegmentDropped() {
  guardVoid(() {
    incrTelemetry('replay_rebases');
    _pendingFull = true;
    _recorder?.reset();
  });
}

void onViewChanged() {
  if (!_recording) return;
  _pendingFull = true;
  _scheduleFollowUps();
}

void onReplaySessionRenew(session.SessionData? previous) {
  _flushSegment(previous);
  _recorder?.reset();
  _pendingFull = true;
  _recording = false;
  _stopLoop();
  syncRecording();
}

void onReplayBackground() {
  _foreground = false;
  _recording = false;
  _stopLoop();
  _flushSegment();
}

void onReplayForeground() {
  _foreground = true;
  _recorder?.reset();
  _pendingFull = true;
  syncRecording();
}

/// The element under which the walker captures the screen. `OodleRumApp`
/// sets it when it mounts, and sets null when it goes.
void setReplayRoot(Element? root) {
  guardVoid(() {
    if (identical(root, _root)) return;
    _root = root;
    if (root == null || !_recording) return;
    // A new root is a new screen. Capture it after its first frame.
    _pendingFull = true;
    safeFrame(_capture);
  });
}

/// Clears the replay root only when it is still [root]. An `OodleRumApp`
/// that goes calls it: a new one can have set its own root first.
void releaseReplayRoot(Element root) {
  guardVoid(() {
    if (identical(_root, root)) setReplayRoot(null);
  });
}

// --- Touches, from OodleRumApp ---

/// True when x, y is over a hidden or masked view of the last capture.
/// The position of a touch there can show what was typed (a custom PIN
/// pad). Known only while replay records.
bool isOverPrivateArea(double x, double y) {
  for (final a in _hiddenAreas) {
    if (x >= a[0] && x <= a[0] + a[2] && y >= a[1] && y <= a[1] + a[3]) {
      return true;
    }
  }
  return false;
}

bool _touchAllowed(double x, double y) {
  if (!_recording ||
      replayHost.config()?.replay.touchPrivacy == TouchPrivacy.hide) {
    return false;
  }
  return !isOverPrivateArea(x, y);
}

void _trackDrag(double x, double y) {
  final start = _touchStart;
  if (start == null || _dragging) return;
  if ((x - start.x).abs() > dragSlopDp || (y - start.y).abs() > dragSlopDp) {
    _dragging = true;
  }
}

/// Touch positions are in logical pixels of the view. The replay root
/// (`OodleRumApp`) fills the view, so they are also positions in the
/// wireframes.
void recordTouchStart(double x, double y) {
  guardVoid(() {
    _touchStart = (x: x, y: y);
    _dragging = false;
    if (!_touchAllowed(x, y)) return;
    _push([
      RRWebEvent(
        type: EventType.incrementalSnapshot,
        data: {
          'source': IncrementalSource.mouseInteraction,
          'type': MouseInteraction.touchStart,
          'id': bodyId,
          'x': x,
          'y': y,
        },
        timestamp: nowMs(),
      ),
    ]);
  });
}

void recordTouchMove(double x, double y) {
  guardVoid(() {
    _trackDrag(x, y);
    if (!_touchAllowed(x, y)) return;
    final now = nowMs();
    if (now - _lastTouchMove < touchMoveThrottleMs) return;
    _lastTouchMove = now;
    _push([
      RRWebEvent(
        type: EventType.incrementalSnapshot,
        data: {
          'source': IncrementalSource.touchMove,
          'positions': [
            {'x': x, 'y': y, 'id': bodyId, 'timeOffset': 0},
          ],
        },
        timestamp: now,
      ),
    ]);
  });
}

void recordTouchEnd(double x, double y, {required bool tap}) {
  guardVoid(() {
    _trackDrag(x, y);
    final dragged = _dragging;
    _touchStart = null;
    _dragging = false;
    if (_recording) {
      _scheduleFollowUps(dragged ? const [dragFollowUpMs] : followUpDelaysMs);
    }
    if (!_touchAllowed(x, y)) return;
    final now = nowMs();
    final events = [
      RRWebEvent(
        type: EventType.incrementalSnapshot,
        data: {
          'source': IncrementalSource.mouseInteraction,
          'type': MouseInteraction.touchEnd,
          'id': bodyId,
          'x': x,
          'y': y,
        },
        timestamp: now,
      ),
    ];
    if (tap) {
      events.add(
        RRWebEvent(
          type: EventType.incrementalSnapshot,
          data: {
            'source': IncrementalSource.mouseInteraction,
            'type': MouseInteraction.click,
            'id': bodyId,
            'x': x,
            'y': y,
          },
          timestamp: now,
        ),
      );
    }
    _push(events);
  });
}

/// Sends the open segment now (the app goes to the background, consent
/// changes).
void flushReplay() {
  _flushSegment();
}

/// Test hook: asks for a capture, as a tick of the loop does. The loop's
/// timers run in the SDK zone, which a test's fake clock does not drive.
@visibleForTesting
void captureNow() => _capture();

/// Test hook.
void resetReplay() {
  _stopLoop();
  _segmentTimer?.cancel();
  _segmentTimer = null;
  _recorder = null;
  _wanted = false;
  _recording = false;
  _foreground = true;
  _root = null;
  _pendingFull = true;
  _lastFullAt = 0;
  _segment = [];
  _segmentBytes = 0;
  _segmentSessionId = '';
  _flushedSessionId = '';
  _lastTouchMove = 0;
  _touchStart = null;
  _dragging = false;
  _hiddenAreas = [];
  replayHost = const ReplayHost();
  replayLater = _nextTurn;
  resetWalker();
}
