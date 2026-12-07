import 'package:logging/logging.dart';

/// A log event as seen by `LokiLogHandler.beforeSend`, before the label
/// guard runs and before the line is formatted.
///
/// Labels returned from `beforeSend` still go through the label guard, so
/// the hook cannot create high-cardinality labels by accident.
class LokiEvent {
  /// Creates an event.
  const LokiEvent({
    required this.message,
    required this.level,
    required this.time,
    this.loggerName = '',
    this.labels = const {},
    this.fields = const {},
    this.error,
    this.stackTrace,
  });

  /// The log message.
  final String message;

  /// The level it was logged at.
  final Level level;

  /// When it was logged.
  final DateTime time;

  /// Name of the logger, or empty.
  final String loggerName;

  /// Requested per-entry labels (static labels are added later).
  final Map<String, Object?> labels;

  /// Structured fields for the log line.
  final Map<String, Object?> fields;

  /// The error, already converted to a string.
  final String? error;

  /// The stack trace, already converted to a string.
  final String? stackTrace;

  static const Object _keep = Object();

  /// Returns a copy with the given values replaced. Pass `null` for [error]
  /// or [stackTrace] to remove them.
  LokiEvent copyWith({
    String? message,
    Level? level,
    DateTime? time,
    String? loggerName,
    Map<String, Object?>? labels,
    Map<String, Object?>? fields,
    Object? error = _keep,
    Object? stackTrace = _keep,
  }) {
    return LokiEvent(
      message: message ?? this.message,
      level: level ?? this.level,
      time: time ?? this.time,
      loggerName: loggerName ?? this.loggerName,
      labels: labels ?? this.labels,
      fields: fields ?? this.fields,
      error: identical(error, _keep) ? this.error : error as String?,
      stackTrace: identical(stackTrace, _keep)
          ? this.stackTrace
          : stackTrace as String?,
    );
  }

  /// Returns a copy with every match of [pattern] replaced by
  /// [replacement] in the message, error, stack trace, and string values of
  /// fields and labels (including strings nested in maps and lists).
  ///
  /// ```dart
  /// beforeSend: (e) => e
  ///     .redacted(RegExp(r'[\w.+-]+@[\w-]+\.[\w.]+'))     // emails
  ///     .redacted(RegExp(r'Bearer\s+\S+'), 'Bearer [redacted]'),
  /// ```
  LokiEvent redacted(Pattern pattern, [String replacement = '[redacted]']) {
    String r(String s) => s.replaceAll(pattern, replacement);
    Object? deep(Object? v) {
      if (v is String) return r(v);
      if (v is Map) return {for (final e in v.entries) e.key: deep(e.value)};
      if (v is List) return [for (final x in v) deep(x)];
      return v;
    }

    return LokiEvent(
      message: r(message),
      level: level,
      time: time,
      loggerName: loggerName,
      labels: {for (final e in labels.entries) e.key: deep(e.value)},
      fields: {for (final e in fields.entries) e.key: deep(e.value)},
      error: error == null ? null : r(error!),
      stackTrace: stackTrace == null ? null : r(stackTrace!),
    );
  }
}
