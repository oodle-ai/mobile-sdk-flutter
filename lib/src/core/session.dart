// STUB(B1): signatures that other modules use. B1 replaces the bodies.
const int sessionTimeoutMs = 15 * 60 * 1000;
const int sessionMaxDurationMs = 4 * 60 * 60 * 1000;

class SessionData {
  SessionData({
    required this.id,
    required this.startMs,
    required this.lastActivityMs,
    required this.sampled,
    required this.replaySampled,
    this.started = false,
    this.previousId,
  });
  final String id;
  final int startMs;
  int lastActivityMs;
  final bool sampled;
  final bool replaySampled;

  /// The first event of the session (with `session_is_new`) was queued.
  bool started;
  final String? previousId;
}

SessionData getSession([bool activity = true]) => throw UnimplementedError();
SessionData? peekSession() => null;
String getSessionId() => '';
bool isSessionExpired([int? now]) => true;
bool isSessionSampled() => false;
int nextReplaySegmentIndex() => 0;
void onSessionRenew(
  void Function(SessionData? previous, SessionData next) fn,
) {}
