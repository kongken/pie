import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pie/runtime/pi_config.dart';
import 'package:pie/runtime/pi_rpc_runtime.dart';
import 'package:pie/runtime/runtime_event.dart';

import 'support.dart';

void main() {
  late Directory workdir;
  PiRpcRuntime? runtime;
  Recorder? rec;

  setUp(() async {
    workdir = await Directory.systemTemp.createTemp('pie_test_');
  });

  tearDown(() async {
    await rec?.cancel();
    await runtime?.dispose();
    runtime = null;
    rec = null;
    await workdir.delete(recursive: true);
  });

  Future<PiRpcRuntime> started({
    List<String> fakeFlags = const [],
    Duration stopTimeout = const Duration(seconds: 5),
  }) async {
    final r = PiRpcRuntime(fakeConfig(workdir,
        fakeFlags: fakeFlags, stopTimeout: stopTimeout));
    runtime = r;
    rec = Recorder(r);
    await r.start();
    await rec!.flush();
    return r;
  }

  test('start performs the handshake and reaches ready', () async {
    final r = await started();
    expect(r.state, RuntimeState.ready);
    expect(rec!.of<RuntimeInfo>().single.message, contains('fake/fake-model'));
  });

  test('prompt streams text; interleaved events/stale ids, split bytes, '
      'U+2028 all handled; can send again', () async {
    final r = await started();
    await r.sendPrompt('hello');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty,
        why: 'turn finished');

    // "Hel" arrived BEFORE the prompt response; "你好🙂\u2028end" was split
    // mid-character and mid-record.
    expect(rec!.text, 'Hello 你好🙂\u2028end');
    expect(rec!.of<RuntimeTurnFinished>().single.aborted, isFalse);
    // The stale-id failure response must not be taken as a rejection.
    expect(rec!.of<RuntimeError>(), isEmpty);
    expect(r.state, RuntimeState.ready);

    await r.sendPrompt('again');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().length == 2);
    expect(rec!.text, endsWith('echo:again'));
  });

  test('CRLF terminated records are accepted', () async {
    final r = await started();
    await r.sendPrompt('crlf');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty);
    expect(rec!.text, 'crlf-ok');
  });

  test('stop aborts the turn, waits for settled, then allows a new prompt',
      () async {
    final r = await started();
    await r.sendPrompt('slow');
    expect(r.state, RuntimeState.running);
    await rec!.until(() => rec!.text.contains('tick1'), why: 'streaming');

    await r.stop();
    await rec!.flush();
    expect(r.state, RuntimeState.ready);
    final finished = rec!.of<RuntimeTurnFinished>();
    expect(finished.single.aborted, isTrue);

    final before = rec!.text;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(rec!.text, before, reason: 'no more output after stop');

    await r.sendPrompt('after-stop');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().length == 2);
    expect(rec!.text, endsWith('echo:after-stop'));
  });

  test('stop right after sendPrompt still ends cleanly', () async {
    final r = await started();
    final sent = r.sendPrompt('slow');
    final stopped = r.stop();
    await sent;
    await stopped;
    expect(r.state, RuntimeState.ready);
  });

  test('after an abort response, prompts stay blocked until the protocol '
      'confirms the turn ended', () async {
    final r = await started();
    await r.sendPrompt('slow-late');
    await rec!.until(() => rec!.text.contains('tick0'));

    final sw = Stopwatch()..start();
    final stopping = r.stop();
    // Let the (immediate) abort response arrive; settled comes ~400ms later.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(r.state, RuntimeState.stopping);
    expect(() => r.sendPrompt('too early'), throwsA(isA<RuntimeException>()));

    await stopping;
    expect(sw.elapsedMilliseconds, greaterThan(350));
    expect(r.state, RuntimeState.ready);
    await r.sendPrompt('ok');
    await rec!.until(() => rec!.text.endsWith('echo:ok'));
  });

  test('a wedged abort kills the process, reports failure and can restart',
      () async {
    final r = await started(stopTimeout: const Duration(milliseconds: 400));
    await r.sendPrompt('never-settle');
    final pid = r.pid!;

    await expectLater(r.stop(), throwsA(isA<RuntimeException>()));
    expect(r.state, RuntimeState.failed);
    await rec!.flush();
    expect(rec!.of<RuntimeError>().last.fatal, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await processAlive(pid), isFalse);

    await r.start();
    expect(r.state, RuntimeState.ready);
    await r.sendPrompt('hello');
    await rec!.until(() => rec!.text.contains('Hello'));
  });

  test('prompt rejected by Pi surfaces as an exception and stays usable',
      () async {
    final r = await started();
    await expectLater(r.sendPrompt('reject'),
        throwsA(isA<RuntimeException>().having((e) => e.message, 'message',
            contains('already processing'))));
    expect(r.state, RuntimeState.ready);
    await r.sendPrompt('hello');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty);
  });

  test('prompt handled without a run does not hang', () async {
    final r = await started();
    await r.sendPrompt('handled');
    await rec!.flush();
    expect(r.state, RuntimeState.ready);
    expect(rec!.of<RuntimeTurnFinished>(), hasLength(1));
  });

  test('provider retries are reported, final error redacted', () async {
    final r = await started();
    await r.sendPrompt('retry');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty);
    expect(rec!.of<RuntimeRetrying>().single.attempt, 1);
    final err = rec!.of<RuntimeError>().single;
    expect(err.message, contains('giving up'));
    expect(err.message, isNot(contains('abcdefghijklmnop')));
    expect(err.fatal, isFalse);
    expect(r.state, RuntimeState.ready);
  });

  test('a tool execution is blocked: error reported, turn aborted', () async {
    final r = await started();
    await r.sendPrompt('tool');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty,
        why: 'abort after tool call');
    expect(rec!.of<RuntimeError>().first.message, contains('Blocked'));
    expect(rec!.of<RuntimeTurnFinished>().single.aborted, isTrue);
    expect(r.state, RuntimeState.ready);
  });

  test('a system prompt that lists tools fails closed and kills Pi', () async {
    final r = await started();
    await r.sendPrompt('badtools');
    final pid = r.pid!;
    await rec!.until(() => rec!.of<RuntimeError>().isNotEmpty, why: 'error');
    expect(rec!.of<RuntimeError>().single.message, contains('no-tools'));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await processAlive(pid), isFalse);
  });

  group('process failures', () {
    test('crash mid-stream: partial record tolerated, fatal error with '
        'redacted stderr, restartable', () async {
      final r = await started();
      await r.sendPrompt('crash');
      await rec!.until(() => rec!.of<RuntimeError>().any((e) => e.fatal),
          why: 'fatal error');

      final fatal = rec!.of<RuntimeError>().where((e) => e.fatal).single;
      expect(fatal.message, contains('exit code 3'));
      expect(fatal.message, contains('[REDACTED]'));
      expect(fatal.message, isNot(contains('sk-abcdef1234567890')));
      for (final d in rec!.of<RuntimeDiagnostic>()) {
        expect(d.line, isNot(contains('sk-abcdef1234567890')));
      }
      expect(() => r.sendPrompt('x'), throwsA(isA<RuntimeException>()));
      await r.stop(); // no-op when not running

      await r.start();
      expect(r.state, RuntimeState.ready);
      await r.sendPrompt('hello');
      await rec!.until(() => rec!.text.contains('Hello'));
    });

    test('crash while stopping fails stop() instead of hanging', () async {
      final r = await started();
      await r.sendPrompt('crash');
      await expectLater(r.stop(), throwsA(isA<RuntimeException>()));
      expect(r.state, RuntimeState.failed);
    });

    test('exit during startup is reported by start()', () async {
      final r = PiRpcRuntime(
          fakeConfig(workdir, fakeFlags: const ['--exit-on-start']));
      runtime = r;
      rec = Recorder(r);
      await expectLater(
          r.start(),
          throwsA(isA<RuntimeException>().having((e) => e.message, 'message',
              allOf(contains('exit code 5'), contains('[REDACTED]')))));
      expect(r.state, RuntimeState.failed);
    });

    test('silent child hits the startup timeout and is killed', () async {
      final r = PiRpcRuntime(PiRuntimeConfig(
        executable: findDart(),
        launchPrefixArgs: [fakePiScript, '--silent'],
        workingDirectory: workdir.path,
        startupTimeout: const Duration(milliseconds: 600),
        shutdownGrace: const Duration(seconds: 1),
      ));
      runtime = r;
      final future = r.start();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final childPid = r.pid!;
      await expectLater(future, throwsA(isA<RuntimeException>()));
      expect(r.state, RuntimeState.failed);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await processAlive(childPid), isFalse);
    });

    test('missing executable, working dir and interpreter are explained',
        () async {
      var r = PiRpcRuntime(PiRuntimeConfig(
          executable: '/nonexistent/pi', workingDirectory: workdir.path));
      runtime = r;
      await expectLater(
          r.start(),
          throwsA(isA<RuntimeException>()
              .having((e) => e.message, 'm', contains('not found'))));
      await r.dispose();

      r = PiRpcRuntime(PiRuntimeConfig(
          executable: findDart(), workingDirectory: '${workdir.path}/nope'));
      runtime = r;
      await expectLater(
          r.start(),
          throwsA(isA<RuntimeException>()
              .having((e) => e.message, 'm', contains('Working directory'))));
      await r.dispose();

      // A `pi`-like script whose interpreter is not on the child's PATH.
      final script = File('${workdir.path}/fake-pi-script');
      await script.writeAsString('#!/usr/bin/env pie-no-such-interpreter\n');
      await Process.run('chmod', ['+x', script.path]);
      r = PiRpcRuntime(PiRuntimeConfig(
          executable: script.path, workingDirectory: workdir.path));
      runtime = r;
      await expectLater(
          r.start(),
          throwsA(isA<RuntimeException>().having((e) => e.message, 'm',
              allOf(contains('pie-no-such-interpreter'), contains('PATH')))));
    });

    test('relative executable paths are refused (no PATH lookup)', () async {
      final r = PiRpcRuntime(PiRuntimeConfig(
          executable: 'pi', workingDirectory: workdir.path));
      runtime = r;
      await expectLater(r.start(), throwsA(isA<RuntimeException>()));
    });
  });

  group('cleanup', () {
    Future<void> expectGone(int pid) async {
      expect(await processAlive(pid), isFalse, reason: 'pid $pid lingers');
    }

    test('dispose closes stdin and Pi exits on its own', () async {
      final r = await started();
      final pid = r.pid!;
      final exit = r.exitCode!;
      await r.dispose();
      expect(await exit, 0);
      await expectGone(pid);
      expect(r.state, RuntimeState.stopped);
    });

    test('dispose mid-stream leaves no process behind', () async {
      final r = await started();
      await r.sendPrompt('slow');
      await rec!.until(() => rec!.text.contains('tick0'));
      final pid = r.pid!;
      await r.dispose();
      await expectGone(pid);
    });

    test('child ignoring stdin EOF is terminated with SIGTERM', () async {
      final r = PiRpcRuntime(
          fakeConfig(workdir, fakeFlags: const ['--ignore-eof'],
              shutdownGrace: const Duration(milliseconds: 500)));
      runtime = r;
      await r.start();
      final pid = r.pid!;
      await r.dispose();
      await expectGone(pid);
    });

    test('child ignoring EOF and SIGTERM is SIGKILLed', () async {
      final r = PiRpcRuntime(fakeConfig(workdir,
          fakeFlags: const ['--ignore-eof', '--ignore-sigterm'],
          shutdownGrace: const Duration(milliseconds: 500)));
      runtime = r;
      await r.start();
      final pid = r.pid!;
      final sw = Stopwatch()..start();
      await r.dispose();
      expect(sw.elapsedMilliseconds, greaterThan(900),
          reason: 'went through both grace periods');
      await expectGone(pid);
    });

    test('dispose is idempotent and start after dispose fails', () async {
      final r = await started();
      await r.dispose();
      await r.dispose();
      await expectLater(r.start(), throwsA(isA<RuntimeException>()));
    });
  });

  test('stderr is surfaced only as redacted diagnostics', () async {
    final r = await started();
    await r.sendPrompt('stderr');
    await rec!.until(() => rec!.of<RuntimeTurnFinished>().isNotEmpty);
    await rec!.until(() =>
        rec!.of<RuntimeDiagnostic>().any((d) => d.line == 'plain diagnostic'));
    final lines = rec!.of<RuntimeDiagnostic>().map((d) => d.line).join('\n');
    expect(lines, contains('[REDACTED]'));
    expect(lines, isNot(contains('abcdefghij1234567890')));
    expect(rec!.text, 'ok', reason: 'stderr never mixes into the stream');
  });
}
