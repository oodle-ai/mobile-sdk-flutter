/// Records the HTTP requests that the app makes with `dart:io`.
///
/// `package:http` (IOClient) and dio's default adapter make their
/// requests with a `dart:io` [HttpClient], and every `HttpClient()` is
/// made by [HttpOverrides.current]. The SDK sets [HttpOverrides.global]
/// to an override that wraps the client that the previous override (or
/// the default) makes, so one hook sees all of them.
///
/// In each wrapper the SDK's work runs in `guard`, and the app's call
/// runs outside it: a failure in the SDK leaves the request, its result
/// and its exception as they were.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/config.dart';
import '../core/guard.dart';
import '../core/internal.dart';
import '../core/tracing.dart';
import 'emit.dart';
import 'spans.dart';

/// The resource type of a request. The `dart:io` client is the app's API
/// for data requests, as XMLHttpRequest is in React Native. The collector
/// and the replay network panel know `xhr`, and the requests of both
/// mobile SDKs then group as one type.
const String resourceTypeHttp = 'xhr';

class Trace {
  const Trace({
    required this.traceId,
    required this.spanId,
    required this.client,
  });

  final String traceId;
  final String spanId;

  /// True when this SDK, or the reference SDK, started the trace: the
  /// request then gets a client span (`recordClientSpan`). A traceparent
  /// that the app set comes from its own tracer, which sends that span.
  final bool client;
}

const Trace noTrace = Trace(traceId: '', spanId: '', client: false);

/// The header and value that a RUM SDK's Datadog propagator adds to a
/// request that it traces.
const String _originHeader = 'x-datadog-origin';
const String _originRum = 'rum';

final RegExp _traceparentRe = RegExp(
  r'^00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})$',
  caseSensitive: false,
);
final RegExp _zeros = RegExp(r'^0+$');

/// The trace of a W3C `traceparent` header (version 00), or null.
({String traceId, String spanId, bool sampled})? parseTraceparent(
  String value,
) {
  final m = _traceparentRe.firstMatch(value.trim());
  if (m == null) return null;
  final traceId = m.group(1)!;
  final spanId = m.group(2)!;
  if (_zeros.hasMatch(traceId) || _zeros.hasMatch(spanId)) return null;
  return (
    traceId: traceId.toLowerCase(),
    spanId: spanId.toLowerCase(),
    sampled: (int.parse(m.group(3)!, radix: 16) & 1) == 1,
  );
}

/// The URL without query string or fragment.
String stripQuery(String url) {
  final cut = url.indexOf(RegExp(r'[?#]'));
  return cut >= 0 ? url.substring(0, cut) : url;
}

bool _isCollectorUrl(String url) {
  final endpoint = getConfig()?.endpoint;
  return endpoint != null && endpoint.isNotEmpty && url.startsWith(endpoint);
}

String? _header(HttpHeaders headers, String name) {
  final values = headers[name];
  return values == null || values.isEmpty ? null : values.first;
}

/// Adds the trace headers of a request to a host in `allowedTracingUrls`,
/// or reads the trace of a traceparent that the app or another tracing
/// SDK already set; that header is kept, so RUM links to the same backend
/// trace. Gives the trace that the resource records.
Trace traceRequest(
  String url,
  String? Function(String name) getHeader,
  void Function(String name, String value) setHeader,
) {
  final config = getConfig();
  final existing = getHeader('traceparent');
  if (existing != null) {
    final parent = parseTraceparent(existing);
    if (parent == null || !parent.sampled) return noTrace;
    // The reference SDK's HTTP tracking can wrap the client that Oodle
    // makes, so its trace headers are already on the request. Its RUM
    // origin header tells them from the app's own tracer: the reference
    // SDK sends its client span to its own backend, so Oodle sends one
    // with the same ids. A traceparent that the app set gets no span.
    return Trace(
      traceId: parent.traceId,
      spanId: parent.spanId,
      client: getHeader(_originHeader) == _originRum,
    );
  }
  if (config == null) return noTrace;
  ResolvedTracingUrl? rule;
  for (final r in config.tracingUrls) {
    if (r.test(url)) {
      rule = r;
      break;
    }
  }
  if (rule == null) return noTrace;
  final ids = newTraceIds(config.traceSampleRate);
  tracingHeaders(ids, rule.propagators).forEach((k, v) {
    if (getHeader(k) == null) setHeader(k, v);
  });
  return ids.sampled
      ? Trace(traceId: ids.traceId, spanId: ids.spanId, client: true)
      : noTrace;
}

void emitResource({
  required String method,
  required String url,
  required int status,
  required int durationMs,
  required int size,
  required Trace trace,
  String type = resourceTypeHttp,
  bool aborted = false,
}) {
  final data = <String, Object?>{
    'event_type': 'resource',
    // The URL as the app requested it, with its query string, as in
    // other mobile RUM SDKs. An app removes tokens from it in beforeSend.
    'url_full': url,
    'http_request_method': method,
    'http_response_status_code': status,
    'resource_duration_ms': durationMs,
    'http_response_body_size': size,
    'resource_type': type,
  };
  if (trace.traceId.isNotEmpty) {
    data['trace_id'] = trace.traceId;
    data['span_id'] = trace.spanId;
  }
  // A request is not user activity: an app that polls would keep its
  // session open, or start a new one, with nobody using it.
  emit(data, activity: false);
  if (trace.client) {
    recordClientSpan(
      ClientRequest(
        traceId: trace.traceId,
        spanId: trace.spanId,
        method: method,
        url: url,
        status: status,
        durationMs: durationMs,
        aborted: aborted,
      ),
    );
  }
  // A request that the app cancelled did not fail: it is not a network
  // error.
  if (status == 0 && !aborted) {
    emit({
      'event_type': 'error',
      // The message has no query string, so that the errors of one
      // endpoint group together. The full URL is in url_full.
      'exception_message': '$method ${stripQuery(url)} failed: network error',
      'exception_type': 'NetworkError',
      'exception_stacktrace': '',
      'error_source': 'network',
      'error_is_crash': 0,
      'url_full': url,
      'http_request_method': method,
    }, activity: false);
  }
}

// --- The HttpOverrides hook ---

_OodleHttpOverrides? _installed;

/// Wraps the HTTP clients that the app makes from now on. A client made
/// before this call is not recorded, so init runs before the app makes
/// its clients.
void installResourceTracking() {
  if (_installed != null) return;
  final o = _OodleHttpOverrides(HttpOverrides.current);
  _installed = o;
  HttpOverrides.global = o;
}

/// Puts the previous overrides back. When the app set other overrides
/// after the SDK, they stay, and the SDK's override in their chain only
/// passes calls on.
void uninstallResourceTracking() {
  final o = _installed;
  if (o == null) return;
  _installed = null;
  o.active = false;
  if (identical(HttpOverrides.current, o)) HttpOverrides.global = o.previous;
}

class _OodleHttpOverrides extends HttpOverrides {
  _OodleHttpOverrides(this.previous);

  final HttpOverrides? previous;
  bool active = true;

  /// True while the previous overrides make a client. An override that
  /// calls `HttpClient()` itself comes back here, and gets the default
  /// client then, not an endless loop.
  bool _making = false;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final HttpClient inner;
    final prev = previous;
    if (_making) {
      // An earlier override calls `HttpClient()` while it makes its own
      // client, and wraps the one that it gets. That client must be the
      // plain one: wrapped here too, each request would be recorded twice.
      return super.createHttpClient(context);
    }
    if (prev == null) {
      inner = super.createHttpClient(context);
    } else {
      _making = true;
      try {
        // unguarded: the previous overrides are the app's code, and their
        // exception is the app's.
        inner = prev.createHttpClient(context);
      } finally {
        _making = false;
      }
    }
    if (!active) return inner;
    return guard<HttpClient>(() => _TrackedHttpClient(inner), inner);
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    final prev = previous;
    // unguarded: the app's own overrides, or the default.
    if (prev != null) return prev.findProxyFromEnvironment(url, environment);
    return super.findProxyFromEnvironment(url, environment);
  }
}

/// One request: what the SDK records about it.
class _Record {
  _Record(this.method, this.url, {required this.tracked})
    : _clock = Stopwatch()..start();

  final String method;
  String url;

  /// False for the SDK's own uploads and requests to the collector.
  bool tracked;
  final Stopwatch _clock;
  Trace trace = noTrace;
  int status = 0;
  bool aborted = false;
  bool _done = false;

  void finish({required int status, required int size}) {
    if (_done) return;
    _done = true;
    if (!tracked || getConfig() == null) return;
    emitResource(
      method: method,
      url: url,
      status: status,
      durationMs: _clock.elapsedMilliseconds,
      size: size,
      trace: trace,
      aborted: aborted,
    );
  }
}

_Record _newRecord(String method, String url) {
  final config = getConfig();
  return _Record(
    method.toUpperCase(),
    url,
    tracked: config != null && !_isCollectorUrl(url),
  );
}

class _TrackedHttpClient implements HttpClient {
  _TrackedHttpClient(this._inner);

  final HttpClient _inner;

  Future<HttpClientRequest> _track(
    String method,
    String Function() urlOf,
    Future<HttpClientRequest> Function() call,
  ) {
    final record = guard<_Record?>(() => _newRecord(method, urlOf()), null);
    if (record == null) return call();
    // unguarded: the app's call. Its result and its exception reach the
    // app unchanged.
    return call().then(
      (request) => guard<HttpClientRequest>(() {
        record.url = request.uri.toString();
        return _TrackedRequest(request, record);
      }, request),
      onError: (Object e, StackTrace st) {
        // No connection: the request got no answer.
        guardVoid(() => record.finish(status: 0, size: 0));
        Error.throwWithStackTrace(e, st);
      },
    );
  }

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) => _track(
    method,
    () => 'http://$host:$port$path',
    () => _inner.open(method, host, port, path),
  );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _track(method, url.toString, () => _inner.openUrl(method, url));

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('get', host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('get', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      open('post', host, port, path);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('post', url);

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      open('put', host, port, path);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('put', url);

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      open('delete', host, port, path);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('delete', url);

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      open('patch', host, port, path);

  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('patch', url);

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      open('head', host, port, path);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('head', url);

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) => _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => _inner.badCertificateCallback = callback;

  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void close({bool force = false}) => _inner.close(force: force);

  /// A member that a later Dart version adds to [HttpClient] must not stop
  /// the app from building: it is forwarded here, and fails only when it
  /// is called.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrackedRequest implements HttpClientRequest {
  _TrackedRequest(this._inner, this._record);

  final HttpClientRequest _inner;
  final _Record _record;
  bool _sent = false;
  HttpClientResponse? _response;
  _TrackedResponse? _wrapped;

  /// The headers go out with the first byte of the body, or at close. The
  /// app sets its headers before that, so the SDK reads and adds them
  /// here.
  void _beforeSend() {
    if (_sent) return;
    _sent = true;
    guardVoid(() {
      final headers = _inner.headers;
      if (headers[internalRequestHeader] != null) {
        headers.removeAll(internalRequestHeader);
        _record.tracked = false;
        return;
      }
      if (!_record.tracked) return;
      _record.trace = traceRequest(
        _record.url,
        (name) => _header(headers, name),
        (name, value) => headers.set(name, value),
      );
    });
  }

  HttpClientResponse _wrap(HttpClientResponse response) {
    if (!_record.tracked) return response;
    final w = _wrapped;
    if (w != null && identical(_response, response)) return w;
    _record.status = response.statusCode;
    _response = response;
    return _wrapped = _TrackedResponse(response, _record);
  }

  Future<HttpClientResponse> _track(Future<HttpClientResponse> pending) {
    // unguarded: the app's future. Its value and its error reach the app
    // unchanged.
    return pending.then(
      (response) => guard<HttpClientResponse>(() => _wrap(response), response),
      onError: (Object e, StackTrace st) {
        guardVoid(() => _record.finish(status: 0, size: 0));
        Error.throwWithStackTrace(e, st);
      },
    );
  }

  @override
  Future<HttpClientResponse> close() {
    _beforeSend();
    return _track(_inner.close());
  }

  @override
  Future<HttpClientResponse> get done => _track(_inner.done);

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    guardVoid(() => _record.aborted = true);
    _inner.abort(exception, stackTrace);
    // The app cancelled the request: it ends here, also when the app does
    // not wait for its future.
    guardVoid(() => _record.finish(status: _record.status, size: 0));
  }

  @override
  void add(List<int> data) {
    _beforeSend();
    _inner.add(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _beforeSend();
    _inner.addError(error, stackTrace);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    _beforeSend();
    return _inner.addStream(stream);
  }

  @override
  Future<void> flush() {
    _beforeSend();
    return _inner.flush();
  }

  @override
  void write(Object? object) {
    _beforeSend();
    _inner.write(object);
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    _beforeSend();
    _inner.writeAll(objects, separator);
  }

  @override
  void writeCharCode(int charCode) {
    _beforeSend();
    _inner.writeCharCode(charCode);
  }

  @override
  void writeln([Object? object = '']) {
    _beforeSend();
    _inner.writeln(object);
  }

  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;

  @override
  bool get bufferOutput => _inner.bufferOutput;
  @override
  set bufferOutput(bool value) => _inner.bufferOutput = value;

  @override
  int get contentLength => _inner.contentLength;
  @override
  set contentLength(int value) => _inner.contentLength = value;

  @override
  bool get followRedirects => _inner.followRedirects;
  @override
  set followRedirects(bool value) => _inner.followRedirects = value;

  @override
  int get maxRedirects => _inner.maxRedirects;
  @override
  set maxRedirects(int value) => _inner.maxRedirects = value;

  @override
  bool get persistentConnection => _inner.persistentConnection;
  @override
  set persistentConnection(bool value) => _inner.persistentConnection = value;

  @override
  String get method => _inner.method;

  @override
  Uri get uri => _inner.uri;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  List<Cookie> get cookies => _inner.cookies;

  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;

  /// See [_TrackedHttpClient.noSuchMethod].
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The response, with a body stream that counts its bytes and records the
/// request when the body ends, fails or is cancelled.
class _TrackedResponse extends Stream<List<int>> implements HttpClientResponse {
  _TrackedResponse(this._inner, this._record);

  final HttpClientResponse _inner;
  final _Record _record;
  int _bytes = 0;

  /// The body stream can be listened to once. A second listen goes to the
  /// response itself, so the app gets its StateError as without the SDK.
  bool _listened = false;

  int _size() => _inner.contentLength > 0 ? _inner.contentLength : _bytes;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (_listened) {
      // unguarded: the app's second listen. Its StateError reaches the app.
      return _inner.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
    }
    _listened = true;
    // A synchronous controller passes each event, pause and resume on at
    // once, so the app reads the body as without the SDK. The
    // subscription is a normal one: `asFuture` and handlers that the app
    // sets later work as usual.
    late StreamSubscription<List<int>> source;
    final controller = StreamController<List<int>>(sync: true);
    controller
      ..onListen = () {
        source = _inner.listen(
          (chunk) {
            guardVoid(() => _bytes += chunk.length);
            controller.add(chunk);
          },
          onError: (Object e, StackTrace st) {
            // The body failed: the request got no full answer.
            guardVoid(() => _record.finish(status: 0, size: _size()));
            controller.addError(e, st);
          },
          onDone: () {
            guardVoid(
              () => _record.finish(status: _inner.statusCode, size: _size()),
            );
            guardFuture(controller.close());
          },
        );
      }
      ..onPause = () {
        source.pause();
      }
      ..onResume = () {
        source.resume();
      }
      ..onCancel = () {
        // The app stopped reading. It got an answer, so this is not a
        // network error.
        guardVoid(
          () => _record.finish(status: _inner.statusCode, size: _size()),
        );
        return source.cancel();
      };
    return controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  int get statusCode => _inner.statusCode;

  @override
  String get reasonPhrase => _inner.reasonPhrase;

  @override
  int get contentLength => _inner.contentLength;

  @override
  HttpClientResponseCompressionState get compressionState =>
      _inner.compressionState;

  @override
  bool get persistentConnection => _inner.persistentConnection;

  @override
  bool get isRedirect => _inner.isRedirect;

  @override
  List<RedirectInfo> get redirects => _inner.redirects;

  @override
  Future<HttpClientResponse> redirect([
    String? method,
    Uri? url,
    bool? followLoops,
  ]) => _inner.redirect(method, url, followLoops);

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  Future<Socket> detachSocket() {
    guardVoid(() => _record.finish(status: _inner.statusCode, size: _size()));
    return _inner.detachSocket();
  }

  @override
  List<Cookie> get cookies => _inner.cookies;

  @override
  X509Certificate? get certificate => _inner.certificate;

  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;

  /// See [_TrackedHttpClient.noSuchMethod].
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Test hook.
void resetResources() {
  uninstallResourceTracking();
}
