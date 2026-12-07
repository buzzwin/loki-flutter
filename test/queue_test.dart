import 'package:fake_async/fake_async.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  test('caps the queue and drops the oldest entries', () {
    fakeAsync((async) {
      final loki = FakeLoki([503]);
      final s = LokiShipper(
        client: loki.client(),
        options: const LokiOptions(
          batchSize: 2,
          maxQueuedEntries: 5,
          retry: RetryPolicy(initialDelay: Duration(minutes: 1), jitter: 0),
        ),
      );
      for (var i = 0; i < 9; i++) {
        s.add(entry('$i'));
        async.flushMicrotasks();
      }
      expect(s.pendingEntries, 5);
      expect(s.droppedForCap, 4);
      async.elapse(const Duration(minutes: 1));
      // First request failed with 0,1; afterwards only the newest 5 remain.
      expect(loki.lines.skip(2), ['4', '5', '6', '7', '8']);
    });
  });

  test('restores unsent batches from the store on start', () async {
    final store = MemoryLogStore();
    final offline = FakeLoki([503]);
    final first = LokiShipper(
      client: offline.client(),
      store: store,
      options: const LokiOptions(batchSize: 1),
    )..add(entry('kept'));
    await first.close();
    expect((await store.load()).single.entries.single.line, 'kept');

    final online = FakeLoki();
    final second = LokiShipper(client: online.client(), store: store);
    await second.flush();
    expect(online.lines, ['kept']);
    expect(await store.load(), isEmpty);
    await second.close();
  });

  test('batches round-trip through JSON', () {
    final b = LokiBatch(
      id: 'b1',
      attempts: 2,
      entries: [
        entry('x', labels: {'app': 'a'}, at: DateTime.utc(2026)),
      ],
    );
    final restored = LokiBatch.fromJson(b.toJson());
    expect(restored.id, 'b1');
    expect(restored.attempts, 2);
    expect(restored.entries.single.labels, {'app': 'a'});
    expect(restored.entries.single.timestamp, DateTime.utc(2026));
  });

  test('coalesces saves while draining a backlog', () async {
    final store = _SlowStore();
    final offline = FakeLoki(List.filled(100, 503));
    final first = LokiShipper(
      client: offline.client(),
      store: store,
      options: const LokiOptions(batchSize: 1),
    );
    for (var i = 0; i < 50; i++) {
      first.add(entry('$i'));
      await first.flush();
    }
    await first.close();
    expect((await store.load()).length, 50);

    final online = FakeLoki();
    final second = LokiShipper(client: online.client(), store: store);
    final savesBefore = store.saves;
    await second.close();
    expect(online.lines, hasLength(50));
    expect(await store.load(), isEmpty, reason: 'final state is saved');
    expect(
      store.saves - savesBefore,
      lessThan(10),
      reason: 'one save per batch would be 50',
    );
  });
}

class _SlowStore extends MemoryLogStore {
  int saves = 0;

  @override
  Future<void> save(List<LokiBatch> batches) async {
    saves++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await super.save(batches);
  }
}
