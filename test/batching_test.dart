import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  LokiShipper shipper(FakeLoki loki, {int batchSize = 3}) => LokiShipper(
        client: loki.client(),
        options: LokiOptions(
          batchSize: batchSize,
          flushInterval: const Duration(seconds: 10),
        ),
      );

  test('flushes when the batch size is reached', () {
    fakeAsync((async) {
      final loki = FakeLoki();
      final s = shipper(loki)
        ..add(entry('1'))
        ..add(entry('2'));
      async.flushMicrotasks();
      expect(loki.requests, isEmpty);
      s.add(entry('3'));
      async.flushMicrotasks();
      expect(loki.requests, hasLength(1));
      expect(loki.lines, ['1', '2', '3']);
      expect(s.pendingEntries, 0);
    });
  });

  test('flushes on the timer interval', () {
    fakeAsync((async) {
      final loki = FakeLoki();
      shipper(loki, batchSize: 100).add(entry('a'));
      async.elapse(const Duration(seconds: 9));
      expect(loki.requests, isEmpty);
      async.elapse(const Duration(seconds: 1));
      expect(loki.lines, ['a']);
    });
  });

  test('flushes when the app is paused or detached', () {
    for (final state in [
      LokiLifecycleState.paused,
      LokiLifecycleState.detached,
      LokiLifecycleState.hidden,
    ]) {
      fakeAsync((async) {
        final loki = FakeLoki();
        final handler = LokiLogHandler(client: loki.client())..log('bye');
        async.flushMicrotasks();
        expect(loki.requests, isEmpty);
        unawaited(handler.handleLifecycle(state));
        async.flushMicrotasks();
        expect(loki.lines, hasLength(1), reason: '$state');
      });
    }
  });

  test('inactive does not flush', () {
    fakeAsync((async) {
      final loki = FakeLoki();
      final handler = LokiLogHandler(client: loki.client())..log('x');
      unawaited(handler.handleLifecycle(LokiLifecycleState.inactive));
      async.flushMicrotasks();
      expect(loki.requests, isEmpty);
    });
  });

  test('close flushes and stops the timer', () {
    fakeAsync((async) {
      final loki = FakeLoki();
      final s = shipper(loki, batchSize: 100)..add(entry('last'));
      unawaited(s.close());
      async.flushMicrotasks();
      expect(loki.lines, ['last']);
      s.add(entry('ignored'));
      async.elapse(const Duration(minutes: 1));
      expect(loki.requests, hasLength(1));
    });
  });
}
