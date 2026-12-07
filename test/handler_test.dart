import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late FakeLoki loki;
  late LokiLogHandler handler;
  late Logger log;
  late StreamSubscription<LogRecord> sub;

  setUp(() {
    hierarchicalLoggingEnabled = true;
    loki = FakeLoki();
    handler = LokiLogHandler(
      client: loki.client(),
      labels: {'app': 'test', 'env': 'ci'},
    );
    log = Logger('test.${DateTime.now().microsecondsSinceEpoch}')
      ..level = Level.ALL;
    sub = handler.attach(log);
  });

  tearDown(() => sub.cancel());

  Map<String, Object?> lastLine() =>
      jsonDecode(loki.lines.last) as Map<String, Object?>;

  Map<Object?, Object?> lastStream() =>
      (((jsonDecode(loki.requests.last.body) as Map)['streams'] as List).last
          as Map)['stream'] as Map;

  test('turns a LogRecord into a labelled JSON line', () async {
    log.warning('disk low', StateError('full'), StackTrace.current);
    await handler.flush();
    expect(lastStream(), {
      'platform': isNotEmpty,
      'app': 'test',
      'env': 'ci',
      'level': 'warn',
    });
    final line = lastLine();
    expect(line['msg'], 'disk low');
    expect(line['logger'], log.fullName);
    expect(line['error'], contains('full'));
    expect(line['stack'], isNotEmpty);
  });

  test('takes fields from LokiMessage and Map messages', () async {
    log
      ..info(const LokiMessage('order', fields: {'orderId': 7}))
      ..info({'k': 'v'});
    await handler.flush();
    final lines = loki.lines.map((l) => jsonDecode(l) as Map).toList();
    expect(lines[0]['orderId'], 7);
    expect(lines[1]['k'], 'v');
  });

  test('maps levels to Grafana level names', () {
    expect(lokiLevelName(Level.FINEST), 'trace');
    expect(lokiLevelName(Level.FINE), 'debug');
    expect(lokiLevelName(Level.CONFIG), 'debug');
    expect(lokiLevelName(Level.INFO), 'info');
    expect(lokiLevelName(Level.WARNING), 'warn');
    expect(lokiLevelName(Level.SEVERE), 'error');
    expect(lokiLevelName(Level.SHOUT), 'critical');
  });

  test('respects minLevel', () async {
    final h = LokiLogHandler(client: loki.client(), minLevel: Level.WARNING);
    final s = h.attach(log);
    log
      ..info('skip')
      ..severe('keep');
    await h.flush();
    expect(loki.lines.map((l) => (jsonDecode(l) as Map)['msg']), ['keep']);
    await s.cancel();
  });

  test('logfmt line format', () async {
    final h = LokiLogHandler(
      client: loki.client(),
      lineFormat: LokiLineFormat.logfmt,
    )..log('hi there', fields: {'n': 1, 'path': '/a b'});
    await h.flush();
    expect(loki.lines.single, endsWith('msg="hi there" n=1 path="/a b"'));
  });

  test('never throws, even if the diagnostic callback throws', () async {
    final h = LokiLogHandler(
      client: loki.client(),
      labels: {'user_id': 'u'},
      onDiagnostic: (_) => throw StateError('boom'),
    );
    expect(() => h.log('x', labels: {'session': 's'}), returnsNormally);
    await h.flush();
    expect(loki.lines, hasLength(1));
  });

  test('ignores records logged while sending (no feedback loop)', () async {
    final inner = Logger.root;
    var calls = 0;
    final client = LokiClient(
      endpoint: Uri.parse('http://loki.test'),
      httpClient: MockClient((req) async {
        calls++;
        inner.severe('http client failed while sending');
        return http.Response('', 500);
      }),
    );
    final h = LokiLogHandler(
      client: client,
      options: const LokiOptions(retry: RetryPolicy(maxAttempts: 1)),
    );
    final s = h.attach();
    inner.info('first');
    await h.flush();
    await h.flush();
    expect(calls, 1);
    expect(h.shipper.pendingEntries, 0);
    await s.cancel();
  });

  group('LokiErrorHooks', () {
    test('logs platform errors with stack traces', () async {
      final hooks = LokiErrorHooks(logger: log);
      final handled =
          hooks.onPlatformError(StateError('bad'), StackTrace.current);
      expect(handled, isTrue);
      await handler.flush();
      final line = lastLine();
      expect(line['source'], 'platform');
      expect(line['error'], contains('bad'));
      expect(line['stack'], isNotEmpty);
      expect(lastStream()['level'], 'error');
    });

    test('reads FlutterErrorDetails-like objects without Flutter', () async {
      LokiErrorHooks(logger: log).onFlutterError(
        _FakeDetails(ArgumentError('w'), StackTrace.current, 'widgets'),
      );
      await handler.flush();
      final line = lastLine();
      expect(line['source'], 'flutter');
      expect(line['library'], 'widgets');
      expect(line['context'], 'while building');
      expect(line['error'], contains('w'));
    });

    test('logs arbitrary objects passed as details', () async {
      LokiErrorHooks(logger: log).onFlutterError('plain');
      await handler.flush();
      expect(lastLine()['error'], 'plain');
    });

    test('zone errors and recordError', () async {
      final hooks = LokiErrorHooks(logger: log)
        ..onZoneError(StateError('z'), StackTrace.current)
        ..recordError(StateError('m'), null, reason: 'why', fatal: true);
      expect(hooks.platformErrorsHandled, isTrue);
      await handler.flush();
      expect(lastLine()['reason'], 'why');
      expect(lastStream()['level'], 'critical');
    });
  });
}

class _FakeDetails {
  _FakeDetails(this.exception, this.stack, this.library);
  final Object exception;
  final StackTrace stack;
  final String library;
  final Object context = 'while building';
  final bool silent = false;
}
