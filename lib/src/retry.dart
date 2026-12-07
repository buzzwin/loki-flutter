import 'dart:math' as math;

/// Exponential backoff with jitter for retrying failed pushes.
///
/// The delay before retry number `n` (0-based) is
/// `min(maxDelay, initialDelay * multiplier^n)`, then reduced by a random
/// fraction of up to [jitter] so that many devices coming back online do not
/// retry in lockstep.
class RetryPolicy {
  /// Creates a retry policy.
  const RetryPolicy({
    this.initialDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(minutes: 5),
    this.multiplier = 2,
    this.jitter = 0.5,
    this.maxAttempts,
  })  : assert(multiplier >= 1, 'multiplier must be >= 1'),
        assert(jitter >= 0 && jitter <= 1, 'jitter must be within [0, 1]');

  /// Delay before the first retry.
  final Duration initialDelay;

  /// Upper bound for any single delay.
  final Duration maxDelay;

  /// Growth factor between consecutive delays.
  final double multiplier;

  /// Fraction of the delay that is randomised, from 0 (none) to 1 (full
  /// jitter).
  final double jitter;

  /// Attempts after which a batch is dropped, or `null` to keep retrying
  /// until the queue cap evicts it.
  final int? maxAttempts;

  /// The delay before retry number [attempt] (0-based).
  ///
  /// When the server sent a `Retry-After` value, pass it as [retryAfter]:
  /// the result is never shorter than it (but still capped at [maxDelay]).
  Duration delayFor(int attempt, {math.Random? random, Duration? retryAfter}) {
    final rng = random ?? _random;
    final capMicros = maxDelay.inMicroseconds;
    final exp = initialDelay.inMicroseconds *
        math.pow(multiplier, math.max(0, attempt)).toDouble();
    final base = math.min(exp, capMicros.toDouble());
    final jittered = base * (1 - jitter * rng.nextDouble());
    var micros = jittered.round();
    if (retryAfter != null && retryAfter.inMicroseconds > micros) {
      micros = math.min(retryAfter.inMicroseconds, capMicros);
    }
    return Duration(microseconds: micros);
  }

  /// Whether a batch that has failed [attempts] times should be dropped.
  bool shouldGiveUp(int attempts) =>
      maxAttempts != null && attempts >= maxAttempts!;

  static final math.Random _random = math.Random();
}
