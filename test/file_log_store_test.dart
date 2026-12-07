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
}
