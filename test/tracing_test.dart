import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';
import 'package:oodle_rum_flutter/src/core/ids.dart';
import 'package:oodle_rum_flutter/src/core/otlp.dart';
import 'package:oodle_rum_flutter/src/core/tracing.dart';
import 'package:oodle_rum_flutter/src/core/transport.dart';
import 'package:oodle_rum_flutter/src/events/resources.dart';
import 'package:oodle_rum_flutter/src/events/spans.dart';

import 'support/rum_harness.dart';

const ids = TraceIds(
  traceId: '0123456789abcdef00000000000000ff',
  spanId: '00000000000000aa',
  sampled: true,
);

void main() {
  group('tracingHeaders', () {
    test('builds W3C traceparent', () {
      expect(tracingHeaders(ids, [Propagator.tracecontext]), {
        'traceparent':
            '00-0123456789abcdef00000000000000ff-00000000000000aa-01',
      });
      const unsampled = TraceIds(
        traceId: '0123456789abcdef00000000000000ff',
        spanId: '00000000000000aa',
        sampled: false,
      );
      expect(
        tracingHeaders(unsampled, [Propagator.tracecontext])['traceparent'],
        endsWith('-00'),
      );
    });

    test('builds b3 forms', () {
      final h = tracingHeaders(ids, [Propagator.b3, Propagator.b3multi]);
      expect(h['b3'], '0123456789abcdef00000000000000ff-00000000000000aa-1');
      expect(h['x-b3-traceid'], ids.traceId);
      expect(h['x-b3-spanid'], ids.spanId);
      expect(h['x-b3-sampled'], '1');
    });

    test('builds datadog headers with decimal low bits', () {
      final h = tracingHeaders(ids, [Propagator.datadog]);
      expect(h['x-datadog-trace-id'], '255');
      expect(h['x-datadog-parent-id'], '170');
      expect(h['x-datadog-tags'], '_dd.p.tid=0123456789abcdef');
      expect(h['x-datadog-origin'], 'rum');
      expect(h['x-datadog-sampling-priority'], '1');
    });

    test('makes non-zero ids of the right length', () {
      for (var i = 0; i < 50; i++) {
        expect(hexId(16), matches(RegExp(r'^[0-9a-f]{32}$')));
        expect(hexId(8), matches(RegExp(r'^[0-9a-f]{16}$')));
      }
    });

    test('samples by the rate', () {
      expect(newTraceIds(100).sampled, isTrue);
      expect(newTraceIds(0).sampled, isFalse);
    });
  });

  group('parseTraceparent', () {
    test('reads a valid header', () {
      final p = parseTraceparent(
        '00-0123456789ABCDEF00000000000000FF-00000000000000AA-01',
      )!;
      expect(p.traceId, '0123456789abcdef00000000000000ff');
      expect(p.spanId, '00000000000000aa');
      expect(p.sampled, isTrue);
      expect(
        parseTraceparent(
          '00-0123456789abcdef00000000000000ff-00000000000000aa-00',
        )!.sampled,
        isFalse,
      );
    });

    test('rejects zero ids and other forms', () {
      expect(parseTraceparent('00-${'0' * 32}-00000000000000aa-01'), isNull);
      expect(parseTraceparent('00-${'1' * 32}-${'0' * 16}-01'), isNull);
      expect(parseTraceparent('01-${'1' * 32}-${'1' * 16}-01'), isNull);
      expect(parseTraceparent('garbage'), isNull);
    });

    test('stripQuery removes the query and the fragment', () {
      expect(stripQuery('https://a.b/c?d=1#e'), 'https://a.b/c');
      expect(stripQuery('https://a.b/c#e'), 'https://a.b/c');
      expect(stripQuery('https://a.b/c'), 'https://a.b/c');
    });
  });

  group('OTLP body', () {
    test('groups spans by resource, with the scope name', () {
      final body =
          jsonDecode(
                buildTraceBody(
                  [
                    {
                      queuedSpanResourceKey: {'service.name': 'a'},
                      queuedSpanKey: {'spanId': '1'},
                    },
                    {
                      queuedSpanResourceKey: {'service.name': 'b'},
                      queuedSpanKey: {'spanId': '2'},
                    },
                    {
                      queuedSpanResourceKey: {'service.name': 'a'},
                      queuedSpanKey: {'spanId': '3'},
                    },
                    {'not': 'a span'},
                  ],
                  name: 'oodle_rum_flutter',
                  version: '0.1.0',
                ),
              )
              as Map<String, Object?>;
      final rs = body['resourceSpans']! as List<Object?>;
      expect(rs, hasLength(2));
      final first = rs.first! as Map<String, Object?>;
      final scope =
          (first['scopeSpans']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(scope['scope'], {'name': 'oodle_rum_flutter', 'version': '0.1.0'});
      expect(scope['spans'], [
        {'spanId': '1'},
        {'spanId': '3'},
      ]);
    });

    test('writes integers and times as OTLP/JSON strings', () {
      expect(otlpAttributes({'a': 'x', 'b': 3, 'c': null, 'd': ''}), [
        {
          'key': 'a',
          'value': {'stringValue': 'x'},
        },
        {
          'key': 'b',
          'value': {'intValue': '3'},
        },
      ]);
      expect(unixNano(1500), '1500000000');
      expect(unixNano(-1), '0000000');
    });
  });

  group('client spans', () {
    test('urlParts reads the parts of a URL', () {
      final p = urlParts('https://user:pw@API.example.com:8443/v1/x?q=1#f')!;
      expect(p.scheme, 'https');
      expect(p.host, 'api.example.com');
      expect(p.port, 8443);
      expect(p.explicitPort, isTrue);
      expect(p.path, '/v1/x');
      final d = urlParts('http://h')!;
      expect(d.port, 80);
      expect(d.explicitPort, isFalse);
      expect(d.path, '/');
      expect(urlParts('not a url'), isNull);
    });

    test(
      'a span has the request ids, no query string, and the error',
      () async {
        final h = await startRum();
        addTearDown(h.dispose);
        recordClientSpan(
          const ClientRequest(
            traceId: '0123456789abcdef00000000000000ff',
            spanId: '00000000000000aa',
            method: 'GET',
            url: 'https://api.example.com/v1/orders?token=secret',
            status: 503,
            durationMs: 120,
            aborted: false,
          ),
        );
        await h.settle();
        final traces = h.collector.accepted.where(
          (s) => s.url.endsWith(tracesPath),
        );
        expect(traces, hasLength(1));
        final body = jsonDecode(traces.single.text) as Map<String, Object?>;
        final rs =
            (body['resourceSpans']! as List<Object?>).single!
                as Map<String, Object?>;
        final resource = jsonEncode(rs['resource']);
        expect(resource, contains('fieldwork'));
        expect(resource, contains(telemetrySdkName));
        final scope =
            (rs['scopeSpans']! as List<Object?>).single!
                as Map<String, Object?>;
        expect(
          (scope['scope']! as Map<String, Object?>)['name'],
          telemetrySdkName,
        );
        final span =
            (scope['spans']! as List<Object?>).single! as Map<String, Object?>;
        expect(span['traceId'], '0123456789abcdef00000000000000ff');
        expect(span['spanId'], '00000000000000aa');
        expect(span['kind'], 3);
        expect(span['status'], {'code': 2});
        final attrs = jsonEncode(span['attributes']);
        expect(attrs, contains('https://api.example.com/v1/orders'));
        expect(attrs, isNot(contains('secret')));
        expect(attrs, contains('"error.type","value":{"stringValue":"503"}'));
      },
    );

    test('no span when the app turns client spans off', () async {
      final h = await startRum(
        config: const OodleRumConfig(
          instanceId: 'inst',
          apiKey: 'key',
          endpoint: 'https://inst.collector.oodle.ai',
          service: 'fieldwork',
          sendClientSpans: false,
          trackErrors: false,
          trackResources: false,
          trackConsole: false,
          sessionReplay: SessionReplayConfig.disabled,
        ),
      );
      addTearDown(h.dispose);
      recordClientSpan(
        const ClientRequest(
          traceId: '0123456789abcdef00000000000000ff',
          spanId: '00000000000000aa',
          method: 'GET',
          url: 'https://api.example.com/',
          status: 200,
          durationMs: 1,
          aborted: false,
        ),
      );
      await h.settle();
      expect(
        h.collector.accepted.where((s) => s.url.endsWith(tracesPath)),
        isEmpty,
      );
    });
  });
}
