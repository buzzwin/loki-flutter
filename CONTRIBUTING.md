# Contributing

Thanks for helping! Issues and pull requests are welcome.

For the architecture, invariants, testing techniques and the release
checklist, read the [developer guide](DEVELOPMENT.md).

## Ground rules

- `lib/` must stay pure Dart: no Flutter imports, and `dart:io` only behind
  conditional imports. Only `example/` may depend on Flutter.
- The logger must never throw into the app, block the UI, or log its own
  failures through `package:logging`.
- Keep dependencies minimal. Discuss new ones in an issue first.
- Add tests for behaviour changes and an entry in `CHANGELOG.md`.

## Development

```sh
dart pub get
dart format .
dart analyze
dart test
dart test -p chrome   # web
```

To try changes against a real Loki, use `example/docker-compose.yml`.

## Commits and pull requests

Small, focused commits with a clear message. CI runs format, analyze and
tests on every pull request.
