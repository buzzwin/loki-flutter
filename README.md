# loki_flutter

Ship logs from Dart and Flutter apps to [Grafana Loki](https://grafana.com/oss/loki/),
with batching, an offline queue, retries with backoff, and a label guard that
keeps your Loki healthy.

> **Unofficial community package.** `loki_flutter` is not affiliated with,
> endorsed by, or supported by Grafana Labs. "Grafana" and "Loki" are
> trademarks of Grafana Labs.

- Works everywhere Dart runs: iOS, Android, web, macOS, Windows, Linux and
  server Dart. The core has no Flutter dependency.
- Plugs into [`package:logging`](https://pub.dev/packages/logging).
- Batches by size and time, and flushes when the app goes to the background.
- Keeps unsent logs in a queue (in memory, or on disk with `FileLogStore`)
  and retries with exponential backoff and jitter. The queue is capped; the
  oldest entries are dropped first.
- Retries `401`, `408`, `429` and `5xx`. When Loki rejects a batch with
  `400`, `413` or `422`, it splits the batch to drop only the bad entries.
- Optional gzip, and a hook for finishing the flush in an iOS background
  task.
- Refreshes credentials per request, caps line and request sizes, and has a
  `beforeSend` hook for redacting personal data.
- Never throws into your app, never blocks the UI, and never logs its own
  failures in a loop.

## Install

```sh
dart pub add loki_flutter logging
```

## Quick start

```dart
import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';

final loki = LokiLogHandler(
  client: LokiClient(
    endpoint: Uri.parse('https://logs.example.com'), // your gateway
    headersProvider: () async =>
        {'Authorization': 'Bearer ${await auth.lokiToken()}'},
  ),
  labels: {'app': 'shop', 'env': 'prod', 'version': '1.4.0'},
);

Logger.root.level = Level.INFO;
Logger.root.onRecord.listen(loki.call);

final log = Logger('checkout');
log.info('cart opened');
log.info(LokiMessage('payment ok', fields: {'orderId': 1234, 'ms': 412}));
log.severe('payment failed', error, stackTrace);
```

Every entry gets `platform` (`android`, `ios`, `web`, `macos`, ...) and
`level` (`debug`, `info`, `warn`, `error`, `critical`) labels automatically.
The log line is JSON by default (`{"msg":"payment ok","logger":"checkout","orderId":1234,...}`),
so in Grafana you can query:

```logql
{app="shop", level="error"} | json | orderId > 1000
```

Prefer logfmt? Pass `lineFormat: LokiLineFormat.logfmt`.

### Flutter: lifecycle and offline queue

The core package does not import Flutter, so wire the lifecycle yourself
with a few lines:

```dart
class LokiLifecycleObserver with WidgetsBindingObserver {
  LokiLifecycleObserver(this.loki);
  final LokiLogHandler loki;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final mapped = LokiLifecycleState.values
        .where((s) => s.name == state.name)
        .firstOrNull;
    if (mapped != null) loki.handleLifecycle(mapped);
  }
}

WidgetsBinding.instance.addObserver(LokiLifecycleObserver(loki));
```

On `paused`, `hidden` and `detached` the queue is persisted and sent; on
`resumed` any pending retry happens immediately.

To keep unsent logs across restarts, use a `FileLogStore` (for example in
the directory from `path_provider`'s `getApplicationSupportDirectory()`):

```dart
final loki = LokiLogHandler(
  client: client,
  store: FileLogStore('${dir.path}/loki_queue.json'),
  options: const LokiOptions(
    batchSize: 100,
    flushInterval: Duration(seconds: 5),
    maxQueuedEntries: 10000,
  ),
);
```

On the web `FileLogStore` falls back to memory (`FileLogStore.isSupported`
is `false`). You can implement `LogStore` yourself for other storage.
`FileLogStore` only re-encodes batches that changed and decodes on a
background isolate, so a large offline backlog doesn't stall the UI.

Use one file per isolate (for example `loki_queue_bg.json` in a background
isolate). If two stores do share a path, they don't overwrite each other:
the one that loaded last owns the file, the other switches to a sidecar file
and reports it through `FileLogStore(path, onWarning: ...)`, and the next
launch picks the sidecar up.

### iOS background time

iOS suspends an app a few seconds after it leaves the foreground, often
mid-request. The queue is always saved *before* sending, so with a
`FileLogStore` nothing is lost; it is just delivered on the next launch. To
deliver right away, run the flush inside a `UIApplication` background task
with `backgroundTask`:

```dart
const channel = MethodChannel('myapp/background');

final loki = LokiLogHandler(
  client: client,
  store: fileStore,
  backgroundTask: (work) async {
    int? id;
    try {
      id = await channel.invokeMethod<int>('begin');
    } on MissingPluginException {
      // Not iOS: just run the work.
    }
    try {
      await work();
    } finally {
      if (id != null) await channel.invokeMethod('end', id);
    }
  },
);
```

The native side is about 20 lines of Swift; see
[example/README.md](example/README.md#ios-background-time-optional). With
the default in-memory store, unsent logs are lost if iOS kills the app, and
the handler says so once in debug builds.

### Redacting personal data

`beforeSend` sees every event before it is queued. Return a changed event,
or `null` to drop it:

```dart
final email = RegExp(r'[\w.+-]+@[\w-]+\.[\w.]+');

final loki = LokiLogHandler(
  client: client,
  beforeSend: (event) {
    if (event.loggerName == 'http.body') return null;      // drop
    return event
        .redacted(email)                                   // everywhere
        .copyWith(stackTrace: null);                       // or remove
  },
);
```

`redacted` replaces matches in the message, error, stack trace and every
string field, including nested maps and lists. If `beforeSend` throws, the
entry is dropped rather than sent unredacted. Labels it adds still go
through the label guard.

### Size limits

Loki rejects lines over 256 KB by default and rate-limits large pushes, so:

- strings longer than `maxFieldLength` (16K chars) are cut with a
  `…[truncated N chars]` marker and the line gets `truncated: true`;
- a line still over `maxLineBytes` (64 KB) is replaced by a short line with
  the start of the message, `truncated: true` and `original_bytes`;
- batches are cut at `batchSize` entries or about `maxBatchBytes` (1 MB),
  whichever comes first.

- entries older than `maxEntryAge` (7 days, Loki's default
  `reject_old_samples_max_age`) are dropped before sending;
- if Loki still rejects a batch with `400`, `413` or `422`, the batch is
  split in half and each half retried, so one bad entry doesn't take the
  good ones with it. Loki ignores exact duplicates, so re-sending is safe.

These are all `LokiOptions` fields.

### Compression

`LokiClient(gzip: true)` gzips request bodies over 1 KB (JSON log batches
typically shrink 5-10x). Loki accepts this. It is off by default because a
gateway that reads or rewrites the body has to decompress it first; proxies
that pass the body through unchanged are fine. On the web, bodies are sent
uncompressed.

### Flutter: uncaught errors

```dart
final hooks = LokiErrorHooks(); // logs to Logger('error')
FlutterError.onError = (details) {
  hooks.onFlutterError(details);
  FlutterError.presentError(details);
};
PlatformDispatcher.instance.onError = hooks.onPlatformError;
```

Errors are logged at `SEVERE` with the error and stack trace in the line.
For code outside Flutter, use `runZonedGuarded(body, hooks.onZoneError)`.

### Lower level: `LokiClient`

```dart
final client = LokiClient(endpoint: Uri.parse('http://localhost:3100'));
final result = await client.push([
  LokiEntry(timestamp: DateTime.now(), line: 'hello', labels: {'app': 'cli'}),
]);
print(result); // never throws; check result.success / result.retryable
```

If `endpoint` has no path, `/loki/api/v1/push` is appended. Any other path
is used as given, so a gateway can expose its own route. `headers` adds
custom headers and `tenantId` sets `X-Scope-OrgID`.

## Use a gateway, not Loki credentials

**Do not ship Loki (or Grafana Cloud) credentials in your app.** Anything in
an app binary or a web bundle can be extracted, and a Loki write token lets
anyone write (and with some setups read) your logs.

Instead, point `LokiClient` at a small gateway you control that:

- authenticates the app (your normal user session, App Check / Play
  Integrity / App Attest, or short-lived tokens it issues),
- adds the real Loki credentials server-side,
- enforces rate limits and payload size per user or device,
- can re-check labels and drop anything unexpected,
- sets CORS headers if you ship to the web (Loki does not send them).

A reverse proxy (nginx, Envoy, Cloudflare Worker, a Cloud Function) is enough.
`headersProvider`, `bearerToken` and `headers` exist so the app can
authenticate to that gateway. Prefer `headersProvider` for short-lived
tokens: it runs before every push, and a `401` is retried with backoff, so
the next attempt picks up a refreshed token instead of losing the batch.

Grafana's own answer to the same problem is the Faro collector (Grafana
Cloud Frontend Observability, or Grafana Alloy's `faro.receiver`): a public
ingest endpoint built to take traffic straight from apps. It speaks the
Faro protocol, not Loki's push API, so `loki_flutter` cannot send to it. If
you want a ready-made public endpoint rather than your own gateway, use the
official [`faro`](https://pub.dev/packages/faro) SDK (see below).

## Label best practices

Loki indexes each distinct label set as a separate stream. Labels with many
values (user ids, request ids, URLs, error messages) create huge numbers of
streams and make Loki slow and expensive.

`loki_flutter` therefore only lets a short allow-list become labels:
`app`, `env`, `platform`, `level`, `version`. Anything else you pass as a
label is moved into the log line, and in debug builds a warning is logged
once per key:

```dart
log.info(LokiMessage('opened', labels: {'user_id': id})); // -> in the line
```

Query those values with a parser instead: `{app="shop"} | json | user_id="42"`.

You can change the allow-list with `allowedLabels:`. Only add keys with a
small, fixed set of values (for example `region` or `flavor`).

## How it compares

### Grafana Faro (`faro`)

Grafana Labs publishes [`faro`](https://pub.dev/packages/faro), the
official Grafana Faro Flutter SDK. It is a real user monitoring (RUM) SDK:
sessions, app start times, ANR detection, HTTP and navigation tracking,
user actions, errors and logs, sent to a Faro collector and stored in Loki
and Tempo. If you want that in Grafana, start with Faro.

`loki_flutter` is narrower:

| | `loki_flutter` | `faro` |
|---|---|---|
| What it sends | Your `package:logging` logs | RUM telemetry, including logs |
| Destination | Any Loki push endpoint, or your gateway | A Faro collector (Grafana Cloud or Alloy) |
| Runs on | Any Dart: Flutter (all platforms), server, CLI | Flutter iOS and Android; web in community beta |
| Dependencies | `http`, `logging` | Flutter plus several plugins and OpenTelemetry |
| Maintained by | Community (unofficial) | Grafana Labs |

Choose `loki_flutter` when you want plain, structured logs from shared Dart
code (including backends and CLIs) in a Loki you already run, with little
setup and few dependencies. Choose `faro` when you want full app monitoring
in Grafana, or a public collector instead of running a gateway. You can
use both.

### Crash reporters

`loki_flutter` complements crash reporters such as Sentry or Firebase
Crashlytics; it does not replace them. Crash reporters group crashes, do
symbolication and alerting on releases. Loki keeps your full application
logs, including errors, next to your backend logs in Grafana, so you can
follow a user flow across client and server. Many apps run both.

## Try it locally

The [example](example/) app and a `docker-compose.yml` with Loki and Grafana
live in `example/`:

```sh
cd example
docker compose up -d
flutter create . --platforms=android,ios,web,macos   # generate platform folders once
flutter run
```

Then open Grafana at http://localhost:3000, go to Explore, pick Loki and run
`{app="loki_flutter_example"} | json`. See [example/README.md](example/README.md)
for emulator and platform notes.

## Not in v0.1

OTLP export, a reference gateway, Grafana dashboards, and crash
symbolication are out of scope for now.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Licensed under the [MIT license](LICENSE).
