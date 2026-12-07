import 'dart:async';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

class _FixedRandom implements Random {
  _FixedRandom(this.value);
  final double value;
  @override
  double nextDouble() => value;
  @override
  bool nextBool() => false;
  @override
  int nextInt(int max) => 0;
}

void main() {
  group('RetryPolicy', () {
    const policy = RetryPolicy(
      maxDelay: Duration(seconds: 30),
    );

    test('grows exponentially without jitter', () {
      final r = _FixedRandom(0);
      expect(
        [for (var i = 0; i < 7; i++) policy.delayFor(i, random: r).inSeconds],
        [1, 2, 4, 8, 16, 30, 30],
      );
    });

    test('jitter reduces the delay by at most the jitter fraction', () {
      expect(
        policy.delayFor(3, random: _FixedRandom(1)),
        const Duration(seconds: 4), // 8s * (1 - 0.5)
      );
      final rng = Random(1);
      for (var i = 0; i < 100; i++) {
        final d = policy.delayFor(2, random: rng);
        expect(d, greaterThanOrEqualTo(const Duration(seconds: 2)));
        expect(d, lessThanOrEqualTo(const Duration(seconds: 4)));
      }
    });

    test('honours Retry-After, capped at maxDelay', () {
      final r = _FixedRandom(0);
      expect(
        policy.delayFor(0, random: r, retryAfter: const Duration(seconds: 10)),
        const Duration(seconds: 10),
      );
      expect(
        policy.delayFor(0, random: r, retryAfter: const Duration(hours: 1)),
        const Duration(seconds: 30),
      );
    });

    test('gives up only when maxAttempts is set', () {
      expect(policy.shouldGiveUp(1000), isFalse);
      expect(const RetryPolicy(maxAttempts: 3).shouldGiveUp(3), isTrue);
    });
  });

  group('delivery', () {
    LokiShipper shipper(FakeLoki loki, {RetryPolicy? retry}) => LokiShipper(
          client: loki.client(),
          random: _FixedRandom(0),
          options: LokiOptions(
            batchSize: 1,
            flushInterval: const Duration(hours: 1),
            retry: retry ?? const RetryPolicy(),
          ),
        );

    for (final failure in <Object>[503, 500, 429, http.ClientException('x')]) {
      test('retries $failure with backoff, then delivers', () {
        fakeAsync((async) {
          final loki = FakeLoki([failure, failure]);
          final s = shipper(loki)..add(entry('a'));
          async.flushMicrotasks();
          expect(loki.requests, hasLength(1));
          expect(s.isBackingOff, isTrue);

          async.elapse(const Duration(milliseconds: 999));
          expect(loki.requests, hasLength(1));
          async.elapse(const Duration(milliseconds: 1));
          expect(loki.requests, hasLength(2)); // after 1s

          async.elapse(const Duration(seconds: 2));
          expect(loki.requests, hasLength(3)); // after 2s more
          expect(s.pendingEntries, 0);
          expect(s.isBackingOff, isFalse);
        });
      });
    }

    test('an expired token is retried with a refreshed one', () {
      fakeAsync((async) {
        final loki = FakeLoki([401]);
        var token = 'old';
        final s = LokiShipper(
          client: LokiClient(
            endpoint: Uri.parse('http://loki.test'),
            httpClient: loki.http_,
            headersProvider: () => {'Authorization': 'Bearer $token'},
          ),
          random: _FixedRandom(0),
          options: const LokiOptions(batchSize: 1),
        )..add(entry('a'));
        async.flushMicrotasks();
        token = 'new';
        async.elapse(const Duration(seconds: 1));
        expect(
          loki.requests.map((r) => r.headers['Authorization']),
          ['Bearer old', 'Bearer new'],
        );
        expect(s.pendingEntries, 0);
      });
    });

    test('drops a batch on 4xx other than 429', () {
      fakeAsync((async) {
        final loki = FakeLoki([400]);
        final s = shipper(loki)
          ..add(entry('bad'))
          ..add(entry('good'));
        async.flushMicrotasks();
        expect(loki.lines, ['bad', 'good']);
        expect(s.droppedBatches, 1);
        expect(s.pendingEntries, 0);
      });
    });

    test('new entries wait behind a backing-off batch, in order', () {
      fakeAsync((async) {
        final loki = FakeLoki([503]);
        final s = shipper(loki)..add(entry('1'));
        async.flushMicrotasks();
        s
          ..add(entry('2'))
          ..add(entry('3'));
        async.flushMicrotasks();
        expect(loki.requests, hasLength(1));
        async.elapse(const Duration(seconds: 1));
        expect(loki.lines, ['1', '1', '2', '3']);
      });
    });

    test('resume retries immediately', () {
      fakeAsync((async) {
        final loki = FakeLoki([503]);
        final s = shipper(
          loki,
          retry: const RetryPolicy(initialDelay: Duration(minutes: 5)),
        )..add(entry('a'));
        async.flushMicrotasks();
        expect(s.isBackingOff, isTrue);
        unawaited(s.retryNow());
        async.flushMicrotasks();
        expect(loki.requests, hasLength(2));
        expect(s.pendingEntries, 0);
      });
    });

    test('gives up after maxAttempts', () {
      fakeAsync((async) {
        final loki = FakeLoki([503, 503, 503]);
        final s = shipper(loki, retry: const RetryPolicy(maxAttempts: 2))
          ..add(entry('a'));
        async.elapse(const Duration(minutes: 1));
        expect(loki.requests, hasLength(2));
        expect(s.droppedBatches, 1);
        expect(s.pendingEntries, 0);
      });
    });

    test('reports send failures once, not once per attempt', () {
      fakeAsync((async) {
        final diags = <String>[];
        final loki = FakeLoki([503, 503, 503, 503]);
        LokiShipper(
          client: loki.client(),
          random: _FixedRandom(0),
          onDiagnostic: diags.add,
          options: const LokiOptions(batchSize: 1),
        ).add(entry('a'));
        async.elapse(const Duration(minutes: 1));
        expect(loki.requests, hasLength(5));
        expect(diags.where((d) => d.contains('failing')), hasLength(1));
        expect(diags.where((d) => d.contains('recovered')), hasLength(1));
      });
    });
  });
}
