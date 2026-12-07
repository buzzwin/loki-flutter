## 0.1.0

- Initial release.
- `LokiLogHandler` for `package:logging`, and the lower-level `LokiClient`.
- Batching by size and interval, plus lifecycle-triggered flushes via
  `handleLifecycle`.
- Offline queue with `MemoryLogStore` and `FileLogStore`, a size cap that
  drops the oldest entries, and exponential backoff with jitter.
- Retries on 401, 408, 429 (honouring `Retry-After`) and 5xx; drops
  batches on other 4xx.
- `LokiClient.headersProvider` for per-request credentials (short-lived
  tokens).
- Size limits: `maxFieldLength`, `maxLineBytes` and `maxBatchBytes` in
  `LokiOptions`.
- `beforeSend` hook and `LokiEvent.redacted` for removing personal data.
- `FileLogStore` saves are coalesced and incremental, and loading decodes
  on a background isolate.
- Rejected batches (400, 413, 422) are split so only bad entries are
  dropped; entries older than `maxEntryAge` are dropped before sending.
- Optional gzip request compression (`LokiClient.gzip`).
- `backgroundTask` hook for finishing the background flush in an iOS
  background task; the queue is saved before sending.
- Stores sharing a queue file no longer overwrite each other
  (`path.owner`, sidecar files, `FileLogStore.onWarning`).
- Label guard with a configurable allow-list.
- `LokiErrorHooks` for `FlutterError.onError`, `PlatformDispatcher.onError`
  and `runZonedGuarded`.
