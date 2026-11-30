import 'dart:convert';

import '../core/config.dart';
import '../core/consent.dart';
import '../core/context.dart';
import '../core/ids.dart';
import '../core/logger.dart';
import '../core/rate_limiter.dart';
import '../core/session.dart';
import '../core/telemetry.dart';
import '../core/transport.dart';

typedef EventData = Map<String, Object?>;

/// Types that a broken app can make in a loop. Views and visibility
/// changes are not in the list: they come at human speed, and a lost one
/// breaks a pair (a view with no end, a hide with no return).
const Set<String> _rateLimited = {
  'error',
  'action',
  'console',
  'resource',
  'long_task',
};

/// Fields that beforeSend cannot change: the identity of the event.
const List<String> _fixedFields = [
  'session_id',
  'event_type',
  'timestamp',
  'log_record_uid',
  'view_id',
];

/// The session and closing state of a view update.
class ViewOwner {
  const ViewOwner({
    required this.sessionId,
    required this.sampled,
    required this.closing,
  });

  /// The session of the view.
  final String sessionId;

  /// The session of the view is sampled; its updates are sent.
  final bool sampled;

  /// This update closes the view.
  final bool closing;
}

void Function(EventData data)? _viewCounter;
void Function(EventData data)? _errorObserver;

/// The views module counts each event in the view it happened in.
void setViewCounter(void Function(EventData data)? fn) {
  _viewCounter = fn;
}

/// The open tap learns of each error that is sent (held_tap.dart).
void setErrorObserver(void Function(EventData data)? fn) {
  _errorObserver = fn;
}

EventData? _applyBeforeSend(EventData event) {
  final hook = getConfig()?.beforeSend;
  if (hook == null) return event;
  final fixed = <String, Object?>{for (final f in _fixedFields) f: event[f]};
  try {
    // unguarded: the app's hook. Its exception is caught here, and its
    // result is checked.
    final out = hook(Map<String, Object?>.of(event));
    if (out == null) return null;
    return {...out, ...fixed};
  } catch (e) {
    // The hook can exist to remove something that must not be sent, so
    // an event whose hook throws is dropped, not sent unchanged.
    logger.warn('beforeSend threw; the event is dropped', e);
    return null;
  }
}

bool canRecord() =>
    getConfig() != null && getConsent() != TrackingConsent.notGranted;

/// The fields that mark the first event of a session, or null when this
/// is not it.
EventData? _sessionStartFields(EventData event) {
  final s = peekSession();
  final id = event['session_id'];
  if (s == null || s.started || id is! String || id != s.id) return null;
  return {
    'session_is_new': 1,
    if (s.previousId != null) 'session_previous_id': s.previousId,
  };
}

/// Runs beforeSend, and marks the event as the first of its session. The
/// start is claimed only when beforeSend keeps the event: claimed for an
/// event that the app drops, the flag was never sent and the session was
/// not counted.
EventData? _finishEvent(EventData built) {
  final start = _sessionStartFields(built);
  if (start != null) built.addAll(start);
  final event = _applyBeforeSend(built);
  if (event == null) return null;
  if (start != null && claimSessionStart(built['session_id'].toString())) {
    event.addAll(start);
  } else if (start != null) {
    // Another event of the session claimed the start first.
    event.remove('session_is_new');
    event.remove('session_previous_id');
  }
  return event;
}

/// Builds an event on the current context and queues it.
void emit(EventData data, {bool activity = true}) {
  if (!canRecord()) return;
  // Background work does not start a session after the last one ended.
  if (!activity && isSessionExpired()) return;
  if (!getSession(activity).sampled) return;
  if (isServerRateLimited('events')) return;
  final type = (data['event_type'] ?? '').toString();
  // A crash is the event that a storm of errors leads to, and the one
  // most needed: it is never rate limited.
  if (_rateLimited.contains(type) && data['error_is_crash'] != 1) {
    if (isServerRateLimited(type) || !tryConsume(type)) {
      incrTelemetry('events_rate_limited');
      return;
    }
  }
  // Before the error is counted: a crash sends the open tap first.
  if (type == 'error') _errorObserver?.call(data);
  incrementSessionCount(type);
  _viewCounter?.call(data);
  final built = <String, Object?>{
    'log_record_uid': uuid(),
    ...baseContext(activity),
    ...data,
  };
  final event = _finishEvent(built);
  if (event != null) enqueue(eventsBatchKey, event);
}

/// Sends one update of a view. Readers keep the highest
/// `view_update_seq` per `view_id`, and count the view from its first
/// update. Unsent updates of one view collapse into the newest, which
/// keeps the flags that count the view and the session.
///
/// An update goes out on the session of its view. Once that session has
/// ended, only the closing update goes out: readers take the vitals of a
/// view from it, and without it the view stays open. It is not activity,
/// so it does not keep the session open or start one.
void emitViewUpdate(EventData data, ViewOwner owner) {
  if (!canRecord()) return;
  if (!owner.sampled) return;
  final live = !isSessionExpired() && peekSession()?.id == owner.sessionId;
  if (!live && !owner.closing) return;
  if (isServerRateLimited('events')) return;
  if (live && data['view_update_seq'] == 1) incrementSessionCount('view');
  final built = <String, Object?>{
    'log_record_uid': uuid(),
    ...baseContext(false),
    ...data,
    'session_id': owner.sessionId,
  };
  if (data['view_update_seq'] == 1) built['view_is_new'] = 1;
  final event = _finishEvent(built);
  if (event == null) return;
  upsert(eventsBatchKey, 'view:${data['view_id']}', event, (prev, next) {
    final merged = Map<String, Object?>.of(next);
    if (prev['view_is_new'] == 1) merged['view_is_new'] = 1;
    if (prev['session_is_new'] == 1) merged['session_is_new'] = 1;
    final previousId = prev['session_previous_id'];
    if (previousId != null && previousId != '') {
      merged['session_previous_id'] = previousId;
    }
    return merged;
  });
}

/// Queues an event that is already complete, such as a crash from the
/// last run. It keeps its own session and time, and does not touch the
/// live session.
void emitRaw(EventData event) {
  if (!canRecord()) return;
  final out = _applyBeforeSend({'log_record_uid': uuid(), ...event});
  if (out != null) enqueue(eventsBatchKey, out);
}

/// Attributes go out as one JSON string, the same way as custom event
/// properties.
String attributesJson(Map<String, Object?>? attrs) {
  if (attrs == null || attrs.isEmpty) return '';
  try {
    final s = jsonEncode(attrs, toEncodable: (o) => o.toString());
    return s == '{}' ? '' : s;
  } catch (_) {
    return '';
  }
}
