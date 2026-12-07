import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

class _RecordingStore implements LogStore {
  List<LokiBatch> saved = [];

  @override
  Future<List<LokiBatch>> load() async => [];

  @override
  Future<void> save(List<LokiBatch> batches) async => saved = List.of(batches);
}

void main() {
  test('runs the background flush inside backgroundTask', () async {
    final events = <String>[];
    final loki = FakeLoki();
    final h = LokiLogHandler(
      client: loki.client(),
      store: _RecordingStore(),
      backgroundTask: (work) async {
        events.add('begin');
        await work();
        events
          ..add('sent ${loki.requests.length}')
          ..add('end');
      },
    )..log('bye');
    await h.handleLifecycle(LokiLifecycleState.paused);
    expect(events, ['begin', 'sent 1', 'end']);
  });

  test('flushes anyway if backgroundTask throws or skips the work', () async {
    for (final wrapper in <Future<void> Function(Future<void> Function())>[
      (work) async => throw StateError('no channel'),
      (work) async {},
    ]) {
      final loki = FakeLoki();
      final diags = <String>[];
      final h = LokiLogHandler(
        client: loki.client(),
        store: _RecordingStore(),
        backgroundTask: wrapper,
        onDiagnostic: diags.add,
      )..log('bye');
      await h.handleLifecycle(LokiLifecycleState.paused);
      expect(loki.lines, hasLength(1));
    }
  });

  test('saves the queue before sending, so a failed send is not lost',
      () async {
    final store = _RecordingStore();
    final h = LokiLogHandler(
      client: FakeLoki([503]).client(),
      store: store,
    )..log('keep me');
    await h.handleLifecycle(LokiLifecycleState.paused);
    expect(store.saved.single.entries.single.line, contains('keep me'));
    await h.close();
  });

  test('warns once when backgrounded with an in-memory store', () async {
    final diags = <String>[];
    final h = LokiLogHandler(
      client: FakeLoki().client(),
      onDiagnostic: diags.add,
    );
    await h.handleLifecycle(LokiLifecycleState.paused);
    await h.handleLifecycle(LokiLifecycleState.paused);
    expect(diags.where((d) => d.contains('in-memory')), hasLength(1));

    final quiet = <String>[];
    await LokiLogHandler(
      client: FakeLoki().client(),
      store: _RecordingStore(),
      onDiagnostic: quiet.add,
    ).handleLifecycle(LokiLifecycleState.paused);
    expect(quiet.where((d) => d.contains('in-memory')), isEmpty);
  });
}
