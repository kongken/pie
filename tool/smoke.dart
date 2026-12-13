// Headless smoke test of PiRpcRuntime against a REAL `pi` (no UI).
//
//   dart run tool/smoke.dart --pi /abs/path/to/pi [--path /dir/with/node]
//
// Uses a fresh temp workspace, streams one answer, stops a second turn
// mid-stream, sends a third prompt, and verifies no Pi process remains.
// Needs configured Pi credentials; prints only runtime events (no secrets).
import 'dart:async';
import 'dart:io';

import 'package:pie/runtime/pi_config.dart';
import 'package:pie/runtime/pi_rpc_runtime.dart';
import 'package:pie/runtime/runtime_event.dart';

Future<void> main(List<String> args) async {
  String? arg(String name) {
    final i = args.indexOf(name);
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final pi = arg('--pi');
  if (pi == null) {
    stderr.writeln('usage: dart run tool/smoke.dart --pi /abs/pi [--path DIR]');
    exit(64);
  }
  final extra = arg('--path') ?? File(pi).parent.path;
  final workdir = await Directory.systemTemp.createTemp('pie-smoke-');
  final runtime = PiRpcRuntime(PiRuntimeConfig(
    executable: pi,
    workingDirectory: workdir.path,
    extraPathEntries: [extra],
    stopTimeout: const Duration(seconds: 60),
  ));

  var turns = 0;
  final sub = runtime.events.listen((e) {
    switch (e) {
      case RuntimeTextDelta(:final text):
        stdout.write(text);
      case RuntimeTurnFinished(:final aborted):
        turns++;
        stdout.writeln('\n[turn finished aborted=$aborted]');
      case RuntimeError(:final message, :final fatal):
        stdout.writeln('\n[error fatal=$fatal] $message');
      case RuntimeRetrying(:final attempt, :final maxAttempts):
        stdout.writeln('\n[retrying $attempt/$maxAttempts]');
      case RuntimeInfo(:final message):
        stdout.writeln('[info] $message');
      case RuntimeStateChanged(:final state):
        stdout.writeln('[state] ${state.name}');
      case RuntimeDiagnostic():
        break;
    }
  });

  Future<void> waitTurns(int n) async {
    while (turns < n) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  var code = 0;
  int? pid;
  try {
    await runtime.start();
    pid = runtime.pid;

    stdout.writeln('--- 1: normal prompt');
    await runtime.sendPrompt('Reply with exactly: pong');
    await waitTurns(1).timeout(const Duration(seconds: 120));

    stdout.writeln('--- 2: prompt then stop mid-stream');
    await runtime.sendPrompt(
        'Count slowly from 1 to 200, one number per line, no other text.');
    await Future<void>.delayed(const Duration(seconds: 8));
    await runtime.stop();
    stdout.writeln('stop() returned, state=${runtime.state.name}');

    stdout.writeln('--- 3: prompt after stop');
    await runtime.sendPrompt('Reply with exactly: again');
    await waitTurns(3).timeout(const Duration(seconds: 120));
  } catch (e) {
    stdout.writeln('SMOKE FAILED: $e');
    code = 1;
  } finally {
    await runtime.dispose();
    await sub.cancel();
    if (pid != null) {
      final alive = (await Process.run('kill', ['-0', '$pid'])).exitCode == 0;
      stdout.writeln('pi process still alive after dispose: $alive');
      if (alive) code = 1;
    }
    await workdir.delete(recursive: true);
  }
  exit(code);
}
