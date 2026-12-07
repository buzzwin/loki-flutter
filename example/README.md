# loki_flutter example

A Flutter app that logs to a local Grafana Loki.

```sh
docker compose up -d                                   # Loki :3100, Grafana :3000
flutter create . --platforms=android,ios,web,macos     # once, to add platform folders
flutter run
```

Open http://localhost:3000 > Explore > Loki and query
`{app="loki_flutter_example"} | json`.

Platform notes:

- **Android emulator**: `localhost` is the emulator itself. Run with
  `--dart-define=LOKI_URL=http://10.0.2.2:3100` and allow cleartext HTTP for
  local testing (`android:usesCleartextTraffic="true"` in the debug manifest).
- **macOS**: add `com.apple.security.network.client` to
  `macos/Runner/DebugProfile.entitlements`.
- **Web**: Loki does not send CORS headers, so the browser blocks direct
  pushes. Put a gateway or proxy that adds CORS headers in front of Loki.
- **Port 3100 taken?** Change the published port in `docker-compose.yml` and
  pass the new URL with `--dart-define=LOKI_URL=...`.

## iOS background time (optional)

`main.dart` passes `runInBackgroundTask` as the handler's `backgroundTask`.
To let iOS keep the app alive long enough to finish the flush, add this to
`ios/Runner/AppDelegate.swift` inside `application(_:didFinishLaunchingWithOptions:)`,
after `GeneratedPluginRegistrant.register(with: self)`:

```swift
let controller = window?.rootViewController as! FlutterViewController
let channel = FlutterMethodChannel(
  name: "loki_flutter_example/background",
  binaryMessenger: controller.binaryMessenger)
channel.setMethodCallHandler { call, result in
  switch call.method {
  case "begin":
    var id: UIBackgroundTaskIdentifier = .invalid
    id = UIApplication.shared.beginBackgroundTask(withName: "loki_flush") {
      UIApplication.shared.endBackgroundTask(id)  // time ran out
      id = .invalid
    }
    result(id.rawValue)
  case "end":
    if let raw = call.arguments as? Int {
      UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: raw))
    }
    result(nil)
  default:
    result(FlutterMethodNotImplemented)
  }
}
```

Without it the app still works: the queue is saved before sending, and
anything not delivered is sent on the next launch.
