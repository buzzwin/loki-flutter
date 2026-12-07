import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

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
/// Prefer one file per isolate. If two stores do share a path (two
/// handlers, or a background isolate running the same setup code), they do
/// not overwrite each other: the store that loaded last owns the file
/// (recorded in `path.owner`), and the other one notices before its next
/// save, switches to its own `path.<id>.sidecar` file and reports it
/// through [onWarning]. The next store to load the path adopts sidecar
/// files. An entry may then be sent twice, which Loki ignores as a
/// duplicate.
///
/// In Flutter apps, put the file in the application support or cache
/// directory (for example from `path_provider`).
class FileLogStore implements LogStore {
  /// Creates a store that writes to [path].
  FileLogStore(this.path, {this.onWarning})
      : _token = _newToken(),
        _target = path;

  /// Path of the queue file.
  final String path;

  /// Whether batches are really written to disk on this platform.
  static bool get isSupported => true;

  /// Called once if another store takes over [path].
  final void Function(String message)? onWarning;

  final String _token;
  String _target;
  bool _claimed = false;
  bool _displaced = false;

  Future<void> _pending = Future.value();
  final Map<String, _Encoded> _cache = {};

  /// Whether another store took over [path] and this one now writes to its
  /// own sidecar file.
  bool get isDisplaced => _displaced;

  File get _ownerFile => File('$path.owner');

  static String _newToken() {
    final r = Random();
    return List.generate(4, (_) => r.nextInt(1 << 16).toRadixString(16)).join();
  }

  Future<void> _claim() async {
    _claimed = true;
    try {
      await File(path).parent.create(recursive: true);
      await _ownerFile.writeAsString(_token, flush: true);
    } on Object {
      // Without an owner file we just cannot detect sharing.
    }
  }

  /// Whether this store still owns [path]; switches to a sidecar if not.
  Future<void> _checkOwnership() async {
    if (_displaced) return;
    if (!_claimed) {
      await _claim();
      return;
    }
    String? owner;
    try {
      owner = await _ownerFile.readAsString();
    } on Object {
      return; // Unknown: keep writing to the main file.
    }
    if (owner.trim() == _token) return;
    _displaced = true;
    _target = '$path.$_token.sidecar';
    try {
      onWarning?.call(
        'Another FileLogStore took over $path (shared between isolates or '
        'handlers?). This one now writes to $_target. Use a separate path '
        'per isolate.',
      );
    } on Object {
      // Never let a callback break persistence.
    }
  }

  /// Batches encoded by the last [save] call (for tests and diagnostics).
  int lastEncodedCount = 0;

  @override
  Future<List<LokiBatch>> load() async {
    await _pending;
    await _claim();
    final batches = <LokiBatch>[
      ...await _readOrDiscard(File(path)),
      for (final sidecar in _sidecars()) ...await _adopt(sidecar),
    ];
    for (final b in batches) {
      _cache[b.id] = _Encoded(b.attempts, b.entries.length, null);
    }
    return batches;
  }

  /// Sidecar files left by stores that were displaced from [path].
  List<File> _sidecars() {
    try {
      final file = File(path);
      final prefix = '${file.uri.pathSegments.last}.';
      return [
        for (final e in file.parent.listSync())
          if (e is File &&
              e.uri.pathSegments.last.startsWith(prefix) &&
              e.path.endsWith('.sidecar'))
            e,
      ];
    } on Object {
      return const [];
    }
  }

  Future<List<LokiBatch>> _adopt(File sidecar) async {
    final batches = await _readOrDiscard(sidecar);
    try {
      if (sidecar.existsSync()) await sidecar.delete();
    } on Object {
      // Ignore; it will be adopted again later (duplicates are harmless).
    }
    return batches;
  }

  /// Reads a queue file. A missing file is empty; a corrupt one is deleted.
  static Future<List<LokiBatch>> _readOrDiscard(File file) async {
    if (!file.existsSync()) return [];
    final filePath = file.path; // Capture only the path: sendable.
    try {
      try {
        return await Isolate.run(() => _decode(filePath));
      } on FormatException {
        rethrow;
        // A file with the wrong shape is corrupt data, not a bug here.
        // ignore: avoid_catching_errors
      } on TypeError {
        rethrow;
      } on Object {
        // Isolates unavailable or failed for another reason: decode here.
        return await _decode(filePath);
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
      await _checkOwnership();
      final target = _target;
      await File(target).parent.create(recursive: true);
      final tmp = File('$target.$_token.tmp');
      sink = tmp.openWrite()..write('[');
      for (var i = 0; i < chunks.length; i++) {
        if (i > 0) sink.write(',');
        sink.write(chunks[i]);
      }
      sink.write(']');
      await sink.flush();
      await sink.close();
      sink = null;
      await tmp.rename(target);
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
