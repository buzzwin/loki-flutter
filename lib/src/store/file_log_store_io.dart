import 'dart:convert';
import 'dart:io';

import 'package:loki_flutter/src/entry.dart';
import 'package:loki_flutter/src/store/log_store.dart';

/// A [LogStore] backed by a JSON file.
///
/// Writes go to a temporary file that is then renamed over [path], so a
/// crash mid-write never leaves a half-written queue. A file that cannot be
/// parsed is discarded.
///
/// In Flutter apps, put the file in the application support or cache
/// directory (for example from `path_provider`).
class FileLogStore implements LogStore {
  /// Creates a store that writes to [path].
  FileLogStore(this.path);

  /// Path of the queue file.
  final String path;

  /// Whether batches are really written to disk on this platform.
  static bool get isSupported => true;

  Future<void> _pending = Future.value();

  @override
  Future<List<LokiBatch>> load() async {
    await _pending;
    final file = File(path);
    try {
      if (!file.existsSync()) return [];
      final decoded = jsonDecode(await file.readAsString());
      return [
        for (final b in decoded as List<Object?>)
          LokiBatch.fromJson(b! as Map<String, Object?>),
      ];
    } on Object {
      try {
        await file.delete();
      } on Object {
        // Ignore: nothing else we can do.
      }
      return [];
    }
  }

  @override
  Future<void> save(List<LokiBatch> batches) {
    final json = jsonEncode([for (final b in batches) b.toJson()]);
    return _pending = _pending.then((_) => _write(json));
  }

  Future<void> _write(String json) async {
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      final tmp = File('$path.tmp');
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(path);
    } on Object {
      // Persisting is best effort; the in-memory queue still holds the data.
    }
  }
}
