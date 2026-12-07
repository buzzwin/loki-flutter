import 'package:logging/logging.dart';
import 'package:loki_flutter/src/handler.dart';

/// Helpers that route uncaught errors to a `package:logging` logger, and so
/// to Loki through a `LokiLogHandler`.
///
/// They complement crash reporters such as Sentry or Crashlytics: those
/// group crashes and symbolicate stacks, while Loki keeps the errors next to
/// the rest of your logs.
///
/// ```dart
/// final hooks = LokiErrorHooks();
/// FlutterError.onError = (details) {
///   hooks.onFlutterError(details);
///   FlutterError.presentError(details);
/// };
/// PlatformDispatcher.instance.onError = hooks.onPlatformError;
/// ```
class LokiErrorHooks {
  /// Creates hooks that log to [logger] (default: a logger named `error`).
  ///
  /// [platformErrorsHandled] is what [onPlatformError] returns: `true` tells
  /// Flutter the error was handled.
  LokiErrorHooks({Logger? logger, this.platformErrorsHandled = true})
      : logger = logger ?? Logger('error');

  /// Logger errors are written to.
  final Logger logger;

  /// Return value of [onPlatformError].
  final bool platformErrorsHandled;

  /// Logs a `FlutterErrorDetails`. Typed as [Object] so this package does
  /// not depend on Flutter; anything else passed in is logged as the error.
  void onFlutterError(Object details) {
    var error = details;
    StackTrace? stack;
    String? context;
    String? library;
    var silent = false;
    try {
      final d = details as dynamic;
      // Duck-typed reads of FlutterErrorDetails, since this package must
      // not import Flutter. Any mismatch lands in the catch below.
      // ignore: avoid_dynamic_calls
      error = d.exception as Object;
      // ignore: avoid_dynamic_calls, reason: see comment above.
      stack = d.stack as StackTrace?;
      // ignore: avoid_dynamic_calls, reason: see comment above.
      context = d.context?.toString();
      // ignore: avoid_dynamic_calls, reason: see comment above.
      library = d.library as String?;
      // ignore: avoid_dynamic_calls, reason: see comment above.
      silent = d.silent as bool? ?? false;
    } on Object {
      error = details;
    }
    _log(
      silent ? Level.WARNING : Level.SEVERE,
      error,
      stack,
      source: 'flutter',
      extra: {
        if (context != null && context.isNotEmpty) 'context': context,
        if (library != null) 'library': library,
      },
    );
  }

  /// Assign to `PlatformDispatcher.instance.onError`.
  bool onPlatformError(Object error, StackTrace stack) {
    _log(Level.SEVERE, error, stack, source: 'platform');
    return platformErrorsHandled;
  }

  /// Pass as the `onError` argument of `runZonedGuarded`.
  void onZoneError(Object error, StackTrace stack) =>
      _log(Level.SEVERE, error, stack, source: 'zone');

  /// Logs any error with an optional [reason].
  void recordError(
    Object error,
    StackTrace? stack, {
    String? reason,
    bool fatal = false,
  }) =>
      _log(
        fatal ? Level.SHOUT : Level.SEVERE,
        error,
        stack,
        source: 'manual',
        extra: {if (reason != null) 'reason': reason, 'fatal': fatal},
      );

  void _log(
    Level level,
    Object error,
    StackTrace? stack, {
    required String source,
    Map<String, Object?> extra = const {},
  }) {
    try {
      logger.log(
        level,
        LokiMessage(
          'Uncaught error: ${_firstLine(error)}',
          fields: {
            'source': source,
            'error_type': '${error.runtimeType}',
            ...extra,
          },
        ),
        error,
        stack,
      );
    } on Object {
      // Error reporting must never throw.
    }
  }

  static String _firstLine(Object error) {
    final s = error.toString();
    final i = s.indexOf('\n');
    return i == -1 ? s : s.substring(0, i);
  }
}
