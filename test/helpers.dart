import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:loki_flutter/loki_flutter.dart';

/// A fake Loki server: records requests and answers with scripted
/// responses (200 once the script runs out).
class FakeLoki {
  FakeLoki([List<Object> script = const []]) : _script = List.of(script);

  final List<Object> _script;
  final List<http.Request> requests = [];

  /// Script items are an `int` status code, an `http.Response`, or an
  /// `Exception` to throw.
  void enqueue(Object item) => _script.add(item);

  late final http.Client http_ = MockClient((request) async {
    requests.add(request);
    if (_script.isEmpty) return http.Response('', 204);
    final next = _script.removeAt(0);
    if (next is int) return http.Response('status $next', next);
    if (next is http.Response) return next;
    throw next as Exception;
  });

  LokiClient client({String? bearerToken, Map<String, String>? headers}) =>
      LokiClient(
        endpoint: Uri.parse('http://loki.test'),
        httpClient: http_,
        bearerToken: bearerToken,
        headers: headers ?? const {},
      );

  /// All log lines received, in order.
  List<String> get lines => [
        for (final r in requests)
          for (final s in (jsonDecode(r.body) as Map)['streams'] as List)
            for (final v in (s as Map)['values'] as List)
              (v as List)[1] as String,
      ];
}

LokiEntry entry(
  String line, {
  Map<String, String> labels = const {},
  DateTime? at,
}) =>
    LokiEntry(
      timestamp: at ?? DateTime.now().toUtc(),
      line: line,
      labels: labels,
    );
