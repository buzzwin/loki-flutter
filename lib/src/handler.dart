import 'dart:async';
import 'dart:developer' as developer;

import 'package:logging/logging.dart';
import 'package:loki_flutter/src/client.dart';
import 'package:loki_flutter/src/entry.dart';
import 'package:loki_flutter/src/event.dart';
import 'package:loki_flutter/src/label_guard.dart';
import 'package:loki_flutter/src/line_format.dart';
import 'package:loki_flutter/src/platform/platform_name.dart';
import 'package:loki_flutter/src/shipper.dart';
import 'package:loki_flutter/src/store/file_log_store.dart';
import 'package:loki_flutter/src/store/log_store.dart';

/// App lifecycle states, mirroring Flutter's `AppLifecycleState` so that the
/// core package does not depend on Flutter.
enum LokiLifecycleState {
  /// Visible and receiving input.
  resumed,

  /// Visible but not receiving input.
  inactive,

  /// Not visible (Flutter 3.13+).
  hidden,

  /// In the background; the OS may suspend the process soon.
  paused,

  /// The engine is detached; the process may be killed.
  detached,
}

/// A log message that carries Loki labels and structured fields.
///
/// Pass it as the message to a `package:logging` logger:
///
/// ```dart
/// log.info(LokiMessage('payment failed', fields: {'orderId': id}));
/// ```
///
/// [labels] still go through the label guard: keys outside the allow-list
/// end up in the log line, not in Loki labels.
class LokiMessage {
  /// Creates a message.
  const LokiMessage(
    this.message, {
    this.labels = const {},
    this.fields = const {},
  });

  /// The human-readable message.
  final String message;

  /// Requested stream labels (subject to the label guard).
  final Map<String, Object?> labels;

  /// Structured fields written into the log line.
  final Map<String, Object?> fields;

  @override
  String toString() => message;
}

/// Ships `package:logging` records to Grafana Loki.
///
/// ```dart
/// final loki = LokiLogHandler(
///   client: LokiClient(endpoint: Uri.parse('https://logs.example.com')),
///   labels: {'app': 'shop', 'env': 'prod'},
/// );
/// Logger.root.onRecord.listen(loki);
/// ```
///
/// The handler never throws into the app and never blocks: records are
/// buffered synchronously and sent from timers. Its own failures are
/// reported through `onDiagnostic` (by default `dart:developer` `log` in
/// debug builds only), never through `package:logging`, so they cannot loop.
class LokiLogHandler {
  /// Creates a handler.
  ///
  /// - [labels]: static labels added to every entry, such as `app`, `env`
  ///   and `version`.
  /// - [allowedLabels]: label keys that may reach Loki; anything else is
  ///   moved into the log line.
  /// - [store]: where unsent batches are kept; defaults to memory. Use
  ///   `FileLogStore` to keep logs across restarts.
  /// - [minLevel]: records below this level are ignored.
  /// - [addPlatformLabel]: adds `platform` (`android`, `ios`, `web`, ...)
  ///   unless [labels] already sets it.
  /// - [addLevelLabel]: adds `level` (`debug`, `info`, `warn`, `error`,
  ///   `critical`, `trace`).
  /// - [onDiagnostic]: receives the handler's own warnings and delivery
  ///   problems.
  /// - [beforeSend]: inspects, rewrites or drops each event before it is
  ///   queued; use it to redact personal data.
  LokiLogHandler({
    required LokiClient client,
    Map<String, String> labels = const {},
    Set<String> allowedLabels = LabelGuard.defaultAllowedLabels,
    LogStore? store,
    LokiOptions options = const LokiOptions(),
    this.lineFormat = LokiLineFormat.json,
    this.minLevel = Level.ALL,
    this.addPlatformLabel = true,
    this.addLevelLabel = true,
    this.beforeSend,
    this.backgroundTask,
    void Function(String message)? onDiagnostic,
  }) : _onDiagnostic = onDiagnostic ?? _defaultDiagnostic {
    labelGuard = LabelGuard(allowed: allowedLabels, onWarning: _diagnose);
    staticLabels = {
      if (addPlatformLabel) 'platform': currentPlatformName,
      ...labels,
    };
    shipper = LokiShipper(
      client: client,
      store: store,
      options: options,
      onDiagnostic: _diagnose,
    );
    // Validate static labels up front so misconfiguration is reported once,
    // at startup.
    labelGuard.apply(staticLabels);
  }

  /// Guard applied to every entry's labels.
  late final LabelGuard labelGuard;

  /// Labels requested for every entry (before the guard).
  late final Map<String, String> staticLabels;

  /// The batching and delivery engine.
  late final LokiShipper shipper;

  /// Format of the log line.
  final LokiLineFormat lineFormat;

  /// Records below this level are ignored.
  final Level minLevel;

  /// Whether a `platform` label is added.
  final bool addPlatformLabel;

  /// Whether a `level` label is added.
  final bool addLevelLabel;

  /// Called synchronously for every event that passed [minLevel], before
  /// labels are checked and the line is formatted. Return the event
  /// (changed or not) to send it, or `null` to drop it.
  ///
  /// Use it to remove personal data, secrets or noisy events. It runs on
  /// the logging call path, so keep it fast. If it throws, the entry is
  /// dropped (never sent unredacted) and a diagnostic is reported.
  ///
  /// ```dart
  /// beforeSend: (e) => e.loggerName == 'http' ? null : e.redacted(emailRe),
  /// ```
  final LokiEvent? Function(LokiEvent event)? beforeSend;

  /// Wraps the work done when the app goes to the background, so the app
  /// can ask the OS for time to finish it.
  ///
  /// iOS suspends an app seconds after it leaves the foreground, often in
  /// the middle of a push. The queue is always saved to the `LogStore`
  /// *before* sending, so with a `FileLogStore` nothing is lost (the batch
  /// is retried later), but delivery waits for the next launch. To send
  /// right away, run the work inside `UIApplication.beginBackgroundTask`
  /// through a platform channel (see the README):
  ///
  /// ```dart
  /// backgroundTask: (work) async {
  ///   final id = await channel.invokeMethod<int>('begin');
  ///   try {
  ///     await work();
  ///   } finally {
  ///     await channel.invokeMethod('end', id);
  ///   }
  /// },
  /// ```
  ///
  /// The wrapper must call `work` exactly once. If it throws, the work is
  /// run without it.
  final Future<void> Function(Future<void> Function() work)? backgroundTask;

  bool _warnedMemoryStore = false;

  /// Entries dropped by [beforeSend] (returned `null` or threw).
  int droppedByBeforeSend = 0;

  final void Function(String message) _onDiagnostic;
  bool _handling = false;

  /// Handles a log record; pass the handler to `Logger.onRecord.listen`.
  void call(LogRecord record) {
    if (record.level < minLevel) return;
    // Listeners run in the zone that called listen(), so check the zone the
    // record was logged from to catch records produced by our own sends.
    if (record.zone?[lokiInternalZoneKey] == true) return;
    final fields = <String, Object?>{};
    var labels = const <String, Object?>{};
    final object = record.object;
    if (object is LokiMessage) {
      labels = object.labels;
      fields.addAll(object.fields);
    } else if (object is Map) {
      object.forEach((k, v) => fields['$k'] = v);
    }
    log(
      record.message,
      level: record.level,
      time: record.time,
      loggerName: record.loggerName,
      labels: labels,
      fields: fields,
      error: record.error,
      stackTrace: record.stackTrace,
    );
  }

  /// Listens to [logger] (the root logger by default).
  StreamSubscription<LogRecord> attach([Logger? logger]) =>
      (logger ?? Logger.root).onRecord.listen(call);

  /// Logs directly, without `package:logging`. Never throws.
  void log(
    String message, {
    Level level = Level.INFO,
    DateTime? time,
    String loggerName = '',
    Map<String, Object?> labels = const {},
    Map<String, Object?> fields = const {},
    Object? error,
    StackTrace? stackTrace,
  }) {
    // Drop records produced by our own send path, and re-entrant calls.
    if (_handling || isInsideLokiInternals) return;
    _handling = true;
    try {
      var event = LokiEvent(
        message: message,
        level: level,
        time: time ?? DateTime.now(),
        loggerName: loggerName,
        labels: labels,
        fields: fields,
        error: error?.toString(),
        stackTrace: stackTrace?.toString(),
      );
      final hook = beforeSend;
      if (hook != null) {
        final LokiEvent? result;
        try {
          result = hook(event);
        } on Object catch (e) {
          droppedByBeforeSend++;
          _diagnose('beforeSend threw, entry dropped: $e');
          return;
        }
        if (result == null) {
          droppedByBeforeSend++;
          return;
        }
        event = result;
      }
      final guarded = labelGuard.apply({
        ...staticLabels,
        if (addLevelLabel) 'level': lokiLevelName(event.level),
        ...event.labels,
      });
      final allFields = <String, Object?>{
        if (event.loggerName.isNotEmpty) 'logger': event.loggerName,
        ...guarded.fields,
        ...event.fields,
        if (!addLevelLabel) 'level': lokiLevelName(event.level),
        if (event.error != null) 'error': event.error,
        if (event.stackTrace != null) 'stack': event.stackTrace,
      };
      shipper.add(
        LokiEntry(
          timestamp: event.time.toUtc(),
          line: buildLine(event.message, allFields),
          labels: guarded.labels,
        ),
      );
    } on Object catch (e) {
      _diagnose('could not handle log record: $e');
    } finally {
      _handling = false;
    }
  }

  /// Formats a line, enforcing `LokiOptions.maxFieldLength` and
  /// `LokiOptions.maxLineBytes`.
  ///
  /// Strings longer than `maxFieldLength` are cut with a
  /// `…[truncated N chars]` marker and the line gets `truncated: true`. If
  /// the line is still over `maxLineBytes` (for example because of a huge
  /// map field), it is replaced by a short line that keeps the start of the
  /// message, `logger`, `level`, `truncated: true` and `original_bytes`.
  /// Either way the line stays valid JSON or logfmt.
  String buildLine(String message, Map<String, Object?> fields) {
    final options = shipper.options;
    var truncated = false;
    String cut(String s, int max) {
      if (s.length <= max) return s;
      truncated = true;
      var end = max;
      final last = s.codeUnitAt(end - 1);
      if (last >= 0xD800 && last <= 0xDBFF) end--; // keep surrogate pairs
      return '${s.substring(0, end)}…[truncated ${s.length - end} chars]';
    }

    final max = options.maxFieldLength;
    final msg = cut(message, max);
    final cutFields = <String, Object?>{
      for (final e in fields.entries)
        e.key: e.value is String ? cut(e.value! as String, max) : e.value,
    };
    if (truncated) cutFields['truncated'] = true;
    final line = lineFormat.format(msg, cutFields);
    final bytes = utf8Length(line);
    if (bytes <= options.maxLineBytes) return line;

    // Still too big: fall back to a line that is small by construction.
    final keep = (options.maxLineBytes ~/ 8).clamp(16, 1024);
    return lineFormat.format(cut(message, keep), {
      for (final k in const ['logger', 'level'])
        if (fields[k] is String) k: cut(fields[k]! as String, 128),
      'truncated': true,
      'original_bytes': bytes,
    });
  }

  /// Flushes buffered entries and tries to send them.
  Future<void> flush() => shipper.flush();

  /// Call from a Flutter `WidgetsBindingObserver.didChangeAppLifecycleState`.
  ///
  /// Going to the background persists the queue and makes a send attempt;
  /// returning to the foreground retries immediately instead of waiting for
  /// the backoff timer.
  Future<void> handleLifecycle(LokiLifecycleState state) async {
    switch (state) {
      case LokiLifecycleState.resumed:
        await shipper.retryNow();
      case LokiLifecycleState.paused:
      case LokiLifecycleState.hidden:
      case LokiLifecycleState.detached:
        await _onBackground();
      case LokiLifecycleState.inactive:
        break;
    }
  }

  Future<void> _onBackground() async {
    final store = shipper.store;
    if (!_warnedMemoryStore &&
        store is MemoryLogStore &&
        store is! FileLogStore) {
      _warnedMemoryStore = true;
      _diagnose(
        'app went to the background with an in-memory LogStore: unsent logs '
        'are lost if the OS kills the app. Use FileLogStore to keep them.',
      );
    }
    // Save first: it is fast and local, so the queue is safe even if the
    // OS suspends the process before or during the network request.
    await shipper.persist();
    final wrapper = backgroundTask;
    if (wrapper == null) {
      await shipper.flush();
      return;
    }
    var ran = false;
    Future<void> work() async {
      if (ran) return;
      ran = true;
      await shipper.flush();
    }

    try {
      await wrapper(work);
    } on Object catch (e) {
      _diagnose('backgroundTask failed, flushing without it: $e');
    }
    if (!ran) await work();
  }

  /// Flushes, makes a final delivery attempt and stops timers. Unsent
  /// entries stay in the store. Does not close the [LokiClient].
  Future<void> close() => shipper.close();

  void _diagnose(String message) {
    try {
      _onDiagnostic(message);
    } on Object {
      // Never let a diagnostic callback break logging.
    }
  }

  static void _defaultDiagnostic(String message) {
    var debug = false;
    assert(debug = true, 'only true in debug builds');
    if (debug) developer.log(message, name: 'loki_flutter');
  }
}

/// Maps a `package:logging` level to a level name Grafana recognises.
String lokiLevelName(Level level) {
  final v = level.value;
  if (v < Level.FINE.value) return 'trace';
  if (v < Level.INFO.value) return 'debug';
  if (v < Level.WARNING.value) return 'info';
  if (v < Level.SEVERE.value) return 'warn';
  if (v < Level.SHOUT.value) return 'error';
  return 'critical';
}
