import 'package:flutter_test/flutter_test.dart';
import 'package:oodle_rum_flutter/src/core/config.dart';

const OodleRumConfig base = OodleRumConfig(
  instanceId: 'inst',
  apiKey: 'key',
  endpoint: 'https://x.collector.oodle.ai/',
  service: 'app',
);

ResolvedConfig resolveOn(String os, OodleRumConfig c) {
  final saved = platformOS;
  platformOS = () => os;
  try {
    return resolveConfig(c).config!;
  } finally {
    platformOS = saved;
  }
}

OodleRumConfig withField(String key, String value) => OodleRumConfig(
  instanceId: key == 'instanceId' ? value : base.instanceId,
  apiKey: key == 'apiKey' ? value : base.apiKey,
  endpoint: key == 'endpoint' ? value : base.endpoint,
  service: key == 'service' ? value : base.service,
);

void main() {
  group('resolveConfig', () {
    test('applies defaults', () {
      final config = resolveOn('android', base);
      expect(config.endpoint, 'https://x.collector.oodle.ai');
      expect(config.trackingConsent, TrackingConsent.granted);
      expect(config.replay.enabled, isTrue);
      expect(config.replay.sampleRate, 10);
      expect(config.replay.textAndInputPrivacy, TextAndInputPrivacy.maskAll);
      expect(config.replay.touchPrivacy, TouchPrivacy.show);
      expect(config.replay.startRecordingImmediately, isTrue);
      expect(config.anrThresholdMs, 5000);
      expect(resolveOn('ios', base).anrThresholdMs, 2000);
      expect(config.longTaskThresholdMs, 200);
      expect(config.flushIntervalMs, defaultFlushIntervalMs);
    });

    test('requires the four identity fields', () {
      for (final key in ['instanceId', 'apiKey', 'endpoint', 'service']) {
        expect(resolveConfig(withField(key, ' ')).error, contains(key));
      }
    });

    test('clamps rates and stringifies tags', () {
      final config = resolveOn(
        'android',
        const OodleRumConfig(
          instanceId: 'inst',
          apiKey: 'key',
          endpoint: 'https://x.collector.oodle.ai',
          service: 'app',
          sessionSampleRate: 250,
          sessionReplay: SessionReplayConfig(sampleRate: -3),
          tags: {'a': 1, 'b': true},
          longTaskThresholdMs: 10,
          anrThresholdMs: 999999,
          flushIntervalMs: 10,
        ),
      );
      expect(config.sessionSampleRate, 100);
      expect(config.replay.sampleRate, 0);
      expect(config.tags, {'a': '1', 'b': 'true'});
      expect(config.longTaskThresholdMs, 50);
      expect(config.anrThresholdMs, 60000);
      expect(config.flushIntervalMs, defaultFlushIntervalMs);
    });

    test('turns replay off', () {
      final config = resolveOn(
        'android',
        const OodleRumConfig(
          instanceId: 'inst',
          apiKey: 'key',
          endpoint: 'https://x.collector.oodle.ai',
          service: 'app',
          sessionReplay: SessionReplayConfig.disabled,
        ),
      );
      expect(config.replay.enabled, isFalse);
    });
  });

  group('checkEndpoint', () {
    test('accepts https and private http', () {
      expect(checkEndpoint('https://a.oodle.ai'), isNull);
      expect(checkEndpoint('http://10.0.2.2:4318'), isNull);
      // A collector on a laptop in the same private network as a phone.
      expect(checkEndpoint('http://192.168.0.10:4318'), isNull);
      expect(checkEndpoint('http://localhost:4318'), isNull);
    });

    test('rejects public http and values that are not URLs', () {
      expect(checkEndpoint('http://a.oodle.ai'), contains('https'));
      expect(checkEndpoint('a.oodle.ai'), contains('http'));
    });
  });

  group('tracing URL matchers', () {
    test('matches a host and its subdomains', () {
      final t = toUrlTest('api.example.com')!;
      expect(t('https://api.example.com/v1'), isTrue);
      expect(t('https://eu.api.example.com/v1'), isTrue);
      expect(t('https://notapi.example.com/v1'), isFalse);
      expect(t('https://example.com/v1'), isFalse);
    });

    test('matches URL prefixes, regexes and functions', () {
      expect(
        toUrlTest('https://api.example.com:8443')!(
          'https://api.example.com:8443/api/trpc',
        ),
        isTrue,
      );
      expect(
        toUrlTest('https://api.example.com:8443')!(
          'https://api.example.com/api/trpc',
        ),
        isFalse,
      );
      expect(toUrlTest(RegExp('/api/'))!('http://h/api/x'), isTrue);
      bool throwing(String url) => throw StateError('x');
      expect(toUrlTest(throwing)!('http://h'), isFalse);
      expect(toUrlTest(42), isNull);
    });

    test('matches a URL prefix only where a host or path part ends', () {
      final t = toUrlTest('https://api.example.com')!;
      expect(t('https://api.example.com'), isTrue);
      expect(t('https://api.example.com/v1'), isTrue);
      expect(t('https://api.example.com?x=1'), isTrue);
      expect(t('https://api.example.com:8443/v1'), isTrue);
      expect(t('https://api.example.com.evil.net/v1'), isFalse);
      expect(t('https://api.example.company/v1'), isFalse);
      expect(
        toUrlTest('https://api.example.com/v1')!('https://api.example.com/v12'),
        isFalse,
      );
      expect(
        toUrlTest('https://api.example.com/v1/')!(
          'https://api.example.com/v1/x',
        ),
        isTrue,
      );
    });

    test('parses hosts', () {
      expect(urlHost('http://user@Host.Example:80/p?q'), 'host.example');
      expect(urlHost('http://[::1]:80/'), '[::1]');
    });
  });
}
