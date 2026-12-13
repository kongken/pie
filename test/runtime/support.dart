import 'dart:async';
import 'dart:io';

import 'package:pie/runtime/pi_config.dart';
import 'package:pie/runtime/runtime_event.dart';

/// Absolute path of a `dart` executable (PATH lookup; flutter ships one).
String findDart() {
  final fromEnv = Platform.environment['DART_EXECUTABLE'];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
    final f = File('$dir/dart');
    if (dir.isNotEmpty && f.existsSync()) return f.path;
  }
  throw StateError('dart executable not found on PATH; set DART_EXECUTABLE');
}

String get fakePiScript => '${Directory.current.path}/test/fixtures/fake_pi.dart';

PiRuntimeConfig fakeConfig(
  Directory workdir, {
  List<String> fakeFlags = const [],
  Duration stopTimeout = const Duration(seconds: 5),
  Duration startupTimeout = const Duration(seconds: 15),
  Duration shutdownGrace = const Duration(seconds: 2),
}) =>
    PiRuntimeConfig(
      executable: findDart(),
      launchPrefixArgs: [fakePiScript, ...fakeFlags],
      workingDirectory: workdir.path,
      stopTimeout: stopTimeout,
      startupTimeout: startupTimeout,
      shutdownGrace: shutdownGrace,
    );

/// Records every runtime event and lets tests await conditions on them.
class Recorder {
  Recorder(AgentRuntime runtime) {
    _sub = runtime.events.listen((e) {
      events.add(e);
      for (final w in List.of(_waiters)) {
        w();
      }
    });
  }

  final List<RuntimeEvent> events = [];
  final List<void Function()> _waiters = [];
  late final StreamSubscription<RuntimeEvent> _sub;

  String get text =>
      events.whereType<RuntimeTextDelta>().map((e) => e.text).join();

  List<T> of<T extends RuntimeEvent>() => events.whereType<T>().toList();

  Future<void> until(bool Function() cond,
      {Duration timeout = const Duration(seconds: 10), String? why}) {
    if (cond()) return Future.value();
    final c = Completer<void>();
    late void Function() w;
    w = () {
      if (cond() && !c.isCompleted) {
        _waiters.remove(w);
        c.complete();
      }
    };
    _waiters.add(w);
    return c.future.timeout(timeout, onTimeout: () {
      _waiters.remove(w);
      throw TimeoutException('Timed out waiting for ${why ?? 'condition'}; '
          'events so far: $events');
    });
  }

  /// Events are delivered asynchronously; let pending ones land.
  Future<void> flush() => Future<void>.delayed(Duration.zero);

  Future<void> cancel() => _sub.cancel();
}

Future<bool> processAlive(int pid) async =>
    (await Process.run('kill', ['-0', '$pid'])).exitCode == 0;
