import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:loki_flutter/loki_flutter.dart';
import 'package:path_provider/path_provider.dart';

/// Where logs go. For a real app this is your own gateway, not Loki.
/// Android emulator: --dart-define=LOKI_URL=http://10.0.2.2:3100
const lokiUrl = String.fromEnvironment(
  'LOKI_URL',
  defaultValue: 'http://localhost:3100',
);

final log = Logger('example');

/// Native side: see "iOS background time" in the package README.
const _backgroundChannel = MethodChannel('loki_flutter_example/background');

/// Runs [work] inside a UIApplication background task on iOS, so a flush
/// started when the app is backgrounded can finish. Without the native
/// handler (Android, web, desktop) the work just runs.
Future<void> runInBackgroundTask(Future<void> Function() work) async {
  int? id;
  try {
    id = await _backgroundChannel.invokeMethod<int>('begin');
  } on MissingPluginException {
    // No native handler on this platform.
  } on PlatformException {
    // Could not start a background task; run the work anyway.
  }
  try {
    await work();
  } finally {
    if (id != null) {
      try {
        await _backgroundChannel.invokeMethod<void>('end', id);
      } on Object {
        // Ending is best effort; iOS also ends it on expiry.
      }
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final LogStore store = kIsWeb
      ? MemoryLogStore()
      : FileLogStore(
          '${(await getApplicationSupportDirectory()).path}/loki_queue.json',
        );

  final loki = LokiLogHandler(
    client: LokiClient(endpoint: Uri.parse(lokiUrl)),
    labels: {
      'app': 'loki_flutter_example',
      'env': kReleaseMode ? 'prod' : 'dev',
      'version': '0.1.0',
    },
    store: store,
    options: const LokiOptions(flushInterval: Duration(seconds: 2)),
    backgroundTask: runInBackgroundTask,
    onDiagnostic: (m) => debugPrint('[loki] $m'),
  );

  Logger.root.level = Level.ALL;
  Logger.root.onRecord.listen(loki.call);

  final hooks = LokiErrorHooks();
  FlutterError.onError = (details) {
    hooks.onFlutterError(details);
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = hooks.onPlatformError;

  WidgetsBinding.instance.addObserver(LokiLifecycleObserver(loki));

  log.info('app started');
  runApp(ExampleApp(loki: loki));
}

/// Forwards Flutter lifecycle changes to the handler so logs are flushed
/// and persisted when the app goes to the background.
class LokiLifecycleObserver with WidgetsBindingObserver {
  LokiLifecycleObserver(this.loki);

  final LokiLogHandler loki;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final mapped = LokiLifecycleState.values
        .where((s) => s.name == state.name)
        .firstOrNull;
    if (mapped != null) unawaited(loki.handleLifecycle(mapped));
  }
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({required this.loki, super.key});

  final LokiLogHandler loki;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'loki_flutter example',
      theme: ThemeData(colorSchemeSeed: Colors.orange),
      home: HomePage(loki: loki),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({required this.loki, super.key});

  final LokiLogHandler loki;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _taps = 0;

  void _refresh() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final buttons = <(String, VoidCallback)>[
      ('Log info', () => log.info('button tapped')),
      (
        'Log with fields',
        () => log.info(
              LokiMessage('checkout',
                  fields: {'orderId': ++_taps, 'total': 9.99}),
            ),
      ),
      (
        'Try a high-cardinality label',
        // user_id is not in the allow-list: it lands in the line, not labels.
        () => log.warning(
              LokiMessage('profile opened', labels: {'user_id': 'u-$_taps'}),
            ),
      ),
      (
        'Log an error',
        () {
          try {
            throw StateError('something broke');
          } on StateError catch (e, s) {
            log.severe('caught error', e, s);
          }
        },
      ),
      (
        'Throw in a callback (FlutterError)',
        () => throw StateError('tap failed')
      ),
      (
        'Throw async (PlatformDispatcher)',
        () => Future<void>.delayed(
            Duration.zero, () => throw StateError('async')),
      ),
      (
        'Flush now',
        () => unawaited(widget.loki.flush().then((_) => _refresh()))
      ),
    ];

    return Scaffold(
      appBar: AppBar(title: const Text('loki_flutter example')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Sending to $lokiUrl'),
          Text('Pending entries: ${widget.loki.shipper.pendingEntries}'),
          const SizedBox(height: 16),
          for (final (label, action) in buttons)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: FilledButton(
                onPressed: () {
                  action();
                  _refresh();
                },
                child: Text(label),
              ),
            ),
          const SizedBox(height: 16),
          const Text(
            'Open Grafana at http://localhost:3000 > Explore > Loki and run '
            '{app="loki_flutter_example"} | json',
          ),
        ],
      ),
    );
  }
}
