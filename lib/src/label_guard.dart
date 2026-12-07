/// Result of running requested labels through a [LabelGuard].
typedef GuardedLabels = ({
  Map<String, String> labels,
  Map<String, Object?> fields,
});

/// Keeps Loki stream labels to a small, low-cardinality allow-list.
///
/// Loki indexes every distinct label set as its own stream, so a label such
/// as `user_id` or `request_id` creates a stream per value and quickly
/// degrades the whole cluster. The guard lets only [allowed] keys through
/// and moves everything else into the log line as structured fields, where
/// it can still be queried with `| json` or `| logfmt`.
class LabelGuard {
  /// Creates a guard.
  ///
  /// [onWarning] is called once per rejected key; it is normally wired to a
  /// debug-only diagnostic.
  LabelGuard({
    Set<String> allowed = defaultAllowedLabels,
    this.maxValueLength = 128,
    this.onWarning,
  }) : allowed = Set.unmodifiable(allowed);

  /// Labels allowed by default.
  static const defaultAllowedLabels = {
    'app',
    'env',
    'platform',
    'level',
    'version',
  };

  static final _validName = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

  /// Keys that may become labels.
  final Set<String> allowed;

  /// Label values longer than this are moved to fields instead.
  final int maxValueLength;

  /// Called once per key the first time it is rejected.
  final void Function(String message)? onWarning;

  final Set<String> _warned = {};

  /// Splits [requested] into accepted labels and fields for the log line.
  GuardedLabels apply(Map<String, Object?> requested) {
    final labels = <String, String>{};
    final fields = <String, Object?>{};
    requested.forEach((key, value) {
      final str = value?.toString() ?? '';
      if (!allowed.contains(key)) {
        fields[key] = value;
        _warn(
          key,
          'Label "$key" is not in the allow-list; it was moved into the log '
          'line. High-cardinality labels (ids, urls, messages) create one '
          'Loki stream per value. Add it to allowedLabels only if it has a '
          'small, fixed set of values.',
        );
      } else if (!_validName.hasMatch(key) || key.startsWith('__')) {
        fields[key] = value;
        _warn(key, 'Label "$key" is not a valid Loki label name.');
      } else if (str.isEmpty) {
        // Loki ignores empty labels; nothing to do.
      } else if (str.length > maxValueLength) {
        fields[key] = value;
        _warn(
          key,
          'Value of label "$key" is longer than $maxValueLength chars; it '
          'was moved into the log line.',
        );
      } else {
        labels[key] = str;
      }
    });
    return (labels: labels, fields: fields);
  }

  void _warn(String key, String message) {
    if (onWarning != null && _warned.add(key)) onWarning!(message);
  }
}
