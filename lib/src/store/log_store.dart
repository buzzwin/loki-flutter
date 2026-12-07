import 'package:loki_flutter/src/entry.dart';

/// Persists batches that have not been delivered yet, so logs survive app
/// restarts and periods without network.
///
/// The sender keeps the queue in memory and calls [save] with the full
/// queue whenever it changes, so implementations only need to store and
/// return a snapshot. Implementations should not throw; errors are caught
/// and reported as diagnostics, never surfaced to the app.
abstract interface class LogStore {
  /// Returns the saved batches, oldest first. Returns an empty list when
  /// nothing was saved or the data cannot be read.
  Future<List<LokiBatch>> load();

  /// Replaces the saved batches with [batches].
  Future<void> save(List<LokiBatch> batches);
}

/// A [LogStore] that keeps batches in memory only. Unsent logs are lost
/// when the process exits. This is the default.
class MemoryLogStore implements LogStore {
  List<Map<String, Object?>> _data = const [];

  @override
  Future<List<LokiBatch>> load() async =>
      [for (final b in _data) LokiBatch.fromJson(b)];

  @override
  Future<void> save(List<LokiBatch> batches) async {
    _data = [for (final b in batches) b.toJson()];
  }
}
