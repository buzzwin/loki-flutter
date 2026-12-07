import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  group('LabelGuard', () {
    test('keeps allowed labels and moves the rest to fields', () {
      final guard = LabelGuard();
      final r = guard.apply({'app': 'shop', 'env': 'prod', 'user_id': 42});
      expect(r.labels, {'app': 'shop', 'env': 'prod'});
      expect(r.fields, {'user_id': 42});
    });

    test('warns once per rejected key', () {
      final warnings = <String>[];
      LabelGuard(onWarning: warnings.add)
        ..apply({'request_id': 'a'})
        ..apply({'request_id': 'b'})
        ..apply({'trace_id': 'c'});
      expect(warnings, hasLength(2));
      expect(warnings.first, contains('request_id'));
    });

    test('allow-list is configurable', () {
      final guard = LabelGuard(allowed: {'app', 'region'});
      final r = guard.apply({'app': 'x', 'region': 'eu', 'env': 'prod'});
      expect(r.labels, {'app': 'x', 'region': 'eu'});
      expect(r.fields, {'env': 'prod'});
    });

    test('rejects invalid names, reserved names and long values', () {
      final guard = LabelGuard(
        allowed: {'bad-name', '__name__', 'app'},
        maxValueLength: 5,
      );
      final r = guard.apply({'bad-name': 1, '__name__': 'x', 'app': 'toolong'});
      expect(r.labels, isEmpty);
      expect(r.fields.keys, containsAll(['bad-name', '__name__', 'app']));
    });

    test('drops empty label values', () {
      expect(LabelGuard().apply({'env': ''}).labels, isEmpty);
    });
  });

  test('handler never turns a high-cardinality label into a Loki label',
      () async {
    final loki = FakeLoki();
    final warnings = <String>[];
    final handler = LokiLogHandler(
      client: loki.client(),
      labels: {'app': 'shop'},
      addPlatformLabel: false,
      onDiagnostic: warnings.add,
    );
    final log = Logger('checkout');
    final sub = log.onRecord.listen(handler.call);
    log.info(
      const LokiMessage('paid', labels: {'user_id': 'u-1', 'env': 'prod'}),
    );
    await handler.close();
    await sub.cancel();

    final body = jsonDecode(loki.requests.single.body) as Map;
    final stream = ((body['streams'] as List).single as Map)['stream'];
    expect(stream, {'app': 'shop', 'level': 'info', 'env': 'prod'});
    final line = jsonDecode(loki.lines.single) as Map;
    expect(line['user_id'], 'u-1');
    expect(warnings.single, contains('user_id'));
  });
}
