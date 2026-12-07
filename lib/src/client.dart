import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:loki_flutter/src/entry.dart';
import 'package:loki_flutter/src/platform/gzip.dart';

/// Outcome of a single push request. [LokiClient.push] never throws; it
/// reports failures through this type instead.
class LokiPushResult {
  /// Creates a result.
  const LokiPushResult({
    required this.success,
    required this.retryable,
    this.statusCode,
    this.retryAfter,
    this.error,
  });

  /// Whether Loki accepted the batch.
  final bool success;

  /// Whether the batch should be retried later (network errors, 429, 5xx).
  /// When `false` and [success] is `false`, the batch should be dropped.
  final bool retryable;

  /// HTTP status code, when a response was received.
  final int? statusCode;

  /// Value of the `Retry-After` header, if present and parseable.
  final Duration? retryAfter;

  /// A short description of what went wrong.
  final String? error;

  @override
  String toString() => success
      ? 'LokiPushResult(success, $statusCode)'
      : 'LokiPushResult(failed, status: $statusCode, '
          'retryable: $retryable, error: $error)';
}

/// Low-level client for Loki's `/loki/api/v1/push` endpoint.
///
/// Point `endpoint` at your own gateway rather than at Loki directly so that
/// apps never embed Loki credentials. If `endpoint` has no path (or `/`),
/// `/loki/api/v1/push` is appended; otherwise it is used as given, which lets
/// a gateway expose any path.
class LokiClient {
  /// Creates a client.
  LokiClient({
    required Uri endpoint,
    http.Client? httpClient,
    this.bearerToken,
    this.tenantId,
    Map<String, String> headers = const {},
    this.headersProvider,
    this.gzip = false,
    this.timeout = const Duration(seconds: 15),
  })  : pushUri = resolvePushUri(endpoint),
        headers = Map.unmodifiable(headers),
        _http = httpClient ?? http.Client(),
        _ownsHttp = httpClient == null;

  /// Default Loki push path.
  static const pushPath = '/loki/api/v1/push';

  /// The URL batches are POSTed to.
  final Uri pushUri;

  /// Sent as `Authorization: Bearer <token>` when set. Prefer short-lived
  /// tokens issued by your own backend.
  final String? bearerToken;

  /// Sent as `X-Scope-OrgID` when set (multi-tenant Loki).
  final String? tenantId;

  /// Extra headers added to every request.
  final Map<String, String> headers;

  /// Called before every request; the headers it returns are added last,
  /// so they override [headers] and [bearerToken]. Use it for short-lived
  /// tokens:
  ///
  /// ```dart
  /// headersProvider: () async =>
  ///     {'Authorization': 'Bearer ${await auth.freshToken()}'},
  /// ```
  ///
  /// If it throws (for example while offline), the push counts as a
  /// retryable failure. It runs within [timeout].
  final FutureOr<Map<String, String>> Function()? headersProvider;

  /// Gzip request bodies larger than 1 KB and send
  /// `Content-Encoding: gzip`. JSON log batches typically shrink 5-10x,
  /// which matters on mobile data.
  ///
  /// Loki accepts gzip bodies. Off by default because a gateway that reads
  /// or rewrites the body must decompress it first; nginx or Envoy passing
  /// the body through unchanged is fine. Ignored on the web, where bodies
  /// are always sent uncompressed.
  final bool gzip;

  /// Request timeout. A timeout is treated as a retryable failure.
  final Duration timeout;

  final http.Client _http;
  final bool _ownsHttp;

  /// Returns the push URL for [endpoint] (see the class docs).
  static Uri resolvePushUri(Uri endpoint) {
    if (endpoint.path.isEmpty || endpoint.path == '/') {
      return endpoint.replace(path: pushPath);
    }
    return endpoint;
  }

  /// Builds the Loki push payload, grouping entries into streams by label
  /// set. Entry order is preserved within each stream.
  static Map<String, Object?> encode(Iterable<LokiEntry> entries) {
    final streams =
        <String, ({Map<String, String> labels, List<List<String>> values})>{};
    for (final e in entries) {
      final stream = streams.putIfAbsent(
        e.streamKey,
        () => (labels: e.labels, values: <List<String>>[]),
      );
      stream.values.add([e.timestampNanos, e.line]);
    }
    return {
      'streams': [
        for (final s in streams.values)
          {'stream': s.labels, 'values': s.values},
      ],
    };
  }

  /// Pushes [entries] to Loki. Never throws.
  Future<LokiPushResult> push(Iterable<LokiEntry> entries) async {
    try {
      final body = utf8.encode(jsonEncode(encode(entries)));
      final response = await _send(body).timeout(timeout);
      return classify(response.statusCode, response.headers, response.body);
    } on TimeoutException {
      return const LokiPushResult(
        success: false,
        retryable: true,
        error: 'timeout',
      );
    } on Object catch (e) {
      // Network errors (ClientException, SocketException, ...) are retryable.
      return LokiPushResult(
        success: false,
        retryable: true,
        error: e.runtimeType.toString(),
      );
    }
  }

  Future<http.Response> _send(List<int> json) async {
    final dynamicHeaders =
        headersProvider == null ? null : await headersProvider!();
    final compressed =
        gzip && json.length > _gzipThreshold ? gzipBytes(json) : null;
    return await _http.post(
      pushUri,
      headers: {
        ...headers,
        'Content-Type': 'application/json',
        if (bearerToken != null) 'Authorization': 'Bearer $bearerToken',
        if (tenantId != null) 'X-Scope-OrgID': tenantId!,
        if (compressed != null) 'Content-Encoding': 'gzip',
        ...?dynamicHeaders,
      },
      body: compressed ?? json,
    );
  }

  static const _gzipThreshold = 1024;

  /// Maps an HTTP response to a [LokiPushResult]:
  ///
  /// - 2xx succeeds;
  /// - 401 (credentials expired or not yet refreshed), 408, 429 and 5xx are
  ///   retried with backoff;
  /// - any other status (400, 403, 413, ...) drops the batch, since sending
  ///   it again would fail the same way.
  static LokiPushResult classify(
    int status,
    Map<String, String> headers,
    String body,
  ) {
    if (status >= 200 && status < 300) {
      return LokiPushResult(
        success: true,
        retryable: false,
        statusCode: status,
      );
    }
    final retryable =
        status == 401 || status == 408 || status == 429 || status >= 500;
    final snippet = body.length > 200 ? '${body.substring(0, 200)}...' : body;
    return LokiPushResult(
      success: false,
      retryable: retryable,
      statusCode: status,
      retryAfter: _parseRetryAfter(headers['retry-after']),
      error: 'HTTP $status${snippet.isEmpty ? '' : ': ${snippet.trim()}'}',
    );
  }

  static Duration? _parseRetryAfter(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null && seconds >= 0) return Duration(seconds: seconds);
    return null;
  }

  /// Closes the underlying HTTP client if this client created it.
  void close() {
    if (_ownsHttp) _http.close();
  }
}
