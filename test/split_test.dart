import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Answers [status] to any request containing a line with "bad", like a
/// gateway that rejects the whole request; records accepted lines.
class _Rejecting {
  _Rejecting(this.status);
  final int status;
  final accepted = <String>[];
  int requests = 0;

  late final client = LokiClient(
    endpoint: Uri.parse('http://loki.test'),
    httpClient: MockClient((req) async {
      requests++;
      final lines = [
        for (final s in (jsonDecode(req.body) as Map)['streams'] as List)
          for (final v in (s as Map)['values'] as List)
            (v as List)[1] as String,
      ];
      if (lines.any((l) => l.contains('bad'))) {
        return http.Response('rejected', status);
      }
      accepted.addAll(lines);
      return http.Response('', 204);
    }),
  );
}

void main() {
  for (final status in [400, 413, 422]) {
    test('splits a batch rejected with $status and keeps the good entries', () {
      fakeAsync((async) {
        final loki = _Rejecting(status);
        final s = LokiShipper(
          client: loki.client,
          options: const LokiOptions(batchSize: 8),
        );
        for (final l in ['g1', 'g2', 'bad', 'g3', 'g4', 'g5', 'g6', 'g7']) {
          s.add(entry(l));
        }
        async.flushMicrotasks();
        expect(loki.accepted, ['g1', 'g2', 'g3', 'g4', 'g5', 'g6', 'g7']);
        expect(s.droppedBatches, 1, reason: 'only the bad entry');
        expect(s.pendingEntries, 0);
        expect(loki.requests, lessThanOrEqualTo(8));
      });
    });
  }

  test('does not split on auth or permission errors', () {
    fakeAsync((async) {
      final loki = FakeLoki([403]);
      final s = LokiShipper(
        client: loki.client(),
        options: const LokiOptions(batchSize: 4),
      );
      for (var i = 0; i < 4; i++) {
        s.add(entry('$i'));
      }
      async.flushMicrotasks();
      expect(loki.requests, hasLength(1));
      expect(s.droppedBatches, 1);
      expect(s.splitBatches, 0);
    });
  });

  group('maxEntryAge', () {
    test('drops entries Loki would reject as too old', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        final s = LokiShipper(
          client: loki.client(),
          options: const LokiOptions(batchSize: 3),
        )
          ..add(
            entry(
              'old',
              at: DateTime.now().subtract(const Duration(days: 8)),
            ),
          )
          ..add(entry('new1'))
          ..add(entry('new2'));
        async.flushMicrotasks();
        expect(loki.lines, ['new1', 'new2']);
        expect(s.droppedTooOld, 1);
      });
    });

    test('a batch of only old entries makes no request', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        final old = DateTime.now().subtract(const Duration(days: 30));
        final s = LokiShipper(
          client: loki.client(),
          options: const LokiOptions(batchSize: 2),
        )
          ..add(entry('a', at: old))
          ..add(entry('b', at: old));
        async.flushMicrotasks();
        expect(loki.requests, isEmpty);
        expect(s.droppedTooOld, 2);
        expect(s.pendingEntries, 0);
      });
    });

    test('can be disabled', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        LokiShipper(
          client: loki.client(),
          options: const LokiOptions(batchSize: 1, maxEntryAge: null),
        ).add(entry('ancient', at: DateTime.utc(2000)));
        async.flushMicrotasks();
        expect(loki.lines, ['ancient']);
      });
    });
  });
}
