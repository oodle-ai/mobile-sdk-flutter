/// Batches, sends and keeps the SDK's data.
///
/// The transport loses nothing and sends nothing twice:
///
/// - Only answers from the collector (429, 5xx) count toward
///   [_maxRetryAttempts]. A send that cannot reach the collector
///   (offline, a timeout) backs off and tries again until the body is
///   [_maxRetryAgeMs] old. A phone can be offline for hours.
/// - Every body has an id that stays the same on every send and across
///   restarts ([batchIdHeader]). A body is sent again when its answer was
///   lost (the app was suspended or ended while it waited), and the
///   collector stores a body with the same id once.
/// - The outbox on disk is the only copy of what it holds. It is removed
///   only when the bodies in it have answers ([_syncOutboxAfterSend]).
/// - The retry queue is oldest first, so replay segments arrive in the
///   order that they were recorded.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import '../version.dart';
import 'clock.dart';
import 'config.dart';
import 'guard.dart';
import 'ids.dart';
import 'internal.dart';
import 'logger.dart';
import 'otlp.dart';
import 'size.dart';
import 'storage.dart';
import 'telemetry.dart';
import 'timers.dart';

typedef Payload = Map<String, Object?>;

const String ingestPath = '/v1/rum/ingest';

/// The client spans, as OTLP/JSON (the browser SDK's trace path).
const String tracesPath = '/v1/rum/traces';
const String eventsBatchKey = 'events';
const String replayBatchKey = 'replay';
const String telemetryBatchKey = 'sdk_telemetry';

/// Client spans. They are not a section of the envelope: they go in a
/// body of their own to [tracesPath], through the same retries and outbox.
const String spansBatchKey = 'spans';

/// The `sdk_name` of the envelope header, so the collector can tell this
/// SDK from the others.
const String sdkName = 'flutter';

/// The id of a body, the same on every send of it, so the collector can
/// tell a body that it already has: a body is sent again when its answer
/// was lost (the app was suspended or ended while it waited).
const String batchIdHeader = 'X-Oodle-Batch-Id';

/// The instrumentation scope of the client spans.
const String spanScopeName = 'oodle_flutter';

const int _maxBatchItems = 50;
const int _maxBatchBytes = 500000;

/// The longest time that a queued item is only in memory
/// ([_scheduleQueuePersist]).
const int _queuePersistMs = 5000;
const int _maxItemBytes = 256000;

/// Items held while consent is pending, per batch key.
const int _maxHeldItems = 1000;
const int _maxInFlight = 4;
const int _maxRetryBytes = 10000000;

/// Answers from the collector that a body can fail with (429, 5xx) before
/// it is dropped. Failures to reach the collector at all (offline, a
/// timeout) do not count: a phone can be offline for hours, and its data
/// is sent when it is back. [_maxRetryAgeMs] and [_maxRetryBytes] bound
/// those.
const int _maxRetryAttempts = 8;

/// A body that could not be sent for this long is dropped, as other
/// mobile RUM SDKs do.
const int _maxRetryAgeMs = 18 * 60 * 60 * 1000;
const int _initialBackoffMs = 1000;
const int _maxBackoffMs = 60000;
const int _requestTimeoutMs = 30000;
const int _persistDelayMs = 2000;

/// Upper bound for the outbox that survives an app restart.
const int _maxOutboxChars = 4000000;
const String _outboxKey = 'outbox';
const List<String> _flushOrder = [
  eventsBatchKey,
  replayBatchKey,
  telemetryBatchKey,
];

class _Queue {
  final List<Payload> items = [];
  final Map<String, int> upsertIndex = {};
  int bytes = 0;
}

class _RetryItem {
  _RetryItem({
    required this.id,
    required this.path,
    required this.createdAt,
    required this.body,
    required this.attempts,
    required this.failures,
    required this.carriesReplay,
    required this.notBefore,
    required this.seq,
  });

  /// The same on every send of the body: [batchIdHeader].
  final String id;

  /// The collector path: [ingestPath], or [tracesPath] for spans.
  final String path;

  /// When the body was built, for [_maxRetryAgeMs].
  final int createdAt;
  final String body;

  /// Failed answers from the collector (429, 5xx), for
  /// [_maxRetryAttempts].
  final int attempts;

  /// All failed sends, for the backoff.
  final int failures;
  final bool carriesReplay;

  /// Earliest time to send again, after a failure.
  final int notBefore;

  /// Order of build in this process, for bodies built in the same ms. Not
  /// stored.
  final int seq;

  _RetryItem copyWith({int? attempts, int? failures, int? notBefore}) =>
      _RetryItem(
        id: id,
        path: path,
        createdAt: createdAt,
        body: body,
        attempts: attempts ?? this.attempts,
        failures: failures ?? this.failures,
        carriesReplay: carriesReplay,
        notBefore: notBefore ?? this.notBefore,
        seq: seq,
      );
}

/// Oldest first: by build time, then by build order.
int _olderFirst(_RetryItem a, _RetryItem b) {
  final d = a.createdAt - b.createdAt;
  return d != 0 ? d : a.seq - b.seq;
}

/// The answer of the collector.
class PostResult {
  const PostResult({
    required this.status,
    this.rateLimits,
    this.date,
    this.retryAfter,
  });

  /// The HTTP status, or 0 when the collector could not be reached.
  final int status;

  /// The `X-Oodle-Rate-Limits` header.
  final String? rateLimits;

  /// The `Date` header, for the clock offset.
  final String? date;

  /// The `Retry-After` header: the collector asks for no send of the
  /// body before then.
  final String? retryAfter;
}

/// The longest wait that a `Retry-After` header can ask for. A wrong
/// header must not stop the sends of a body for hours.
const int _maxRetryAfterMs = 10 * 60 * 1000;

/// The wait in ms that a `Retry-After` header asks for (seconds, or an
/// HTTP date), or null for no header or a header that is not valid.
int? retryAfterMs(String? header, int now) {
  if (header == null) return null;
  final v = header.trim();
  if (v.isEmpty) return null;
  int? ms;
  final seconds = int.tryParse(v);
  if (seconds != null) {
    ms = seconds * 1000;
  } else {
    try {
      ms = HttpDate.parse(v).millisecondsSinceEpoch - now;
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }
  if (ms <= 0) return null;
  return ms > _maxRetryAfterMs ? _maxRetryAfterMs : ms;
}

/// Posts one body. The body is gzip bytes when the headers have
/// `Content-Encoding: gzip`.
typedef Poster =
    Future<PostResult> Function(
      String url,
      Map<String, String> headers,
      List<int> body,
    );

final Map<String, _Queue> _queues = {};
List<_RetryItem> _retryQueue = [];
int _retryBytes = 0;
Timer? _retryTimer;
Timer? _flushTimer;
Timer? _persistTimer;
Timer? _queuePersistTimer;

/// True after this process wrote an outbox that it has not removed.
bool _outboxOnDisk = false;

/// True when that outbox also holds items from the batch queues.
bool _outboxHasHeld = false;

/// Bodies sent and not yet answered. The outbox keeps them, see
/// [persistOutbox].
final Set<_RetryItem> _inFlight = {};

/// Goes up when consent is withdrawn ([clearAll]). The answer to a body
/// sent before that is ignored: a failed body must not go back in the
/// queue.
int _generation = 0;

/// The JSON string of each body, by body id. A body is up to 500 KB, and
/// the outbox is written after each change of the retry queue; escaping
/// every body again on each write costs the UI isolate most while
/// offline.
final Map<String, String> _bodyJson = {};
int _nextSeq = 0;
bool Function() _canSend = () => true;
void Function()? _replayDropHandler;
bool _authWarned = false;

/// True from [deferRestoreOutbox] until the outbox of the last run is
/// read. A write of the outbox before that reads it first: the file on
/// disk is the only copy of what it holds.
bool _restorePending = false;
final Map<String, int> _rateLimitedUntil = {};
final List<Completer<void>> _settledWaiters = [];

/// Bodies of this size and more are compressed on another isolate, so
/// the UI isolate does not miss frames.
int _isolateCompressBytes = 64 * 1024;

/// Test hook: the body size from which compression runs on another
/// isolate. Null gives the default.
void setIsolateCompressBytes(int? bytes) {
  _isolateCompressBytes = bytes ?? 64 * 1024;
}

/// The random source of the backoff. Tests replace it.
double Function() retryRandom = randomUnit;

HttpClient? _client;

/// Gives the plain `dart:io` client. An `HttpOverrides` that the app or
/// another SDK set before Oodle wraps each new client. Through it, the
/// SDK's uploads, with their API key, would be recorded by that code.
class _PlainHttp extends HttpOverrides {}

bool _redirectWarned = false;

Future<PostResult> _httpPost(
  String url,
  Map<String, String> headers,
  List<int> body,
) async {
  final client = _client ??= HttpOverrides.runWithHttpOverrides<HttpClient>(
    () => HttpClient(),
    _PlainHttp(),
  )..connectionTimeout = const Duration(milliseconds: _requestTimeoutMs);
  HttpClientRequest? request;
  Future<PostResult> send() async {
    final req = request = await client.postUrl(Uri.parse(url));
    // A redirect is an answer of its own (see _send): a POST that follows
    // one can lose its body or change to a GET.
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.contentLength = body.length;
    req.add(body);
    final res = await req.close();
    // The answer has no body that the SDK reads; it is read to its end so
    // the connection can be used again.
    await res.drain<void>();
    return PostResult(
      status: res.statusCode,
      rateLimits: res.headers.value('X-Oodle-Rate-Limits'),
      date: res.headers.value(HttpHeaders.dateHeader),
      retryAfter: res.headers.value(HttpHeaders.retryAfterHeader),
    );
  }

  try {
    return await send().timeout(
      const Duration(milliseconds: _requestTimeoutMs),
    );
  } on TimeoutException {
    request?.abort();
    rethrow;
  }
}

Poster _poster = _httpPost;

/// Test hook: replace the HTTP client. Null gives the default.
void setPoster(Poster? p) {
  _poster = p ?? _httpPost;
}

/// Events stay queued while this returns false (consent is pending).
void setCanSend(bool Function() fn) {
  _canSend = fn;
}

/// Lets the replay recorder start a new full snapshot when a segment is
/// lost. rrweb events are deltas, so a lost segment breaks every later
/// event until the next full snapshot.
void setReplayDropHandler(void Function()? fn) {
  _replayDropHandler = fn;
}

void _onDropped(bool carriesReplay) {
  incrTelemetry('transport_drops');
  if (carriesReplay) _replayDropHandler?.call();
}

_Queue _getQueue(String key) => _queues.putIfAbsent(key, _Queue.new);

({int bytes, bool oversized}) _measure(String key, Payload item, [int? hint]) {
  if (key == replayBatchKey) {
    // A full snapshot cannot be split, and the recorder already bounds
    // segment size, so replay items are never rejected for size. They are
    // measured in full: a capped measure let a "500 KB" batch hold
    // several megabytes of snapshots.
    return (bytes: hint ?? estimateJsonBytes(item), oversized: false);
  }
  final bytes = estimateJsonBytes(item, _maxItemBytes + 1);
  return (bytes: bytes, oversized: bytes > _maxItemBytes);
}

void _trimHeld(String key, _Queue q) {
  if (_canSend() || q.items.length <= _maxHeldItems) return;
  final drop = q.items.length - _maxHeldItems;
  q.items.removeRange(0, drop);
  q.upsertIndex.clear();
  q.bytes = 0;
  incrTelemetry('events_should_send_dropped', drop);
  if (key == replayBatchKey) _replayDropHandler?.call();
}

void _afterAdd(_Queue q) {
  if (_canSend() &&
      (q.items.length >= _maxBatchItems || q.bytes >= _maxBatchBytes)) {
    flush();
    return;
  }
  _scheduleFlush();
  _scheduleQueuePersist();
}

void enqueue(String key, Map<String, Object?> item, [int? bytesHint]) {
  final m = _measure(key, item, bytesHint);
  if (m.oversized) {
    logger.warn('Dropping a $key item of ${m.bytes} bytes');
    _onDropped(key == replayBatchKey);
    return;
  }
  final q = _getQueue(key);
  q.items.add(item);
  q.bytes += m.bytes;
  _trimHeld(key, q);
  _afterAdd(q);
}

/// Replaces the queued item with the same [itemKey], or adds it. [merge]
/// gets the queued item and the new one, and returns what to keep.
void upsert(
  String key,
  String itemKey,
  Payload item, [
  Payload Function(Payload previous, Payload next)? merge,
]) {
  final m = _measure(key, item);
  if (m.oversized) {
    _onDropped(false);
    return;
  }
  final q = _getQueue(key);
  final at = q.upsertIndex[itemKey];
  if (at != null) {
    final kept = merge != null ? merge(q.items[at], item) : item;
    q.bytes += m.bytes - _measure(key, q.items[at]).bytes;
    q.items[at] = kept;
  } else {
    q.upsertIndex[itemKey] = q.items.length;
    q.items.add(item);
    q.bytes += m.bytes;
  }
  _trimHeld(key, q);
  _afterAdd(q);
}

int _flushIntervalMs() =>
    getConfig()?.flushIntervalMs ?? defaultFlushIntervalMs;

/// A queued item waits in memory until the next flush, up to the flush
/// interval. An app that ends in the foreground without warning (a native
/// crash, the OS) loses what waits. So when the interval is longer than
/// [_queuePersistMs], the queue goes to the outbox after
/// [_queuePersistMs]: at most that much is lost. The flush that sends the
/// items then writes the outbox again ([_outboxHasHeld]), so it holds
/// them in their body, with its id.
void _scheduleQueuePersist() {
  if (_queuePersistTimer != null || _flushIntervalMs() <= _queuePersistMs) {
    return;
  }
  _queuePersistTimer = runLater(
    const Duration(milliseconds: _queuePersistMs),
    () {
      _queuePersistTimer = null;
      if (hasQueuedItems()) persistOutbox();
    },
  );
}

void _scheduleFlush() {
  if (_flushTimer != null) return;
  _flushTimer = runLater(Duration(milliseconds: _flushIntervalMs()), () {
    _flushTimer = null;
    flush();
  });
}

Object? _toEncodable(Object? o) => o.toString();

String _json(Object? value) => jsonEncode(value, toEncodable: _toEncodable);

/// The NDJSON envelope of the browser SDK: a header line, then a line
/// with the type and count of each section and a line with its items.
String buildEnvelope(List<({String type, List<Payload> items})> sections) {
  var sessionId = '';
  for (final s in sections) {
    if (s.items.isEmpty) continue;
    final id = s.items.first['session_id'];
    if (id is String) {
      sessionId = id;
      break;
    }
  }
  final lines = <String>[
    _json({
      'session_id': sessionId,
      'sdk_name': sdkName,
      'sdk_version': sdkVersion,
    }),
  ];
  for (final s in sections) {
    lines.add(_json({'type': s.type, 'count': s.items.length}));
    lines.add(_json(s.items));
  }
  return lines.join('\n');
}

List<Payload> _takeQueue(String key) {
  final q = _queues[key];
  if (q == null || q.items.isEmpty) return [];
  q.upsertIndex.clear();
  q.bytes = 0;
  final items = List<Payload>.of(q.items);
  q.items.clear();
  return items;
}

List<({String type, List<Payload> items})> _takeSections() {
  int rank(String k) {
    final i = _flushOrder.indexOf(k);
    return i < 0 ? 99 : i;
  }

  final keys = _queues.keys.toList()..sort((a, b) => rank(a) - rank(b));
  final sections = <({String type, List<Payload> items})>[];
  for (final key in keys) {
    if (key == spansBatchKey) continue;
    final items = _takeQueue(key);
    if (items.isEmpty) continue;
    sections.add((type: key, items: items));
  }
  return sections;
}

/// Sends everything queued now. It does nothing while consent is
/// pending.
void flush() {
  _flushTimer?.cancel();
  _flushTimer = null;
  // The queues are taken below; a write for them is not needed.
  if (_queuePersistTimer != null && getConfig() != null && _canSend()) {
    _queuePersistTimer?.cancel();
    _queuePersistTimer = null;
  }
  if (getConfig() == null || !_canSend()) return;
  final bodies = <_RetryItem>[];
  final sections = _takeSections();
  if (sections.isNotEmpty) {
    final carriesReplay = sections.any((s) => s.type == replayBatchKey);
    bodies.add(_newBody(ingestPath, buildEnvelope(sections), carriesReplay));
  }
  final spans = _takeQueue(spansBatchKey);
  if (spans.isNotEmpty) {
    bodies.add(
      _newBody(
        tracesPath,
        buildTraceBody(spans, name: spanScopeName, version: sdkVersion),
        false,
      ),
    );
  }
  if (bodies.isEmpty) return;
  for (final item in bodies) {
    if (_retryQueue.isNotEmpty) {
      // Older bodies wait, maybe for the backoff after a failure
      // (offline). The new body goes after them: sent now, it would fail
      // too while offline, and replay segments must arrive in the order
      // recorded.
      _addRetry(item);
      _drainRetries();
    } else {
      // _sendBody puts the body in flight (or in the retry queue) before
      // it waits for the answer.
      _startSend(item);
    }
  }
  // The outbox holds the items of this body as queued items. If the app
  // ends before the outbox is written again, the next start sends them in
  // a body with a new id, which the collector cannot tell from a new
  // body. Written now, the outbox holds them in this body, with its id.
  if (_outboxHasHeld) persistOutbox();
}

_RetryItem _newBody(String path, String body, bool carriesReplay) => _RetryItem(
  id: uuid(),
  path: path,
  createdAt: nowMs(),
  body: body,
  attempts: 0,
  failures: 0,
  carriesReplay: carriesReplay,
  notBefore: 0,
  seq: _nextSeq++,
);

Map<String, String> _headers(_RetryItem item) {
  final c = getConfig()!;
  return {
    'X-OODLE-INSTANCE': c.instanceId,
    'X-API-KEY': c.apiKey,
    'Content-Type': 'application/json',
    batchIdHeader: item.id,
    // The resource tracker skips a request with this header, so an
    // upload never records itself and never feeds the next upload.
    internalRequestHeader: '1',
  };
}

List<int> _gzip(String raw) => gzip.encode(utf8.encode(raw));

/// Compresses a body. A large body is compressed on another isolate:
/// gzip of 500 KB on the UI isolate costs frames on each upload.
Future<({List<int> body, bool gzip})> _compress(String raw) async {
  try {
    if (raw.length >= _isolateCompressBytes) {
      return (body: await Isolate.run(() => _gzip(raw)), gzip: true);
    }
    return (body: _gzip(raw), gzip: true);
  } catch (_) {
    incrTelemetry('compression_failures');
    return (body: utf8.encode(raw), gzip: false);
  }
}

Future<PostResult> _post(String url, Map<String, String> h, String raw) async {
  final c = await _compress(raw);
  if (c.gzip) h['Content-Encoding'] = 'gzip';
  return _poster(url, h, c.body);
}

void _parseRateLimits(String? header) {
  if (header == null || header.isEmpty) return;
  final now = nowMs();
  for (final part in header.split(',')) {
    final kv = part.trim().split(':');
    if (kv.length < 2) continue;
    final cat = kv[0].trim();
    final n = int.tryParse(kv[1].trim());
    if (cat.isNotEmpty && n != null) _rateLimitedUntil[cat] = now + n * 1000;
  }
}

/// True while the collector asked for no events of [category].
bool isServerRateLimited(String category) {
  final until = _rateLimitedUntil[category];
  if (until == null) return false;
  if (nowMs() >= until) {
    _rateLimitedUntil.remove(category);
    return false;
  }
  return true;
}

/// Starts a send. The send runs in the SDK's zone: a timer or an error in
/// it never reaches the app's zone.
void _startSend(_RetryItem item) {
  sdkZone.run(() => guardFuture(_sendBody(item)));
}

Future<void> _sendBody(_RetryItem item) async {
  final config = getConfig();
  if (config == null) return;
  if (_inFlight.length >= _maxInFlight) {
    _addRetry(item);
    return;
  }
  _inFlight.add(item);
  final gen = _generation;
  try {
    final sentAt = nowMs();
    logger.debug('send ${_short(item.id)} ${item.body.length}');
    final res = await _post(
      '${config.endpoint}${item.path}',
      _headers(item),
      item.body,
    );
    logger.debug('answer ${_short(item.id)} ${res.status} ${nowMs() - sentAt}');
    if (gen != _generation) {
      // Consent was withdrawn while the body was sent.
      _removeInFlight(item);
      return;
    }
    if (res.status > 0) observeServerDate(res.date, sentAt, nowMs());
    _parseRateLimits(res.rateLimits);
    if (res.status == 429 || res.status >= 500) {
      _removeInFlight(item);
      _addRetry(item, _Failure.answer, retryAfterMs(res.retryAfter, nowMs()));
    } else if (res.status <= 0) {
      _removeInFlight(item);
      _addRetry(item, _Failure.unreachable);
    } else {
      if (res.status >= 300 && res.status < 400) {
        // The SDK does not follow a redirect: the endpoint must be the
        // final URL. A body that is sent again gets the same answer.
        if (!_redirectWarned) {
          _redirectWarned = true;
          logger.error(
            'The collector answered a redirect (HTTP ${res.status}). '
            'Set endpoint to the final URL.',
          );
        }
        _onDropped(item.carriesReplay);
      } else if (res.status >= 400) {
        // The request itself is wrong (bad key, bad body). Sending it
        // again cannot succeed.
        if ((res.status == 401 || res.status == 403) && !_authWarned) {
          _authWarned = true;
          logger.error(
            'The collector rejected the API key (HTTP ${res.status}). '
            'Check apiKey and instanceId.',
          );
        }
        _onDropped(item.carriesReplay);
      }
      _removeInFlight(item);
      _syncOutboxAfterSend();
    }
  } catch (e) {
    logger.debug('send failed ${_short(item.id)}', e);
    _removeInFlight(item);
    if (gen != _generation) return;
    incrTelemetry('send_failures');
    _addRetry(item, _Failure.unreachable);
  } finally {
    if (gen == _generation) _drainRetries();
  }
}

String _short(String id) => id.length > 8 ? id.substring(0, 8) : id;

void _removeInFlight(_RetryItem item) {
  _inFlight.remove(item);
  _notifyIfSettled();
}

void _notifyIfSettled() {
  if (_inFlight.isNotEmpty || _settledWaiters.isEmpty) return;
  final waiters = List.of(_settledWaiters);
  _settledWaiters.clear();
  for (final c in waiters) {
    c.complete();
  }
}

/// Completes when no body waits for an answer. The way to the background
/// keeps the app running until then, on iOS.
Future<void> whenSendsSettled() {
  if (_inFlight.isEmpty) return Future<void>.value();
  final c = Completer<void>();
  _settledWaiters.add(c);
  return c.future;
}

/// Called when a body has its final answer. The outbox on disk can still
/// hold it, and the next start would send it again. When no other body
/// waits for an answer, the outbox is removed now. Otherwise it is
/// written again after the usual delay, so that a queue that drains after
/// an outage is not serialized once per body.
///
/// Items in the batch queues count only when the outbox holds them (a
/// crash read at start, or a write of a waiting queue). Usually they are
/// not on disk, and writing them after each send would serialize the
/// queue on every flush.
void _syncOutboxAfterSend() {
  if (!_outboxOnDisk) return;
  if (_retryQueue.isNotEmpty || _inFlight.isNotEmpty || _outboxHasHeld) {
    _schedulePersist();
  } else {
    _removeOutbox();
  }
}

void _removeOutbox() {
  _persistTimer?.cancel();
  _persistTimer = null;
  storage.remove(_outboxKey);
  _outboxOnDisk = false;
  _outboxHasHeld = false;
  _bodyJson.clear();
}

/// The JSON of a retry item in the outbox. The escaped body is kept
/// ([_bodyJson]).
String _retryItemJson(_RetryItem r) {
  final body = _bodyJson.putIfAbsent(r.id, () => jsonEncode(r.body));
  // The path is one of two constants, with nothing to escape.
  return '{"id":${jsonEncode(r.id)},"path":"${r.path}",'
      '"createdAt":${r.createdAt},"body":$body,'
      '"attempts":${r.attempts},"failures":${r.failures},'
      '"carriesReplay":${r.carriesReplay},"notBefore":0}';
}

/// The wait before retry number [attempts], a random value between half
/// and all of the exponential step.
///
/// Without the random part, all devices that lost the collector at the
/// same time retry at the same times, and each wave of retries can make
/// the collector fail again when it comes back. The lower half stays
/// fixed so that a collector that fails fast is not sent requests in a
/// loop.
int retryDelayMs(int attempts, [double Function()? random]) {
  final exp = attempts - 1 < 0 ? 0 : (attempts - 1 > 30 ? 30 : attempts - 1);
  final raw = _initialBackoffMs * (1 << exp);
  final step = raw > _maxBackoffMs ? _maxBackoffMs : raw;
  final r = (random ?? retryRandom)();
  return (step / 2 + r * (step / 2)).round();
}

bool _expired(_RetryItem item) => nowMs() - item.createdAt > _maxRetryAgeMs;

/// Why a send failed: the collector answered with an error, or could not
/// be reached.
enum _Failure { answer, unreachable }

/// Queues a body to send again. Without a [failure], the body waited for
/// a free send slot.
/// Puts [item] in the retry queue. After a failure it waits for the
/// backoff, or for [waitMs] (the `Retry-After` of the answer) when that
/// is longer.
void _addRetry(_RetryItem item, [_Failure? failure, int? waitMs]) {
  final attempts = failure == _Failure.answer
      ? item.attempts + 1
      : item.attempts;
  final failures = failure != null ? item.failures + 1 : item.failures;
  if (attempts > _maxRetryAttempts || _expired(item)) {
    _bodyJson.remove(item.id);
    incrTelemetry('retry_drops');
    _onDropped(item.carriesReplay);
    return;
  }
  final next = item.copyWith(
    attempts: attempts,
    failures: failures,
    notBefore: failure != null
        ? nowMs() + math.max(retryDelayMs(failures), waitMs ?? 0)
        : 0,
  );
  // Over the limit, the oldest bodies are dropped, as other mobile RUM
  // SDKs do.
  while (_retryBytes + next.body.length > _maxRetryBytes &&
      _retryQueue.isNotEmpty) {
    final old = _retryQueue.removeAt(0);
    _retryBytes -= old.body.length;
    _bodyJson.remove(old.id);
    incrTelemetry('retry_drops');
    _onDropped(old.carriesReplay);
  }
  // The queue is kept oldest first: replay segments must reach the server
  // in the order they were recorded. Several bodies in flight can fail in
  // any order, so a failed body goes back in its place by age.
  var at = _retryQueue.length;
  while (at > 0 && _olderFirst(_retryQueue[at - 1], next) > 0) {
    at--;
  }
  _retryQueue.insert(at, next);
  _retryBytes += next.body.length;
  _schedulePersist();
}

void _drainRetries() {
  _retryTimer?.cancel();
  _retryTimer = null;
  if (getConfig() == null || !_canSend()) return;
  while (_retryQueue.isNotEmpty && _inFlight.length < _maxInFlight) {
    final head = _retryQueue.first;
    if (_expired(head)) {
      _retryQueue.removeAt(0);
      _retryBytes -= head.body.length;
      incrTelemetry('retry_drops');
      _onDropped(head.carriesReplay);
      continue;
    }
    final wait = head.notBefore - nowMs();
    if (wait > 0) {
      _retryTimer = runLater(Duration(milliseconds: wait), () {
        _retryTimer = null;
        _drainRetries();
      });
      return;
    }
    _retryQueue.removeAt(0);
    _retryBytes -= head.body.length;
    _startSend(head);
  }
}

// --- Outbox: queued data that survives an app restart ---

void _schedulePersist() {
  if (_persistTimer != null) return;
  _persistTimer = runLater(const Duration(milliseconds: _persistDelayMs), () {
    _persistTimer = null;
    persistOutbox();
  });
}

/// Writes unsent data to disk. It runs when the app goes to the
/// background, after a failed send, and when a queue waits, so an app
/// that is ended or crashes sends the data on its next start.
///
/// Bodies in flight are written too: the app often goes to the background
/// just after a flush, and the OS can end it before the answer comes.
/// When the answer comes, [_syncOutboxAfterSend] takes them out again.
///
/// The file write runs on the I/O threads, so a large queue does not
/// block the UI isolate. Only the way to the background uses [sync],
/// because the OS can end the app as soon as it is in the background.
void persistOutbox({bool sync = false}) {
  _persistTimer?.cancel();
  _persistTimer = null;
  _queuePersistTimer?.cancel();
  _queuePersistTimer = null;
  if (_restorePending) {
    // The outbox of the last run is not read yet; a write now would
    // replace it. It is read first, and sent later.
    _restorePending = false;
    _loadOutbox();
    _scheduleRetryDrain();
    if (hasQueuedItems()) _scheduleFlush();
  }
  final held = <String, List<Payload>>{};
  _queues.forEach((key, q) {
    if (q.items.isNotEmpty) held[key] = List.of(q.items);
  });
  // Oldest first, so the trim below drops the oldest.
  final retry = [..._inFlight, ..._retryQueue]..sort(_olderFirst);
  if (retry.isEmpty && held.isEmpty) {
    _removeOutbox();
    return;
  }
  // The oldest bodies are dropped by their serialized length. JSON
  // escapes the quotes and line breaks of a body, so the raw body length
  // is short by about 10%. Bodies are taken from the newest, and the ones
  // past the limit are not serialized at all.
  final heldJson = _json(held);
  // The text is '{"retry":[' + parts joined by ',' + '],"held":' +
  // heldJson + '}'.
  var length = '{"retry":[],"held":}'.length + heldJson.length;
  if (length > _maxOutboxChars) {
    incrTelemetry('outbox_drops');
    return;
  }
  final parts = <String>[];
  final kept = <String>{};
  for (var i = retry.length - 1; i >= 0; i--) {
    final part = _retryItemJson(retry[i]);
    final add = part.length + (parts.isNotEmpty ? 1 : 0);
    if (length + add > _maxOutboxChars) {
      incrTelemetry('outbox_drops', i + 1);
      break;
    }
    length += add;
    parts.add(part);
    kept.add(retry[i].id);
  }
  _bodyJson.removeWhere((id, _) => !kept.contains(id));
  final raw = '{"retry":[${parts.reversed.join(',')}],"held":$heldJson}';
  if (sync) {
    storage.set(_outboxKey, raw);
  } else {
    storage.setAsync(_outboxKey, raw);
  }
  _outboxOnDisk = true;
  _outboxHasHeld = held.isNotEmpty;
}

/// Reads the outbox of the last run after the app shows its first frame
/// ([schedule]). Reading and parsing up to 4 MB at start delays the first
/// frame. Until then a write of the outbox reads it first
/// ([persistOutbox]). Call [restoreOutbox] at once instead when an event
/// is already queued (a crash read from native code): it must reach disk
/// now.
void deferRestoreOutbox(void Function(void Function() fn) schedule) {
  _restorePending = true;
  schedule(() {
    if (_restorePending) restoreOutbox();
  });
}

/// True when an event is queued and not sent yet.
bool hasQueuedItems() => _queues.values.any((q) => q.items.isNotEmpty);

void _scheduleRetryDrain() {
  if (_retryTimer != null || _retryQueue.isEmpty) return;
  _retryTimer = runLater(Duration(milliseconds: _flushIntervalMs()), () {
    _retryTimer = null;
    _drainRetries();
  });
}

/// Adds the outbox of the last run to the queues. False when there is
/// none.
bool _loadOutbox() {
  final box = storage.getJson(_outboxKey);
  // The file can be from another SDK version, or damaged.
  if (box is! Map<String, Object?>) return false;
  final now = nowMs();
  final retry = box['retry'];
  for (final r in retry is List<Object?> ? retry : const <Object?>[]) {
    if (r is! Map<String, Object?>) continue;
    final body = r['body'];
    if (body is! String) continue;
    final id = r['id'];
    final createdAt = r['createdAt'];
    final item = _RetryItem(
      // An outbox of an older SDK can have no id or time.
      id: id is String && id.isNotEmpty ? id : uuid(),
      path: r['path'] == tracesPath ? tracesPath : ingestPath,
      createdAt: createdAt is num && createdAt.isFinite
          ? createdAt.toInt()
          : now,
      body: body,
      attempts: 0,
      failures: 0,
      carriesReplay: r['carriesReplay'] == true,
      notBefore: 0,
      seq: _nextSeq++,
    );
    if (_expired(item)) {
      incrTelemetry('retry_drops');
      continue;
    }
    _retryQueue.add(item);
    _retryBytes += body.length;
  }
  // The outbox can be read after this run queued bodies of its own.
  _retryQueue.sort(_olderFirst);
  final held = box['held'];
  if (held is Map<String, Object?>) {
    held.forEach((key, items) {
      if (items is! List<Object?>) return;
      final q = _getQueue(key);
      for (final item in items) {
        if (item is! Map<String, Object?>) continue;
        q.items.add(item);
        q.bytes += _measure(key, item).bytes;
      }
    });
  }
  return true;
}

/// Loads the outbox written by an earlier run and queues it to send.
///
/// The file stays until the bodies have their answers
/// ([_syncOutboxAfterSend] removes it), or the app could end again before
/// they are sent, and lose them. Events queued before this (the crash
/// that ended the last run, which native code read and removed) are
/// written to it now, for the same reason.
void restoreOutbox() {
  _restorePending = false;
  if (!_loadOutbox()) {
    // Nothing to send again. A crash read from native code is queued,
    // and goes to disk now; it is sent with the next flush.
    if (hasQueuedItems()) persistOutbox();
    return;
  }
  // Writes the outbox again with all of it, or removes an empty one.
  persistOutbox();
  if (_canSend()) {
    flush();
    _drainRetries();
  } else {
    _scheduleFlush();
  }
}

/// Drops everything queued, held and on disk (consent withdrawn).
void clearAll() {
  for (final q in _queues.values) {
    q.items.clear();
    q.upsertIndex.clear();
    q.bytes = 0;
  }
  _retryQueue = [];
  _retryBytes = 0;
  // Bodies in flight are forgotten; their answers are ignored
  // (_sendBody).
  _inFlight.clear();
  _notifyIfSettled();
  _bodyJson.clear();
  _generation++;
  _retryTimer?.cancel();
  _retryTimer = null;
  _queuePersistTimer?.cancel();
  _queuePersistTimer = null;
  // The outbox of the last run is deleted unread.
  _restorePending = false;
  _removeOutbox();
}

/// Starts sending again after consent changes to granted.
void resume() {
  flush();
  _drainRetries();
}

/// Test hook.
void resetTransport() {
  for (final t in [
    _retryTimer,
    _flushTimer,
    _persistTimer,
    _queuePersistTimer,
  ]) {
    t?.cancel();
  }
  _retryTimer = _flushTimer = _persistTimer = _queuePersistTimer = null;
  _queues.clear();
  _retryQueue = [];
  _retryBytes = 0;
  _outboxOnDisk = _outboxHasHeld = false;
  _restorePending = false;
  _inFlight.clear();
  _notifyIfSettled();
  _bodyJson.clear();
  _generation++;
  _canSend = () => true;
  _replayDropHandler = null;
  _authWarned = false;
  _redirectWarned = false;
  _rateLimitedUntil.clear();
  _poster = _httpPost;
  _isolateCompressBytes = 64 * 1024;
  retryRandom = randomUnit;
}

/// Test hook: the items per queue, the bodies to retry and in flight.
({Map<String, int> queues, int retries, int inFlight}) pendingCounts() => (
  queues: {for (final e in _queues.entries) e.key: e.value.items.length},
  retries: _retryQueue.length,
  inFlight: _inFlight.length,
);
