/// A single log line ready to be pushed to Loki.
///
/// [labels] must already have passed the label guard: they become Loki
/// stream labels as-is.
class LokiEntry {
  /// Creates an entry.
  LokiEntry({
    required this.timestamp,
    required this.line,
    Map<String, String> labels = const {},
  }) : labels = Map.unmodifiable(labels);

  /// Restores an entry from [toJson] output.
  factory LokiEntry.fromJson(Map<String, Object?> json) {
    return LokiEntry(
      timestamp: DateTime.fromMicrosecondsSinceEpoch(
        (json['ts']! as num).toInt(),
        isUtc: true,
      ),
      line: json['line']! as String,
      labels: (json['labels'] as Map<String, Object?>? ?? const {}).map(
        (k, v) => MapEntry(k, v.toString()),
      ),
    );
  }

  /// When the event happened.
  final DateTime timestamp;

  /// The log line, already formatted.
  final String line;

  /// Stream labels for this entry.
  final Map<String, String> labels;

  /// Timestamp in nanoseconds since the epoch, as Loki expects it.
  String get timestampNanos => '${timestamp.microsecondsSinceEpoch}000';

  /// Approximate size of this entry in a push request, in bytes: the UTF-8
  /// length of the line plus its labels and fixed JSON overhead.
  late final int sizeEstimate = utf8Length(line) +
      labels.entries
          .fold<int>(0, (n, e) => n + e.key.length + e.value.length + 6) +
      32;

  /// A stable key identifying this entry's label set.
  String get streamKey {
    final keys = labels.keys.toList()..sort();
    return keys.map((k) => '$k=${labels[k]}').join('\u0000');
  }

  /// JSON used for persistence in a `LogStore`.
  Map<String, Object?> toJson() => {
        'ts': timestamp.microsecondsSinceEpoch,
        'line': line,
        'labels': labels,
      };
}

/// Number of bytes [s] takes in UTF-8, computed without encoding it.
int utf8Length(String s) {
  var bytes = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x80) {
      bytes += 1;
    } else if (c < 0x800) {
      bytes += 2;
    } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
      // Surrogate pair: one 4-byte code point.
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/// A group of entries sent to Loki in a single push request.
class LokiBatch {
  /// Creates a batch.
  LokiBatch({required this.id, required this.entries, this.attempts = 0});

  /// Restores a batch from [toJson] output.
  factory LokiBatch.fromJson(Map<String, Object?> json) {
    return LokiBatch(
      id: json['id']! as String,
      attempts: (json['attempts'] as num? ?? 0).toInt(),
      entries: [
        for (final e in json['entries']! as List<Object?>)
          LokiEntry.fromJson(e! as Map<String, Object?>),
      ],
    );
  }

  /// Unique id of this batch.
  final String id;

  /// The entries, oldest first.
  final List<LokiEntry> entries;

  /// How many failed send attempts this batch has had.
  int attempts;

  /// JSON used for persistence in a `LogStore`.
  Map<String, Object?> toJson() => {
        'id': id,
        'attempts': attempts,
        'entries': [for (final e in entries) e.toJson()],
      };
}
