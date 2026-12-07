@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  LokiClient client(FakeLoki loki, {required bool gzip}) => LokiClient(
        endpoint: Uri.parse('http://loki.test'),
        httpClient: loki.http_,
        gzip: gzip,
      );

  test('gzips bodies over 1 KB when enabled', () async {
    final loki = FakeLoki();
    final entries = [for (var i = 0; i < 50; i++) entry('line $i ' * 10)];
    final result = await client(loki, gzip: true).push(entries);
    expect(result.success, isTrue);
    final req = loki.requests.single;
    expect(req.headers['Content-Encoding'], 'gzip');
    final json = utf8.decode(gzip.decode(req.bodyBytes));
    expect(jsonDecode(json), LokiClient.encode(entries));
    expect(req.bodyBytes.length, lessThan(json.length ~/ 3));
  });

  test('leaves small bodies uncompressed', () async {
    final loki = FakeLoki();
    await client(loki, gzip: true).push([entry('tiny')]);
    expect(loki.requests.single.headers['Content-Encoding'], isNull);
    expect(loki.lines, ['tiny']);
  });

  test('is off by default', () async {
    final loki = FakeLoki();
    await client(loki, gzip: false)
        .push([for (var i = 0; i < 50; i++) entry('line $i ' * 10)]);
    expect(loki.requests.single.headers['Content-Encoding'], isNull);
  });
}
