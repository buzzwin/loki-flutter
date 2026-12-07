import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:loki_flutter/src/entry.dart';
import 'package:loki_flutter/src/store/log_store.dart';

/// A [LogStore] backed by a JSON file.
///
/// Built to stay cheap on the UI isolate even with a large backlog:
///
/// - each batch is JSON-encoded once and cached; a save only encodes
///   batches that are new or changed (retry count, trimmed by the cap),
/// - the file is streamed out chunk by chunk, never built as one string,
/// - the file is decoded on a background isolate when loading.
///
/// Writes go to a temporary file that is then renamed over [path], so a
/// crash mid-write never leaves a half-written queue. A file that cannot be
/// parsed is discarded.
///
/// Use one file per isolate: two isolates sharing a path overwrite each
/// other. In Flutter apps, put the file in the application support or cache
/// directory (for example from `path_provider`).
class FileLogStore implements LogStore {
  /// Creates a store that writes to [path].
  FileLogStore(this.path);

  /// Path of the queue file.
  final String path;

  /// Whether batches are really written to disk on this platform.
  static bool get isSupported => true;

  Future<void> _pending = Future.value();
  final Map<String, _Encoded> _cache = {};

  /// Batches encoded by the last [save] call (for tests and diagnostics).
  int lastEncodedCount = 0;

  @override
  Future<List<LokiBatch>> load() async {
    await _pending;
    final file = File(path);
    if (!file.existsSync()) return [];
    final filePath = path; // Capture only the path: `this` is not sendable.
    List<LokiBatch> batches;
    try {
      try {
        batches = await Isolate.run(() => _decode(filePath));
      } on FormatException {
        rethrow;
        // A file with the wrong shape is corrupt data, not a bug here.
        // ignore: avoid_catching_errors
      } on TypeError {
        rethrow;
      } on Object {
        // Isolates unavailable or failed for another reason: decode here.
        batches = await _decode(filePath);
      }
    } on Object {
      // Unreadable or corrupt: start fresh rather than fail forever.
      try {
        await file.delete();
      } on Object {
        // Ignore: nothing else we can do.
      }
      return [];
    }
    for (final b in batches) {
      _cache[b.id] = _Encoded(b.attempts, b.entries.length, null);
    }
    return batches;
  }

  @override
  Future<void> save(List<LokiBatch> batches) {
    // Encode on the caller's turn so later mutations of the batches cannot
    // race with the write.
    final chunks = _encode(batches);
    return _pending = _pending.then((_) => _write(chunks));
  }

  List<String> _encode(List<LokiBatch> batches) {
    var encoded = 0;
    final live = <String>{};
    final chunks = <String>[];
    for (final b in batches) {
      live.add(b.id);
      var cached = _cache[b.id];
      if (cached == null ||
          cached.json == null ||
          cached.attempts != b.attempts ||
          cached.length != b.entries.length) {
        cached = _Encoded(
          b.attempts,
          b.entries.length,
          jsonEncode(b.toJson()),
        );
        _cache[b.id] = cached;
        encoded++;
      }
      chunks.add(cached.json!);
    }
    _cache.removeWhere((id, _) => !live.contains(id));
    lastEncodedCount = encoded;
    return chunks;
  }

  Future<void> _write(List<String> chunks) async {
    IOSink? sink;
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      final tmp = File('$path.tmp');
      sink = tmp.openWrite()..write('[');
      for (var i = 0; i < chunks.length; i++) {
        if (i > 0) sink.write(',');
        sink.write(chunks[i]);
      }
      sink.write(']');
      await sink.flush();
      await sink.close();
      sink = null;
      await tmp.rename(path);
    } on Object {
      // Persisting is best effort; the in-memory queue still holds the data.
      try {
        await sink?.close();
      } on Object {
        // Ignore.
      }
    }
  }
}

class _Encoded {
  _Encoded(this.attempts, this.length, this.json);
  final int attempts;
  final int length;
  final String? json;
}

Future<List<LokiBatch>> _decode(String path) async {
  final decoded = jsonDecode(await File(path).readAsString());
  return [
    for (final b in decoded as List<Object?>)
      LokiBatch.fromJson(b! as Map<String, Object?>),
  ];
}
