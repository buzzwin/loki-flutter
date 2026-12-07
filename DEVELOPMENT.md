# Developer guide

How `loki_flutter` is built, the rules it must keep, and how to test and
release it. For contribution etiquette see [CONTRIBUTING.md](CONTRIBUTING.md);
for using the package see [README.md](README.md).

## Contents

1. [Setup](#setup)
2. [Repository layout](#repository-layout)
3. [How a log line travels](#how-a-log-line-travels)
4. [Invariants](#invariants)
5. [Components](#components)
6. [Testing](#testing)
7. [Running against a real Loki](#running-against-a-real-loki)
8. [Extending the package](#extending-the-package)
9. [Release checklist](#release-checklist)
10. [Gotchas](#gotchas)

## Setup

You need the Dart SDK (3.6 or newer) for the package and Flutter only for
`example/`. Docker is optional, for a local Loki.

```sh
dart pub get
dart format .
dart analyze --fatal-infos
dart test               # VM
dart test -p chrome     # web (needs Chrome)
```

For the example: `cd example && flutter pub get && flutter analyze`.

## Repository layout

```
lib/
  loki_flutter.dart          The only public library. Every public name is
                             exported here with an explicit `show`.
  src/
    entry.dart               LokiEntry, LokiBatch (+ JSON for persistence)
    client.dart              LokiClient, LokiPushResult, payload encoding,
                             status classification
    label_guard.dart         LabelGuard: label allow-list
    line_format.dart         LokiLineFormat: json / logfmt line rendering
    retry.dart               RetryPolicy: exponential backoff + jitter
    shipper.dart             LokiShipper, LokiOptions: buffer, queue, cap,
                             send loop, timers
    handler.dart             LokiLogHandler, LokiMessage, LokiLifecycleState
    error_hooks.dart         LokiErrorHooks
    store/
      log_store.dart         LogStore interface, MemoryLogStore
      file_log_store*.dart   FileLogStore: io implementation + web stub,
                             selected by conditional export
    platform/
      platform_name*.dart    `platform` label value: io / web / stub
test/                        Unit tests; helpers.dart holds FakeLoki
example/                     Flutter app, docker-compose.yml, Grafana
                             datasource provisioning
.github/workflows/ci.yml     CI
```

Anything under `lib/src/` is private API. Tests may import it, but users
should only depend on what `lib/loki_flutter.dart` exports. Adding a name
to that export list is a public API change.

## How a log line travels

```
Logger.info(...)
  │  LogRecord (sync broadcast stream)
  ▼
LokiLogHandler.call(record)
  │  drop if below minLevel or logged from inside the send loop
  │  labels = staticLabels + level + LokiMessage.labels
  │  LabelGuard.apply → accepted labels / everything else → fields
  │  LokiLineFormat.format(message, fields + logger + error + stack)
  ▼
LokiShipper.add(entry)               synchronous, never awaits
  │  _buffer.add, enforce cap
  │  buffer ≥ batchSize? → flush()
  │  also: periodic timer (flushInterval), lifecycle, close()
  ▼
LokiShipper.flush()
  │  wait for the store to be restored (first call only)
  │  _cutBatch: buffer → new LokiBatch at the end of _queue
  │  _persist: LogStore.save(whole queue)
  │  no retry pending? → _drain()
  ▼
_drainLoop (inside a zone marked lokiInternalZoneKey)
  │  send _queue.first with LokiClient.push
  │  2xx        → remove, persist, next batch
  │  other 4xx  → drop batch, persist, next batch
  │  429 / 5xx / network error / timeout
  │             → attempts++, schedule retry timer, persist, stop
  ▼
retry timer fires → flush() → _drain() again
```

Batches always go out in order, one at a time. While a retry is pending, new
entries still go into batches and get persisted, but nothing is sent until
the timer fires or `retryNow()` runs (the handler calls it on `resumed`).

## Invariants

These are what users rely on. Every change has to keep them, and most have
tests.

1. **Pure Dart core.** Nothing in `lib/` imports Flutter. `dart:io` is only
   imported in `*_io.dart` files reached through conditional exports. This
   keeps the 6/6 platform score and web support. Check: `dart test -p
   chrome` compiles everything for the web.
2. **Never throw into the app.** Public entry points (`call`, `log`, `add`,
   `flush`, `persist`, `retryNow`, `close`, the error hooks,
   `LokiClient.push`) catch everything. `LokiClient.push` reports failures
   in `LokiPushResult` instead of throwing. Callbacks supplied by the user
   (`onDiagnostic`, the guard's `onWarning`) are wrapped too.
3. **Never block.** `add` is synchronous and O(1) amortised, apart from cap
   trimming. Encoding, I/O and HTTP happen in `flush` and are never awaited
   by `call`.
4. **No self-logging loops.** The package never logs through
   `package:logging`. Its own messages go to `onDiagnostic`, which by
   default calls `dart:developer` `log` only in debug builds. Records logged
   from inside the send loop (for example by an HTTP client that logs) are
   dropped: the drain runs in a zone with `lokiInternalZoneKey`, and the
   handler checks `record.zone` (see [Gotchas](#gotchas)).
5. **Diagnostics are not chatty.** A send failure is reported once when
   delivery starts failing and once when it recovers, not once per retry.
   The cap warning fires once per overflow episode, and each rejected label
   key is warned about once.
6. **Labels stay low-cardinality.** Only allow-listed keys with valid names
   and short, non-empty values become labels. Everything else goes into the
   line.
7. **Bounded memory.** `pendingEntries` (buffer + queue) never exceeds
   `maxQueuedEntries`. The oldest entries are dropped first.

## Components

### LokiClient (`client.dart`)

- `resolvePushUri`: an endpoint with no path, or `/`, gets
  `/loki/api/v1/push` appended. Any other path is kept so gateways can use
  their own routes.
- `encode` groups entries into streams by `LokiEntry.streamKey` (sorted
  `k=v` pairs), keeping the order of entries within each stream. Timestamps
  are nanosecond strings: microseconds plus `000`. Microseconds stay below
  2^53, so this is exact on the web too.
- `classify` is the single place that decides what to retry: 2xx succeeds,
  429 and 5xx are retried, any other status drops the batch. `Retry-After`
  is parsed only as whole seconds; HTTP dates are ignored.
- `close()` closes the `http.Client` only if the `LokiClient` created it.
  `LokiLogHandler.close()` does **not** close the client.

### LabelGuard (`label_guard.dart`)

`apply` returns `(labels, fields)`, and the handler merges the fields into
the line. Rules are checked in order: not in the allow-list, invalid name or
starts with `__`, empty value (silently dropped), value longer than
`maxValueLength` (128 by default). The handler also calls `apply` once with
the static labels at construction, so misconfiguration shows up at startup.

### LokiLineFormat (`line_format.dart`)

The message is always under `msg`; a user field called `msg` is renamed to
`field_msg`. JSON falls back to `toString()` for values it can't encode.
logfmt quotes and escapes values containing spaces, `=`, `"`, `\` or
control characters, and nested values are written as JSON.

### RetryPolicy (`retry.dart`)

`delay(n) = min(maxDelay, initialDelay * multiplier^n) * (1 - jitter * r)`,
with `r` in [0, 1). The defaults are 1s, 5 min, ×2 and a jitter of 0.5. A
`Retry-After` value raises the delay but is still capped at `maxDelay`.
`maxAttempts` is `null` by default: batches are retried until the cap
evicts them.

### LokiShipper (`shipper.dart`)

The core state machine. Its state:

| Field | Meaning |
|---|---|
| `_buffer` | entries not yet cut into a batch |
| `_queue` | unsent batches, oldest first (mirrored to the `LogStore`) |
| `_retryTimer` | non-null while backing off |
| `_draining` | the in-flight drain future; prevents two concurrent drains |
| `_ready` | completes once stored batches have been restored |
| `_failing`, `_droppingForCap` | latches that de-duplicate diagnostics |

Notes:

- Stored batches are put **before** anything buffered during startup,
  because they are older.
- `_enforceCap` trims whole batches from the front of the queue, then part
  of a batch, then the buffer. The batch being sent may be trimmed while its
  request is in flight; that is safe because `push` gets a copy
  (`List.of(batch.entries)`).
- Persistence is a full snapshot (`LogStore.save(queue)`) after every
  change. That is simple and crash-safe, but costs O(queue) per write. If
  that becomes a problem, add an append-style API to `LogStore`.
- `close()` makes one last delivery attempt without scheduling a retry.
  Whatever is left stays in the store for the next start.

### LokiLogHandler (`handler.dart`)

The adapter between `package:logging` and the shipper. It is callable
(`call(LogRecord)`), so pass `handler.call` to `onRecord.listen`.
`record.object` is used for structure: a `LokiMessage` contributes labels
and fields, and a `Map` contributes fields. Level names follow Grafana's
conventions (`lokiLevelName`). Lifecycle handling: `paused`, `hidden` and
`detached` call `flush()`, which persists before sending; `resumed` calls
`retryNow()`; `inactive` does nothing.

### LokiErrorHooks (`error_hooks.dart`)

`onFlutterError(Object details)` reads `FlutterErrorDetails` dynamically
(`exception`, `stack`, `context`, `library`, `silent`) so the package does
not need Flutter. Because the parameter type is `Object`, the method can be
assigned anywhere a `void Function(FlutterErrorDetails)` is expected.
Silent errors are logged at `WARNING`, everything else at `SEVERE`, and
`recordError(fatal: true)` at `SHOUT`. The `avoid_dynamic_calls` ignores in
this file are deliberate.

### Stores and platform (`store/`, `platform/`)

Both use the conditional-export pattern:

```dart
export 'x_stub.dart' if (dart.library.io) 'x_io.dart';
```

Every variant must expose the **same API**. `FileLogStore` on the web is a
`MemoryLogStore` with `isSupported == false`. On io, `FileLogStore`
serialises writes through a future chain, writes to `path.tmp` and renames
it over `path`, and deletes the file if it can't be parsed.

## Testing

| File | Covers |
|---|---|
| `push_format_test.dart` | payload shape, ns timestamps, headers, URL resolution, status classification |
| `label_guard_test.dart` | allow-list, warnings, invalid names/values, handler end to end |
| `batching_test.dart` | flush on size, interval, lifecycle, close |
| `backoff_test.dart` | RetryPolicy math, retry/drop per status, ordering, `retryNow`, `maxAttempts`, diagnostic de-duplication |
| `queue_test.dart` | queue cap, restore from store, batch JSON round-trip |
| `file_log_store_test.dart` | VM only (`@TestOn('vm')`): save/load, corrupt file |
| `handler_test.dart` | record mapping, levels, `minLevel`, logfmt, never-throw, no feedback loop, error hooks |

Techniques:

- **`FakeLoki`** (`test/helpers.dart`) wraps `package:http`'s `MockClient`.
  Give it a script: an `int` status, an `http.Response`, or an `Exception`
  to throw. Once the script runs out it answers 204. `requests` and `lines`
  let you assert on what was sent.
- **Time**: run timer-dependent tests inside `fakeAsync((async) { ... })`
  and create the shipper *inside* the callback, so its timers are fake.
  Use `async.flushMicrotasks()` to let a send finish, and `async.elapse()`
  to fire timers. Wrap futures you don't await in `unawaited(...)` to keep
  the `discarded_futures` lint quiet.
- **Determinism**: pass a fixed `Random` to `LokiShipper(random: ...)` or
  `delayFor(random: ...)`. `_FixedRandom(0)` means no jitter.
- **Loggers**: tests use a uniquely named logger and
  `hierarchicalLoggingEnabled = true` so tests don't see each other's
  records. Compare against `logger.fullName`, not `name`.

### Minimum SDK

CI tests on Dart 3.6.0 and stable. To reproduce the 3.6 run locally without
installing that SDK:

```sh
C=$(docker create -w /app dart:3.6.0 sh -c "dart pub get --no-example && dart test")
git archive HEAD | docker cp - $C:/app
docker start -a $C; docker rm $C
```

(`docker cp` avoids bind mounts, which fail for paths Docker Desktop
doesn't share.)

## Running against a real Loki

```sh
cd example
docker compose up -d     # Loki :3100, Grafana :3000 (anonymous admin)
```

If port 3100 is already taken, start a throwaway Loki on another port:

```sh
docker run -d --rm --name loki_dev -p 13100:3100 grafana/loki:3.5.0 \
  -config.file=/etc/loki/local-config.yaml
```

Push from plain Dart, without Flutter, with a script outside the package:

```dart
// /tmp/e2e.dart
import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';

Future<void> main() async {
  final loki = LokiLogHandler(
    client: LokiClient(endpoint: Uri.parse('http://localhost:13100')),
    labels: {'app': 'e2e', 'env': 'dev'},
    onDiagnostic: print,
  );
  Logger.root.onRecord.listen(loki.call);
  Logger('e2e').info(LokiMessage('hello', fields: {'n': 1}));
  await loki.close();
}
```

```sh
dart run --packages=.dart_tool/package_config.json /tmp/e2e.dart
curl -sG localhost:13100/loki/api/v1/query_range \
  --data-urlencode 'query={app="e2e"}'
```

To check retries, stop the container while the script is logging. You
should see one "delivery failing" diagnostic, then "delivery recovered"
once Loki is back.

## Extending the package

**A new `LogStore`** (for example SQLite or shared preferences): implement
`load()` and `save(batches)`. Never throw; return `[]` when the data can't
be read. If it needs a platform-only API, put it in its own package or
behind a conditional export, never directly in the core.

**A new handler option**: add it to `LokiLogHandler`'s constructor with a
default that keeps current behaviour, document it in the constructor
dartdoc and the README, and add a test.

**Changing what gets retried**: change `LokiClient.classify` only, and
update the status table in `push_format_test.dart`.

**A new public type**: export it from `lib/loki_flutter.dart` with `show`,
add dartdoc to every public member (`public_member_api_docs` is on), and
mention it in `CHANGELOG.md`.

**Flutter-specific helpers** (for example a ready-made
`WidgetsBindingObserver`) can't go in this package without breaking the
pure-Dart rule. Put them in the README, the example, or a separate
`loki_flutter_widgets` package.

## Release checklist

1. `pubspec.yaml`: bump `version` (semver; while on `0.x`, a breaking change
   bumps the minor version). Check that `repository` and `issue_tracker`
   point at the real repo.
2. `CHANGELOG.md`: add a `## x.y.z` section at the top. pub.dev shows it
   as-is.
3. Run the full check:
   ```sh
   dart format --output=none --set-exit-if-changed .
   dart analyze --fatal-infos
   dart test && dart test -p chrome
   (cd example && flutter pub get && flutter analyze)
   dart pub global run pana .          # expect 160/160
   dart pub publish --dry-run          # expect 0 warnings
   ```
4. Commit, tag `vX.Y.Z`, push, and wait for CI to pass.
5. `dart pub publish` (needs a pub.dev account that is an uploader or
   publisher member).

pana flags unreachable `repository` and `issue_tracker` URLs. A local run
can still show 160/160, but pub.dev also checks that the repository
contains this package, so push the code before publishing.

## Gotchas

- **Stream listeners and zones.** `Logger.onRecord` callbacks run in the
  zone where `listen()` was called, not the zone that logged. That is why
  the loop guard checks `record.zone?[lokiInternalZoneKey]` instead of
  `Zone.current`. `isInsideLokiInternals` is only correct for direct
  `log()` calls.
- **`dart pub get` also resolves `example/`**, which needs Flutter. Use
  `dart pub get --no-example` in Dart-only environments such as CI.
- **Lint versions are tied to the SDK.** `very_good_analysis` 11 needs Dart
  3.13, so `very_good_analysis` and `test` are given ranges. On Dart 3.6,
  older versions resolve and the lint set differs, which is why CI only
  enforces format and analyze on stable.
- **The formatter style depends on the language version.** The package's
  SDK floor (3.6) gives the pre-3.7 formatter style. Raising the floor to
  3.7 or later switches to the "tall" style and reformats most files. Do
  that in its own commit.
- **Web and CORS.** Loki doesn't send CORS headers, so browsers can't push
  to it directly. Web apps need a gateway that adds them. This is
  documented in the example README, not handled in code.
- **Android emulator and macOS.** `localhost` on the emulator is the
  emulator itself (use `10.0.2.2`), and sandboxed macOS apps need the
  `com.apple.security.network.client` entitlement.
- **Out-of-order entries.** Recent Loki versions accept unordered writes by
  default. With older or custom configs, a retried batch that is older than
  newer data already sent may be rejected with a 400, which drops the
  batch.
