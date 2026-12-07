import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

final _t = DateTime.utc(2026);

void main() {
  group('LokiClient.encode', () {
    test('groups entries into streams by label set, keeping order', () {
      final payload = LokiClient.encode([
        entry('a', labels: {'app': 'x', 'level': 'info'}, at: _t),
        entry('b', labels: {'app': 'x', 'level': 'error'}, at: _t),
        entry('c', labels: {'level': 'info', 'app': 'x'}, at: _t),
      ]);
      final streams = payload['streams']! as List;
      expect(streams, hasLength(2));
      expect(streams[0], {
        'stream': {'app': 'x', 'level': 'info'},
        'values': [
          ['1767225600000000000', 'a'],
          ['1767225600000000000', 'c'],
        ],
      });
      expect((streams[1] as Map)['values'], [
        ['1767225600000000000', 'b'],
      ]);
    });

    test('timestamps are nanosecond strings', () {
      final e = LokiEntry(
        timestamp: DateTime.fromMicrosecondsSinceEpoch(1700000000123456),
        line: 'x',
      );
      expect(e.timestampNanos, '1700000000123456000');
    });
  });

  group('LokiClient.push', () {
    test('POSTs JSON to /loki/api/v1/push with auth and custom headers',
        () async {
      final loki = FakeLoki();
      final client = loki.client(
        bearerToken: 't0k',
        headers: {'X-App-Key': 'abc'},
      );
      final result = await client.push([entry('hello')]);
      expect(result.success, isTrue);
      final req = loki.requests.single;
      expect(req.method, 'POST');
      expect(req.url.toString(), 'http://loki.test/loki/api/v1/push');
      expect(req.headers['Authorization'], 'Bearer t0k');
      expect(req.headers['X-App-Key'], 'abc');
      expect(req.headers['Content-Type'], startsWith('application/json'));
      expect(jsonDecode(req.body), isA<Map<String, Object?>>());
    });

    test('sends X-Scope-OrgID for a tenant', () async {
      final loki = FakeLoki();
      await LokiClient(
        endpoint: Uri.parse('http://loki.test'),
        httpClient: loki.http_,
        tenantId: 'team-a',
      ).push([entry('x')]);
      expect(loki.requests.single.headers['X-Scope-OrgID'], 'team-a');
    });

    test('keeps a custom gateway path', () {
      expect(
        LokiClient.resolvePushUri(Uri.parse('https://gw.example.com/v1/logs'))
            .toString(),
        'https://gw.example.com/v1/logs',
      );
      expect(
        LokiClient.resolvePushUri(Uri.parse('https://loki.example.com/'))
            .toString(),
        'https://loki.example.com/loki/api/v1/push',
      );
    });

    test('classifies statuses', () {
      LokiPushResult c(int s, [Map<String, String> h = const {}]) =>
          LokiClient.classify(s, h, '');
      expect(c(204).success, isTrue);
      expect(c(429).retryable, isTrue);
      expect(c(500).retryable, isTrue);
      expect(c(503).retryable, isTrue);
      expect(c(400).retryable, isFalse);
      expect(c(401).retryable, isTrue);
      expect(c(408).retryable, isTrue);
      expect(c(403).retryable, isFalse);
      expect(c(413).retryable, isFalse);
      expect(
        c(429, {'retry-after': '7'}).retryAfter,
        const Duration(seconds: 7),
      );
    });

    test('headersProvider is called per request and overrides', () async {
      final loki = FakeLoki();
      var n = 0;
      final client = LokiClient(
        endpoint: Uri.parse('http://loki.test'),
        httpClient: loki.http_,
        bearerToken: 'static',
        headersProvider: () async => {'Authorization': 'Bearer t${++n}'},
      );
      await client.push([entry('a')]);
      await client.push([entry('b')]);
      expect(
        loki.requests.map((r) => r.headers['Authorization']),
        ['Bearer t1', 'Bearer t2'],
      );
    });

    test('a failing headersProvider is a retryable failure', () async {
      final loki = FakeLoki();
      final result = await LokiClient(
        endpoint: Uri.parse('http://loki.test'),
        httpClient: loki.http_,
        headersProvider: () => throw StateError('no token'),
      ).push([entry('a')]);
      expect(result.success, isFalse);
      expect(result.retryable, isTrue);
      expect(loki.requests, isEmpty);
    });

    test('network errors are retryable and never throw', () async {
      final loki = FakeLoki([http.ClientException('offline')]);
      final result = await loki.client().push([entry('x')]);
      expect(result.success, isFalse);
      expect(result.retryable, isTrue);
    });
  });
}
