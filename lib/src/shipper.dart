import 'dart:async';
import 'dart:math' as math;

import 'package:loki_flutter/src/client.dart';
import 'package:loki_flutter/src/entry.dart';
import 'package:loki_flutter/src/retry.dart';
import 'package:loki_flutter/src/store/log_store.dart';

/// Zone key set while the shipper is sending, so log records produced by
/// its own work (for example by an HTTP client that logs) are ignored
/// instead of feeding back into the queue.
const Object lokiInternalZoneKey = #lokiFlutterInternal;

/// Whether the current code runs inside the shipper's own send loop.
bool get isInsideLokiInternals => Zone.current[lokiInternalZoneKey] == true;

/// Batching, queueing and delivery options.
class LokiOptions {
  /// Creates options.
  const LokiOptions({
    this.batchSize = 100,
    this.flushInterval = const Duration(seconds: 5),
    this.maxQueuedEntries = 10000,
    this.retry = const RetryPolicy(),
    this.maxBatchBytes = 1024 * 1024,
    this.maxLineBytes = 64 * 1024,
    this.maxFieldLength = 16 * 1024,
    this.maxEntryAge = const Duration(days: 7),
  })  : assert(batchSize > 0, 'batchSize must be > 0'),
        assert(
          maxLineBytes <= maxBatchBytes,
          'maxLineBytes must be <= maxBatchBytes',
        ),
        assert(maxFieldLength > 0, 'maxFieldLength must be > 0'),
        assert(maxQueuedEntries > 0, 'maxQueuedEntries must be > 0');

  /// Entries buffered before a flush is triggered.
  final int batchSize;

  /// Buffered entries are flushed at least this often.
  final Duration flushInterval;

  /// Maximum entries kept (buffer plus unsent batches). When exceeded, the
  /// oldest entries are dropped.
  final int maxQueuedEntries;

  /// Backoff used after a retryable failure.
  final RetryPolicy retry;

  /// Approximate upper bound for one push request body. A batch is cut
  /// early when it would exceed this. Keep it well below your Loki or
  /// gateway request limit (Loki's default ingestion burst is a few MB).
  final int maxBatchBytes;

  /// Largest log line `LokiLogHandler` produces, in UTF-8 bytes. Loki
  /// rejects lines over its `max_line_size` (256 KB by default). Lines that
  /// are still too long after [maxFieldLength] truncation are replaced by a
  /// short line with `truncated: true` and `original_bytes`.
  final int maxLineBytes;

  /// Longest string (message, error, stack trace or string field), in
  /// characters, before `LokiLogHandler` truncates it with a marker.
  final int maxFieldLength;

  /// Entries older than this are dropped before sending, because Loki
  /// rejects them (`reject_old_samples_max_age`, 7 days by default). Match
  /// it to your Loki config, or set `null` to send everything.
  final Duration? maxEntryAge;
}

/// Buffers entries, groups them into batches, persists unsent batches and
/// delivers them with retries. Every public method is safe to call from app
/// code: none of them throws.
class LokiShipper {
  /// Creates a shipper and starts its flush timer.
  LokiShipper({
    required this.client,
    LogStore? store,
    this.options = const LokiOptions(),
    void Function(String message)? onDiagnostic,
    math.Random? random,
  })  : store = store ?? MemoryLogStore(),
        _diagnostic = onDiagnostic,
        _random = random {
    _ready = _restore();
    _flushTimer = Timer.periodic(
      options.flushInterval,
      (_) => unawaited(flush()),
    );
  }

  /// Client used for delivery.
  final LokiClient client;

  /// Where unsent batches are persisted.
  final LogStore store;

  /// Batching and retry options.
  final LokiOptions options;

  final void Function(String message)? _diagnostic;
  final math.Random? _random;

  late final Future<void> _ready;
  Timer? _flushTimer;
  Timer? _retryTimer;
  Future<void>? _draining;
  Future<void>? _saving;
  bool _dirty = false;
  List<LokiEntry> _buffer = [];
  int _bufferBytes = 0;
  final List<LokiBatch> _queue = [];
  bool _closed = false;
  bool _failing = false;
  bool _droppingForCap = false;
  int _seq = 0;

  /// Entries dropped because the queue was full, since creation.
  int droppedForCap = 0;

  /// Batches dropped because Loki rejected them or retries ran out.
  int droppedBatches = 0;

  /// Entries dropped because they were older than `maxEntryAge`.
  int droppedTooOld = 0;

  /// Rejected batches that were split to isolate bad entries.
  int splitBatches = 0;

  /// Completed `LogStore.save` calls, since creation.
  int saveCount = 0;

  /// Entries buffered or queued but not yet delivered.
  int get pendingEntries =>
      _buffer.length + _queue.fold(0, (n, b) => n + b.entries.length);

  /// Whether a retry is scheduled after a failure.
  bool get isBackingOff => _retryTimer != null;

  /// Adds an entry. Never throws and never blocks.
  void add(LokiEntry entry) {
    if (_closed) return;
    try {
      _buffer.add(entry);
      _bufferBytes += entry.sizeEstimate;
      _enforceCap();
      if (_buffer.length >= options.batchSize ||
          _bufferBytes >= options.maxBatchBytes) {
        unawaited(flush());
      }
    } on Object catch (e) {
      _diag('add failed: $e');
    }
  }

  /// Moves buffered entries into a batch, persists the queue and, unless a
  /// retry is pending, tries to send.
  Future<void> flush() async {
    try {
      await _ready;
      _cutBatch();
      await _persist();
      if (_retryTimer == null) await _drain();
    } on Object catch (e) {
      _diag('flush failed: $e');
    }
  }

  /// Persists everything without sending; use when the app is about to be
  /// suspended and network work may not finish.
  Future<void> persist() async {
    try {
      await _ready;
      _cutBatch();
      await _persist();
    } on Object catch (e) {
      _diag('persist failed: $e');
    }
  }

  /// Cancels any pending backoff and tries to send now, for example when
  /// the app returns to the foreground.
  Future<void> retryNow() async {
    _retryTimer?.cancel();
    _retryTimer = null;
    await flush();
  }

  /// Stops timers, flushes and makes one delivery attempt. Entries that
  /// could not be sent remain in the store for the next start.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _flushTimer?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;
    await flush();
    await _saving;
  }

  Future<void> _restore() async {
    try {
      final stored = await store.load();
      _queue.insertAll(0, stored);
      _enforceCap();
    } on Object catch (e) {
      _diag('could not load stored batches: $e');
    }
  }

  /// Moves the buffer into batches of at most `batchSize` entries and
  /// about `maxBatchBytes` bytes (a single larger entry gets its own batch).
  void _cutBatch() {
    if (_buffer.isEmpty) return;
    var current = <LokiEntry>[];
    var bytes = 0;
    void close() {
      if (current.isEmpty) return;
      final id = '${DateTime.now().microsecondsSinceEpoch}-${_seq++}';
      _queue.add(LokiBatch(id: id, entries: current));
      current = [];
      bytes = 0;
    }

    for (final e in _buffer) {
      if (current.length >= options.batchSize ||
          (current.isNotEmpty &&
              bytes + e.sizeEstimate > options.maxBatchBytes)) {
        close();
      }
      current.add(e);
      bytes += e.sizeEstimate;
    }
    close();
    _buffer = [];
    _bufferBytes = 0;
  }

  void _enforceCap() {
    var excess = pendingEntries - options.maxQueuedEntries;
    if (excess <= 0) {
      _droppingForCap = false;
      return;
    }
    if (!_droppingForCap) {
      _droppingForCap = true;
      _diag(
        'queue is full (${options.maxQueuedEntries} entries); dropping the '
        'oldest entries',
      );
    }
    droppedForCap += excess;
    while (excess > 0 && _queue.isNotEmpty) {
      final oldest = _queue.first;
      if (oldest.entries.length <= excess) {
        excess -= oldest.entries.length;
        _queue.removeAt(0);
      } else {
        oldest.entries.removeRange(0, excess);
        excess = 0;
      }
    }
    if (excess > 0) {
      _buffer.removeRange(0, excess);
      _bufferBytes = _buffer.fold<int>(0, (n, e) => n + e.sizeEstimate);
    }
  }

  /// Requests a save of the current queue. Saves are coalesced: at most one
  /// runs at a time, and the returned future completes once a save that
  /// includes the current state has finished. While the send loop drains a
  /// backlog, many changes collapse into a few saves instead of one per
  /// batch.
  Future<void> _persist() {
    _dirty = true;
    return _saving ??= _saveLoop().whenComplete(() => _saving = null);
  }

  Future<void> _saveLoop() async {
    while (_dirty) {
      _dirty = false;
      try {
        await store.save(List.of(_queue));
        saveCount++;
      } on Object catch (e) {
        _diag('could not persist queue: $e');
      }
    }
  }

  Future<void> _drain() {
    return _draining ??= runZoned(
      _drainLoop,
      zoneValues: {lokiInternalZoneKey: true},
    ).whenComplete(() => _draining = null);
  }

  Future<void> _drainLoop() async {
    while (_queue.isNotEmpty && _retryTimer == null) {
      final batch = _queue.first;
      _dropTooOld(batch);
      if (batch.entries.isEmpty) {
        _queue.remove(batch);
        continue;
      }
      final result = await client.push(List.of(batch.entries));
      if (result.success) {
        _queue.remove(batch);
        if (_failing) {
          _failing = false;
          _diag('delivery recovered');
        }
      } else if (!result.retryable &&
          batch.entries.length > 1 &&
          _splitStatuses.contains(result.statusCode)) {
        // One bad entry (too old, too long, out of order) or a body that is
        // too large: split and retry each half, so only the bad entries
        // are dropped. Loki ignores exact duplicates, so re-sending entries
        // it already accepted is harmless.
        final mid = batch.entries.length ~/ 2;
        final index = _queue.indexOf(batch);
        if (index != -1) {
          _queue
            ..removeAt(index)
            ..insertAll(index, [
              LokiBatch(
                id: '${batch.id}a',
                entries: batch.entries.sublist(0, mid),
              ),
              LokiBatch(
                id: '${batch.id}b',
                entries: batch.entries.sublist(mid),
              ),
            ]);
        }
        if (splitBatches++ == 0) {
          _diag('Loki rejected a batch (${result.error}); splitting it to '
              'drop only the bad entries');
        }
      } else if (!result.retryable) {
        _queue.remove(batch);
        droppedBatches++;
        _diag('Loki rejected a batch, dropping it: ${result.error}');
      } else {
        batch.attempts++;
        if (!_failing) {
          _failing = true;
          _diag('delivery failing, will retry with backoff: ${result.error}');
        }
        if (options.retry.shouldGiveUp(batch.attempts)) {
          _queue.remove(batch);
          droppedBatches++;
          _diag('giving up on a batch after ${batch.attempts} attempts');
        } else {
          if (!_closed) _scheduleRetry(batch.attempts - 1, result.retryAfter);
          unawaited(_persist());
          return;
        }
      }
      // Not awaited: sending continues while the save runs, and saves
      // requested meanwhile are coalesced.
      unawaited(_persist());
    }
  }

  static const _splitStatuses = {400, 413, 422};

  void _dropTooOld(LokiBatch batch) {
    final maxAge = options.maxEntryAge;
    if (maxAge == null) return;
    final cutoff = DateTime.now().subtract(maxAge);
    final before = batch.entries.length;
    batch.entries.removeWhere((e) => e.timestamp.isBefore(cutoff));
    final dropped = before - batch.entries.length;
    if (dropped > 0) {
      if (droppedTooOld == 0) {
        _diag('dropping entries older than $maxAge; Loki would reject them');
      }
      droppedTooOld += dropped;
    }
  }

  void _scheduleRetry(int attempt, Duration? retryAfter) {
    final delay = options.retry.delayFor(
      attempt,
      random: _random,
      retryAfter: retryAfter,
    );
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(flush());
    });
  }

  void _diag(String message) {
    try {
      _diagnostic?.call(message);
    } on Object {
      // A diagnostic callback must never break logging.
    }
  }
}
