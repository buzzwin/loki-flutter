import 'package:loki_flutter/src/store/log_store.dart';

/// A [LogStore] backed by a JSON file.
///
/// File storage needs `dart:io`. On platforms without it (the web) this
/// class falls back to keeping batches in memory; check [isSupported].
class FileLogStore extends MemoryLogStore {
  /// Creates a store that would write to [path]. On this platform it keeps
  /// batches in memory instead.
  FileLogStore(this.path, {this.onWarning});

  /// Path of the queue file.
  final String path;

  /// Never called here: nothing is shared without a file.
  final void Function(String message)? onWarning;

  /// Always `false` here.
  bool get isDisplaced => false;

  /// Whether batches are really written to disk on this platform.
  static bool get isSupported => false;

  /// Batches encoded by the last save; always 0 here, since nothing is
  /// encoded when keeping batches in memory.
  int get lastEncodedCount => 0;
}
