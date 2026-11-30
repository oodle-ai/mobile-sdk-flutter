import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/internal.dart';
import 'package:oodle_rum_flutter/src/core/transport.dart';
import 'package:oodle_rum_flutter/src/events/resources.dart';
import 'package:oodle_rum_flutter/src/events/views.dart' as views;

import 'support/rum_harness.dart';

OodleRumConfig configWith({
  String endpoint = 'https://inst.collector.oodle.ai',
  List<Object> allowedTracingUrls = const [],
}) => OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: endpoint,
  service: 'fieldwork',
  trackErrors: false,
  trackResources: false,
  trackConsole: false,
  allowedTracingUrls: allowedTracingUrls,
  sessionReplay: SessionReplayConfig.disabled,
);

/// A local server that answers each request with the headers it got.
class _Server {
  late HttpServer server;
  final List<HttpHeaders> seen = [];

  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      seen.add(req.headers);
      await req.drain<void>();
      final res = req.response;
      if (req.uri.path == '/chunked') {
        res.headers.chunkedTransferEncoding = true;
        res.write('a' * 3000);
      } else if (req.uri.path == '/missing') {
        res.statusCode = 404;
        res.write('nope');
      } else {
        res.headers.contentType = ContentType.json;
        res.write('{"orders":[1,2,3]}');
      }
      await res.close();
    });
  }

  Future<void> stop() => server.close(force: true);
}

class _PreviousOverrides extends HttpOverrides {
  int made = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    made++;
    return super.createHttpClient(context);
  }
}

/// Overrides that make their client with `HttpClient()`, as some
/// libraries do, which comes back to the SDK's overrides.
class _NestedOverrides extends HttpOverrides {
  int made = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    made++;
    return HttpClient(context: context);
  }
}

Future<String> get(String url, {Map<String, String> headers = const {}}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    headers.forEach(req.headers.set);
    final res = await req.close();
    return await res.transform(utf8.decoder).join();
  } finally {
    client.close();
  }
}

void main() {
  late RumHarness h;
  late _Server server;

  Future<void> start([OodleRumConfig? config]) async {
    h = await startRum(config: config ?? configWith());
    // The test binding sets overrides that answer every request with 400.
    HttpOverrides.global = null;
    installResourceTracking();
    // A request is no activity: it needs an open session.
    views.startView('home');
  }

  setUp(() async {
    server = _Server();
    await server.start();
  });

  tearDown(() async {
    uninstallResourceTracking();
    HttpOverrides.global = null;
    await server.stop();
    await h.dispose();
  });

  test('records a request with its query, status, size and type', () async {
    await start();
    final body = await get('${server.base}/orders?page=2');
    expect(body, '{"orders":[1,2,3]}');
    await h.settle();
    final r = h.events('resource').single;
    expect(r['url_full'], '${server.base}/orders?page=2');
    expect(r['http_request_method'], 'GET');
    expect(r['http_response_status_code'], 200);
    expect(r['http_response_body_size'], 18);
    expect(r['resource_type'], 'xhr');
    expect(r['resource_duration_ms'], isA<int>());
    expect(r.containsKey('trace_id'), isFalse);
    expect(server.seen.single['traceparent'], isNull);
  });

  test('counts the bytes of a body without a length', () async {
    await start();
    final body = await get('${server.base}/chunked');
    expect(body.length, 3000);
    await h.settle();
    expect(h.events('resource').single['http_response_body_size'], 3000);
  });

  test('an error status is a resource, not a network error', () async {
    await start();
    await get('${server.base}/missing');
    await h.settle();
    expect(h.events('resource').single['http_response_status_code'], 404);
    expect(h.events('error'), isEmpty);
  });

  test(
    'adds trace headers to an allowed host, and sends a client span',
    () async {
      await start(configWith(allowedTracingUrls: ['127.0.0.1']));
      await get('${server.base}/orders');
      final parent = parseTraceparent(
        server.seen.single['traceparent']!.first,
      )!;
      expect(parent.sampled, isTrue);
      await h.settle();
      final r = h.events('resource').single;
      expect(r['trace_id'], parent.traceId);
      expect(r['span_id'], parent.spanId);
      final traces = h.collector.accepted
          .where((s) => s.url.endsWith(tracesPath))
          .toList();
      expect(traces, hasLength(1));
      expect(traces.single.text, contains(parent.spanId));
    },
  );

  test('keeps the traceparent of the app, and sends no span for it', () async {
    await start(configWith(allowedTracingUrls: ['127.0.0.1']));
    const tp = '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01';
    await get('${server.base}/orders', headers: {'traceparent': tp});
    expect(server.seen.single['traceparent'], [tp]);
    await h.settle();
    final r = h.events('resource').single;
    expect(r['trace_id'], '0123456789abcdef0123456789abcdef');
    expect(
      h.collector.accepted.where((s) => s.url.endsWith(tracesPath)),
      isEmpty,
    );
  });

  test('removes the internal header and does not record the request', () async {
    await start();
    await get('${server.base}/orders', headers: {internalRequestHeader: '1'});
    expect(server.seen.single[internalRequestHeader], isNull);
    await h.settle();
    expect(h.events('resource'), isEmpty);
  });

  test('does not record a request to the collector', () async {
    await start(configWith(endpoint: server.base));
    await get('${server.base}/orders');
    await h.settle();
    expect(h.events('resource'), isEmpty);
  });

  test('a refused connection is a network error, and the app gets its '
      'exception', () async {
    await start();
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    await expectLater(
      get('http://127.0.0.1:$port/x?token=1'),
      throwsA(isA<SocketException>()),
    );
    await h.settle();
    final r = h.events('resource').single;
    expect(r['http_response_status_code'], 0);
    final e = h.events('error').single;
    expect(e['exception_type'], 'NetworkError');
    expect(e['error_source'], 'network');
    expect(
      e['exception_message'],
      'GET http://127.0.0.1:$port/x failed: network error',
    );
    expect(e['url_full'], 'http://127.0.0.1:$port/x?token=1');
  });

  test('a body that the app stops reading is no network error', () async {
    await start();
    final client = HttpClient();
    final req = await client.getUrl(Uri.parse('${server.base}/chunked'));
    final res = await req.close();
    final sub = res.listen((_) {});
    await sub.cancel();
    client.close(force: true);
    await h.settle();
    expect(h.events('resource').single['http_response_status_code'], 200);
    expect(h.events('error'), isEmpty);
  });

  test('a second listen on a body throws to the app', () async {
    await start();
    final client = HttpClient();
    final req = await client.getUrl(Uri.parse('${server.base}/orders'));
    final res = await req.close();
    final done = res.drain<void>();
    expect(() => res.listen((_) {}), throwsStateError);
    await done;
    client.close();
    await h.settle();
    expect(h.events('resource'), hasLength(1));
  });

  test('records a request once when the previous overrides call '
      'HttpClient()', () async {
    h = await startRum(config: configWith());
    final previous = _NestedOverrides();
    HttpOverrides.global = previous;
    installResourceTracking();
    views.startView('home');
    expect(await get('${server.base}/orders'), '{"orders":[1,2,3]}');
    expect(previous.made, 1);
    await h.settle();
    expect(h.events('resource'), hasLength(1));
  });

  test(
    'wraps the client of the previous overrides, and puts them back',
    () async {
      h = await startRum(config: configWith());
      final previous = _PreviousOverrides();
      HttpOverrides.global = previous;
      installResourceTracking();
      views.startView('home');
      await get('${server.base}/orders');
      expect(previous.made, 1);
      uninstallResourceTracking();
      expect(HttpOverrides.current, same(previous));
      await get('${server.base}/orders');
      expect(previous.made, 2);
      await h.settle();
      expect(h.events('resource'), hasLength(1));
    },
  );
}
