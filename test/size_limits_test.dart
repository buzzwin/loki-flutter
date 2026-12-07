import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:loki_flutter/src/entry.dart' show utf8Length;
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  test('utf8Length matches the encoder', () {
    for (final s in ['', 'abc', 'é', '中文', '😀 ok', 'a\u{10FFFF}b']) {
      expect(utf8Length(s), utf8.encode(s).length, reason: s);
    }
  });

  group('batches', () {
    test('never exceed batchSize, even when many entries arrive at once', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        final s = LokiShipper(
          client: loki.client(),
          options: const LokiOptions(batchSize: 3),
        );
        for (var i = 0; i < 10; i++) {
          s.add(entry('$i'));
        }
        async.flushMicrotasks();
        expect(
          loki.requests.map((r) => _lineCount(r.body)),
          [3, 3, 3, 1],
        );
      });
    });

    test('are cut by bytes', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        final s = LokiShipper(
          client: loki.client(),
          options: const LokiOptions(
            maxBatchBytes: 3000,
            maxLineBytes: 2000,
          ),
        );
        for (var i = 0; i < 5; i++) {
          s.add(entry('x' * 1000));
        }
        async.flushMicrotasks();
        expect(
          loki.requests.map((r) => _lineCount(r.body)),
          [2, 2, 1],
        );
        for (final r in loki.requests) {
          expect(r.bodyBytes.length, lessThan(3000));
        }
      });
    });

    test('an entry larger than maxBatchBytes goes alone', () {
      fakeAsync((async) {
        final loki = FakeLoki();
        LokiShipper(
          client: loki.client(),
          options: const LokiOptions(maxBatchBytes: 500, maxLineBytes: 500),
        )
          ..add(entry('a'))
          ..add(entry('b' * 2000))
          ..add(entry('c'));
        async.flushMicrotasks();
        expect(
          loki.requests.map((r) => _lineCount(r.body)),
          [1, 1, 1],
        );
      });
    });
  });

  group('line truncation', () {
    LokiLogHandler handler(FakeLoki loki, LokiOptions options) =>
        LokiLogHandler(client: loki.client(), options: options);

    test('cuts long strings with a marker and flags the line', () async {
      final loki = FakeLoki();
      final h = handler(loki, const LokiOptions(maxFieldLength: 10))
        ..log(
          'm' * 25,
          fields: {'note': 'n' * 12, 'short': 'ok'},
          stackTrace: StackTrace.fromString('s' * 40),
        );
      await h.flush();
      final line = jsonDecode(loki.lines.single) as Map;
      expect(line['msg'], '${'m' * 10}…[truncated 15 chars]');
      expect(line['note'], '${'n' * 10}…[truncated 2 chars]');
      expect(line['short'], 'ok');
      expect(line['stack'], startsWith('s' * 10));
      expect(line['truncated'], isTrue);
    });

    test('lines within limits are untouched', () async {
      final loki = FakeLoki();
      final h = handler(loki, const LokiOptions())..log('hello');
      await h.flush();
      expect(
        (jsonDecode(loki.lines.single) as Map).containsKey('truncated'),
        isFalse,
      );
    });

    test('falls back to a short valid line when still too big', () async {
      for (final format in LokiLineFormat.values) {
        final loki = FakeLoki();
        final h = LokiLogHandler(
          client: loki.client(),
          lineFormat: format,
          options: const LokiOptions(maxLineBytes: 1000),
        )..log(
            'big payload',
            fields: {
              'logger': 'svc',
              'data': List.generate(500, (i) => 'item$i'),
            },
          );
        await h.flush();
        final line = loki.lines.single;
        expect(utf8Length(line), lessThanOrEqualTo(1000), reason: '$format');
        if (format == LokiLineFormat.json) {
          final map = jsonDecode(line) as Map;
          expect(map['msg'], 'big payload');
          expect(map['logger'], 'svc');
          expect(map['truncated'], isTrue);
          expect(map['original_bytes'], greaterThan(1000));
          expect(map.containsKey('data'), isFalse);
        } else {
          expect(line, contains('truncated=true'));
          expect(line, contains('original_bytes='));
        }
      }
    });
  });
}

int _lineCount(String body) => [
      for (final s in (jsonDecode(body) as Map)['streams'] as List)
        ...((s as Map)['values'] as List),
    ].length;
