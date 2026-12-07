import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

final _email = RegExp(r'[\w.+-]+@[\w-]+\.[\w.]+');

void main() {
  Future<List<Map<String, Object?>>> run(
    LokiEvent? Function(LokiEvent) hook,
    void Function(LokiLogHandler h) body, {
    List<String>? diagnostics,
  }) async {
    final loki = FakeLoki();
    final h = LokiLogHandler(
      client: loki.client(),
      beforeSend: hook,
      onDiagnostic: diagnostics?.add,
    );
    body(h);
    await h.flush();
    return [
      for (final l in loki.lines) jsonDecode(l) as Map<String, Object?>,
    ];
  }

  test('redacts message, error, stack and nested fields', () async {
    final lines = await run(
      (e) => e.redacted(_email),
      (h) => h.log(
        'signup a@b.com',
        fields: {
          'user': {
            'email': 'c@d.org',
            'tags': ['e@f.io', 1],
          },
          'n': 3,
        },
        error: StateError('dup x@y.com'),
        stackTrace: StackTrace.fromString('at z@w.net'),
      ),
    );
    final text = jsonEncode(lines.single);
    expect(text, isNot(contains('@')));
    expect(lines.single['msg'], 'signup [redacted]');
    expect(lines.single['user'], {
      'email': '[redacted]',
      'tags': ['[redacted]', 1],
    });
    expect(lines.single['n'], 3);
  });

  test('returning null drops the entry', () async {
    final loki = FakeLoki();
    final h = LokiLogHandler(
      client: loki.client(),
      beforeSend: (e) => e.loggerName == 'noisy' ? null : e,
    );
    final sub = h.attach(Logger.root);
    Logger('noisy').info('drop me');
    Logger('app').info('keep me');
    await h.flush();
    await sub.cancel();
    expect(loki.lines.map((l) => (jsonDecode(l) as Map)['msg']), ['keep me']);
    expect(h.droppedByBeforeSend, 1);
  });

  test('a throwing hook drops the entry instead of sending it', () async {
    final diags = <String>[];
    final lines = await run(
      (e) => throw StateError('bug in hook'),
      (h) => h.log('secret a@b.com'),
      diagnostics: diags,
    );
    expect(lines, isEmpty);
    expect(diags.single, contains('beforeSend threw'));
  });

  test('labels added by the hook still go through the label guard', () async {
    final loki = FakeLoki();
    final h = LokiLogHandler(
      client: loki.client(),
      addPlatformLabel: false,
      beforeSend: (e) =>
          e.copyWith(labels: {...e.labels, 'env': 'prod', 'user_id': 'u1'}),
    )..log('x');
    await h.flush();
    final stream =
        (((jsonDecode(loki.requests.single.body) as Map)['streams'] as List)
            .single as Map)['stream'];
    expect(stream, {'level': 'info', 'env': 'prod'});
    expect((jsonDecode(loki.lines.single) as Map)['user_id'], 'u1');
  });

  test('copyWith can remove the error and stack trace', () async {
    final lines = await run(
      (e) => e.copyWith(error: null, stackTrace: null, message: 'clean'),
      (h) => h.log(
        'raw',
        error: StateError('e'),
        stackTrace: StackTrace.current,
      ),
    );
    expect(lines.single.keys, isNot(contains('error')));
    expect(lines.single.keys, isNot(contains('stack')));
    expect(lines.single['msg'], 'clean');
  });

  test('the hook sees level, time and logger name', () async {
    LokiEvent? seen;
    final loki = FakeLoki();
    final h = LokiLogHandler(
      client: loki.client(),
      beforeSend: (e) => seen = e,
    );
    final sub = h.attach(Logger.root);
    Logger('svc').warning(const LokiMessage('m', fields: {'k': 1}));
    await h.flush();
    await sub.cancel();
    expect(seen!.level, Level.WARNING);
    expect(seen!.loggerName, 'svc');
    expect(seen!.fields, {'k': 1});
  });
}
