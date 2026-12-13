import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pie/chat_controller.dart';
import 'package:pie/main.dart';
import 'package:pie/runtime/pi_config.dart';
import 'package:pie/runtime/runtime_event.dart';

/// UI-level fake: proves the window only depends on typed events.
class FakeRuntime implements AgentRuntime {
  final _events = StreamController<RuntimeEvent>.broadcast(sync: true);
  RuntimeState _state = RuntimeState.stopped;
  final prompts = <String>[];
  bool stopCalled = false;
  bool disposed = false;

  void emit(RuntimeEvent e) {
    if (e is RuntimeStateChanged) _state = e.state;
    _events.add(e);
  }

  @override
  RuntimeState get state => _state;
  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  Future<void> start() async => emit(const RuntimeStateChanged(RuntimeState.ready));

  @override
  Future<void> sendPrompt(String text) async {
    prompts.add(text);
    emit(const RuntimeStateChanged(RuntimeState.running));
  }

  @override
  Future<void> stop() async {
    stopCalled = true;
    emit(const RuntimeStateChanged(RuntimeState.stopping));
    emit(const RuntimeTurnFinished(aborted: true));
    emit(const RuntimeStateChanged(RuntimeState.ready));
  }

  @override
  Future<void> dispose() async => disposed = true;
}

void main() {
  testWidgets('send, stream, stop, send again; errors are shown',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fake = FakeRuntime();
    PiRuntimeConfig? seen;
    final controller = ChatController(runtimeFactory: (config) {
      seen = config;
      return fake;
    });
    await tester.pumpWidget(PieApp(controller: controller));

    await tester.enterText(find.byKey(const Key('piPath')), '/opt/x/bin/pi');
    await tester.enterText(find.byKey(const Key('workdir')), '/tmp/ws');
    await tester.enterText(find.byKey(const Key('input')), 'hi there');
    await tester.tap(find.byKey(const Key('send')));
    await tester.pump();

    expect(seen!.executable, '/opt/x/bin/pi');
    expect(seen!.workingDirectory, '/tmp/ws');
    // Node usually lives next to pi: its directory is the default extra PATH.
    expect(seen!.extraPathEntries, ['/opt/x/bin']);
    expect(fake.prompts, ['hi there']);
    expect(find.text('hi there'), findsOneWidget);
    // Running: input/send disabled, stop enabled.
    expect(
        tester.widget<FilledButton>(find.byKey(const Key('send'))).onPressed,
        isNull);
    expect(
        tester.widget<OutlinedButton>(find.byKey(const Key('stop'))).onPressed,
        isNotNull);

    fake.emit(const RuntimeTextDelta('Hello '));
    fake.emit(const RuntimeTextDelta('world'));
    await tester.pump();
    expect(find.text('Hello world'), findsOneWidget);

    await tester.tap(find.byKey(const Key('stop')));
    await tester.pump();
    expect(fake.stopCalled, isTrue);
    expect(find.textContaining('[stopped]'), findsOneWidget);
    expect(
        tester.widget<FilledButton>(find.byKey(const Key('send'))).onPressed,
        isNotNull);

    // Same config -> same runtime; second prompt goes through.
    await tester.enterText(find.byKey(const Key('input')), 'second');
    await tester.tap(find.byKey(const Key('send')));
    await tester.pump();
    expect(fake.prompts, ['hi there', 'second']);

    fake.emit(const RuntimeError('boom', fatal: true));
    fake.emit(const RuntimeStateChanged(RuntimeState.failed));
    await tester.pump();
    expect(find.byKey(const Key('errorBanner')), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
    expect(find.text('failed'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.shutdown);
    expect(fake.disposed, isTrue);
  });
}
