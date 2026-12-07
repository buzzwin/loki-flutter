@TestOn('vm')
library;

import 'dart:io';

import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('loki_'));
  tearDown(() => dir.delete(recursive: true));

  test('is supported on io platforms', () {
    expect(FileLogStore.isSupported, isTrue);
  });

  test('saves and loads batches', () async {
    final path = '${dir.path}/nested/queue.json';
    await FileLogStore(path).save([
      LokiBatch(id: '1', entries: [entry('a'), entry('b')]),
    ]);
    final loaded = await FileLogStore(path).load();
    expect(loaded.single.entries.map((e) => e.line), ['a', 'b']);
  });

  test('returns nothing for a missing or corrupt file', () async {
    final path = '${dir.path}/queue.json';
    expect(await FileLogStore(path).load(), isEmpty);
    File(path).writeAsStringSync('{not json');
    expect(await FileLogStore(path).load(), isEmpty);
    expect(File(path).existsSync(), isFalse);
  });

  test('only re-encodes new or changed batches', () async {
    final path = '${dir.path}/queue.json';
    final store = FileLogStore(path);
    final b1 = LokiBatch(id: '1', entries: [entry('a')]);
    final b2 = LokiBatch(id: '2', entries: [entry('b')]);
    await store.save([b1, b2]);
    expect(store.lastEncodedCount, 2);

    final b3 = LokiBatch(id: '3', entries: [entry('c')]);
    await store.save([b1, b2, b3]);
    expect(store.lastEncodedCount, 1);

    b1.attempts++;
    await store.save([b1, b2, b3]);
    expect(store.lastEncodedCount, 1);

    await store.save([b2, b3]);
    expect(store.lastEncodedCount, 0);

    final loaded = await FileLogStore(path).load();
    expect(loaded.map((b) => b.id), ['2', '3']);
  });

  test('re-encodes batches loaded from disk only once', () async {
    final path = '${dir.path}/queue.json';
    await FileLogStore(path).save([
      LokiBatch(id: '1', entries: [entry('a')]),
    ]);
    final store = FileLogStore(path);
    final loaded = await store.load();
    await store.save(loaded);
    expect(store.lastEncodedCount, 1);
    await store.save(loaded);
    expect(store.lastEncodedCount, 0);
  });

  test('discards a file with the wrong shape', () async {
    final path = '${dir.path}/queue.json';
    File(path).writeAsStringSync('[{"id": 5}]');
    expect(await FileLogStore(path).load(), isEmpty);
    expect(File(path).existsSync(), isFalse);
  });

  group('shared path', () {
    test('a single store owns its file and never warns', () async {
      final path = '${dir.path}/q.json';
      final warnings = <String>[];
      final store = FileLogStore(path, onWarning: warnings.add);
      await store.load();
      await store.save([
        LokiBatch(id: '1', entries: [entry('a')]),
      ]);
      await store.save([
        LokiBatch(id: '1', entries: [entry('a')]),
      ]);
      expect(warnings, isEmpty);
      expect(store.isDisplaced, isFalse);
      expect(File('$path.owner').existsSync(), isTrue);
      expect(
        dir.listSync().where((e) => e.path.endsWith('.sidecar')),
        isEmpty,
      );
    });

    test('a displaced store moves to a sidecar instead of overwriting',
        () async {
      final path = '${dir.path}/q.json';
      final warnings = <String>[];
      final a = FileLogStore(path, onWarning: warnings.add);
      await a.load();
      final b = FileLogStore(path);
      await b.load(); // b now owns the file

      await a.save([
        LokiBatch(id: 'a1', entries: [entry('from a')]),
      ]);
      await b.save([
        LokiBatch(id: 'b1', entries: [entry('from b')]),
      ]);
      await a.save([
        LokiBatch(id: 'a1', entries: [entry('from a')]),
        LokiBatch(id: 'a2', entries: [entry('from a 2')]),
      ]);

      expect(a.isDisplaced, isTrue);
      expect(b.isDisplaced, isFalse);
      expect(warnings.single, contains('took over'));

      // The next store to load gets both queues and removes the sidecar.
      final c = FileLogStore(path);
      final loaded = await c.load();
      expect(
        loaded.expand((x) => x.entries).map((e) => e.line),
        unorderedEquals(['from b', 'from a', 'from a 2']),
      );
      expect(
        dir.listSync().where((e) => e.path.endsWith('.sidecar')),
        isEmpty,
      );
    });

    test('claims the file on first save even without load', () async {
      final path = '${dir.path}/q.json';
      final store = FileLogStore(path);
      await store.save([
        LokiBatch(id: '1', entries: [entry('a')]),
      ]);
      expect(File('$path.owner').existsSync(), isTrue);
      expect((await FileLogStore(path).load()).single.id, '1');
    });

    test('two shippers sharing a path lose nothing', () async {
      final path = '${dir.path}/q.json';
      final offline = FakeLoki(List.filled(10, 503));
      final s1 = LokiShipper(
        client: offline.client(),
        store: FileLogStore(path),
        options: const LokiOptions(batchSize: 1),
      );
      final s2 = LokiShipper(
        client: offline.client(),
        store: FileLogStore(path),
        options: const LokiOptions(batchSize: 1),
      );
      s1.add(entry('one'));
      s2.add(entry('two'));
      await s1.close();
      await s2.close();
      final lines = (await FileLogStore(path).load())
          .expand((b) => b.entries)
          .map((e) => e.line);
      expect(lines, unorderedEquals(['one', 'two']));
    });
  });
}
