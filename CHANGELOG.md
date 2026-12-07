## 0.1.0

- Initial release.
- `LokiLogHandler` for `package:logging`, and the lower-level `LokiClient`.
- Batching by size and interval, plus lifecycle-triggered flushes via
  `handleLifecycle`.
- Offline queue with `MemoryLogStore` and `FileLogStore`, a size cap that
  drops the oldest entries, and exponential backoff with jitter.
- Retries on 429 (honouring `Retry-After`) and 5xx; drops batches on other
  4xx.
- Label guard with a configurable allow-list.
- `LokiErrorHooks` for `FlutterError.onError`, `PlatformDispatcher.onError`
  and `runZonedGuarded`.
