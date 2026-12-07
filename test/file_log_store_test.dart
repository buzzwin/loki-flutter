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
}
