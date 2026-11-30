import 'dart:async';

import 'clock.dart';
import 'ids.dart';
import 'storage.dart';
import 'timers.dart';

const String _sessionKey = 'session';

/// A session ends after this much time with no activity.
const int sessionTimeoutMs = 15 * 60 * 1000;

/// A session never lasts longer than this.
const int sessionMaxDurationMs = 4 * 60 * 60 * 1000;

/// The delay of a session write after a change of its counts.
const int _writeDelayMs = 1000;

class SessionData {
  SessionData({
    required this.id,
    required this.startMs,
    required this.lastActivityMs,
    required this.sampled,
    required this.replaySampled,
    this.started = false,
    this.previousId,
    this.viewCount = 0,
    this.errorCount = 0,
    this.actionCount = 0,
    this.replaySegmentSeq = 0,
  });
  final String id;

  /// When the session started (`createdAt` in the stored form).
  final int startMs;
  int lastActivityMs;
  final bool sampled;
  final bool replaySampled;

  /// The first event of the session (with `session_is_new`) was queued.
  bool started;

  /// The session this one followed (`session_previous_id`), if any.
  final String? previousId;
  int viewCount;
  int errorCount;
  int actionCount;
  int replaySegmentSeq;

  Map<String, Object?> toJson() => {
    'id': id,
    'createdAt': startMs,
    'lastActivity': lastActivityMs,
    'viewCount': viewCount,
    'errorCount': errorCount,
    'actionCount': actionCount,
    'sampled': sampled,
    'replaySampled': replaySampled,
    'replaySegmentSeq': replaySegmentSeq,
    'started': started,
    if (previousId != null) 'previousId': previousId,
  };
}

SessionData? _current;
bool _loaded = false;
double _sessionRate = 100;
double _replayRate = 100;
Timer? _saveTimer;
final List<void Function(SessionData? previous, SessionData next)>
_renewListeners = [];

void setSampleRates(double session, double replay) {
  _sessionRate = session;
  _replayRate = replay;
}

bool _roll(double rate) => randomUnit() * 100 < rate;

/// Writes the session on the I/O threads, so the file write does not
/// block the UI isolate. Only the way to the background writes it
/// synchronously (`flushSession`): there the app can be ended at once. A
/// write that has not run when the process ends loses only the last
/// changes: the next launch starts a session of its own, and the saved
/// session gives only `session_previous_id`.
void _write({bool sync = false}) {
  _saveTimer?.cancel();
  _saveTimer = null;
  final c = _current;
  if (c == null) return;
  if (sync) {
    storage.setJson(_sessionKey, c.toJson());
  } else {
    storage.setJsonAsync(_sessionKey, c.toJson());
  }
}

void _scheduleWrite() {
  if (_saveTimer != null) return;
  _saveTimer = runLater(const Duration(milliseconds: _writeDelayMs), () {
    _saveTimer = null;
    _write();
  });
}

int _int(Object? v, int fallback) =>
    v is num && v.isFinite ? v.toInt() : fallback;
bool _bool(Object? v, bool fallback) => v is bool ? v : fallback;

/// The session of the last launch, ended. Each launch starts a session of
/// its own at its first activity, as other mobile RUM SDKs do, and that
/// session links to this one (`session_previous_id`). Kept across
/// launches, one session held the crashes of several runs, and its
/// crash-free rate did not match other RUM SDKs on the same data. The
/// crash that ended the last run is still reported on its own session,
/// from the saved context (`reportPendingCrash`).
SessionData? _load() {
  final raw = storage.getJson(_sessionKey);
  if (raw is! Map<String, Object?>) return null;
  final id = raw['id'];
  if (id is! String) return null;
  final now = nowMs();
  return SessionData(
    id: id,
    startMs: _int(raw['createdAt'], now),
    lastActivityMs: 0,
    viewCount: _int(raw['viewCount'], 0),
    errorCount: _int(raw['errorCount'], 0),
    actionCount: _int(raw['actionCount'], 0),
    sampled: _bool(raw['sampled'], true),
    replaySampled: _bool(raw['replaySampled'], false),
    replaySegmentSeq: _int(raw['replaySegmentSeq'], 0),
    started: _bool(raw['started'], true),
  );
}

bool _expired(SessionData s, int now) =>
    now - s.lastActivityMs > sessionTimeoutMs ||
    now - s.startMs > sessionMaxDurationMs;

/// [fn] runs each time a new session starts.
void onSessionRenew(void Function(SessionData? previous, SessionData next) fn) {
  _renewListeners.add(fn);
}

SessionData _renew(int now) {
  final previous = _current;
  final sampled = _roll(_sessionRate);
  final next = SessionData(
    id: uuid(),
    startMs: now,
    lastActivityMs: now,
    sampled: sampled,
    replaySampled: sampled && _roll(_replayRate),
    previousId: previous?.id,
  );
  _current = next;
  _write();
  for (final fn in List.of(_renewListeners)) {
    try {
      fn(previous, next);
    } catch (_) {
      // A listener must not stop the session from starting.
    }
  }
  return next;
}

/// The live session. Only user activity ([activity]: a tap, a new
/// screen, a return to the app) starts a new one when the last one
/// ended. Background work (view refreshes, replay, requests the app
/// makes by itself) gets the ended session and must drop its event
/// (`isSessionExpired`): an app left open on one screen would otherwise
/// start a new session every [sessionTimeoutMs], which other RUM SDKs do
/// not.
SessionData getSession([bool activity = true]) {
  final now = nowMs();
  if (!_loaded) {
    _loaded = true;
    _current = _load();
  }
  final c = _current;
  if (c == null || (activity && _expired(c, now))) return _renew(now);
  if (activity) {
    c.lastActivityMs = now;
    _scheduleWrite();
  }
  return c;
}

String getSessionId() => isSessionExpired() ? '' : getSession(false).id;

/// The session as it is now, without starting or renewing one.
SessionData? peekSession() {
  if (!_loaded) {
    _loaded = true;
    _current = _load();
  }
  return _current;
}

/// False only when the live session is known and not sampled. With no
/// session, or one that has ended, the next event rolls a new one, and
/// the renew listeners hear of it.
bool isSessionSampled() {
  final s = peekSession();
  if (s == null || isSessionExpired()) return true;
  return s.sampled;
}

/// True when the stored session would be replaced by the next event.
bool isSessionExpired([int? now]) {
  final s = peekSession();
  return s == null || _expired(s, now ?? nowMs());
}

/// Ends the session. The next event starts a new one.
void stopSession() {
  final c = _current;
  if (c != null) {
    c.lastActivityMs = 0;
    _write();
  }
}

/// Segment indices name the stored replay object, so they must never
/// repeat within a session. The counter is kept with the session and
/// written at once, because a lost increment would let the next app start
/// overwrite a stored segment. The write is on the I/O threads, as every
/// session write: the counter is in memory for this process, and a new
/// process starts a new session at its first activity.
int nextReplaySegmentIndex() {
  final s = getSession(false);
  final index = s.replaySegmentSeq;
  s.replaySegmentSeq = index + 1;
  _write();
  return index;
}

/// True once per session, for the event that is sent first. Readers count
/// sessions from this flag, whatever kind of event comes first.
bool claimSessionStart(String sessionId) {
  final s = peekSession();
  if (s == null || s.id != sessionId || s.started) return false;
  s.started = true;
  _write();
  return true;
}

void incrementSessionCount(String eventType) {
  final s = getSession(false);
  switch (eventType) {
    case 'view':
      s.viewCount++;
    case 'error':
      s.errorCount++;
    case 'action':
      s.actionCount++;
    default:
      return;
  }
  _scheduleWrite();
}

/// Writes the session synchronously, on the way to the background.
void flushSession() {
  _write(sync: true);
}

/// Test hook.
void resetSessionState() {
  _saveTimer?.cancel();
  _saveTimer = null;
  _current = null;
  _loaded = false;
  _renewListeners.clear();
  _sessionRate = 100;
  _replayRate = 100;
}
