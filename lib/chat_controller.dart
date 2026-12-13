import 'dart:async';

import 'package:flutter/foundation.dart';

import 'runtime/pi_config.dart';
import 'runtime/runtime_event.dart';

typedef RuntimeFactory = AgentRuntime Function(PiRuntimeConfig config);

enum Author { user, assistant }

class ChatLine {
  ChatLine(this.author, [String text = '']) : text = StringBuffer(text);
  final Author author;
  final StringBuffer text;
  bool stopped = false;
}

/// Glue between the UI and an [AgentRuntime]. Only sees typed events.
class ChatController extends ChangeNotifier {
  ChatController({required RuntimeFactory runtimeFactory})
      : _factory = runtimeFactory;

  final RuntimeFactory _factory;

  AgentRuntime? _runtime;
  StreamSubscription<RuntimeEvent>? _sub;
  PiRuntimeConfig? _config;

  RuntimeState state = RuntimeState.stopped;
  final List<ChatLine> lines = [];
  final List<String> diagnostics = [];
  String? error;
  String? info;
  String? retryNotice;

  ChatLine? _current;

  bool get canSend =>
      state == RuntimeState.stopped ||
      state == RuntimeState.ready ||
      state == RuntimeState.failed;
  bool get canStop => state == RuntimeState.running;
  bool get busy =>
      state == RuntimeState.starting ||
      state == RuntimeState.running ||
      state == RuntimeState.stopping;

  Future<void> send(PiRuntimeConfig config, String text) async {
    if (!canSend || text.trim().isEmpty) return;
    error = null;
    retryNotice = null;
    notifyListeners();

    if (_runtime == null || !_sameConfig(_config, config)) {
      await _replaceRuntime(config);
    }
    final runtime = _runtime!;
    try {
      await runtime.start();
      lines.add(ChatLine(Author.user, text));
      _current = ChatLine(Author.assistant);
      lines.add(_current!);
      notifyListeners();
      await runtime.sendPrompt(text);
    } on RuntimeException catch (e) {
      // Fatal runtime errors already arrived as events; avoid duplicates.
      error ??= e.message;
      _dropEmptyAssistant();
      notifyListeners();
    }
  }

  Future<void> stop() async {
    final runtime = _runtime;
    if (runtime == null || !canStop) return;
    try {
      await runtime.stop();
    } on RuntimeException catch (e) {
      error ??= e.message;
      notifyListeners();
    }
  }

  void _dropEmptyAssistant() {
    final c = _current;
    if (c != null && c.text.isEmpty) lines.remove(c);
    _current = null;
  }

  bool _sameConfig(PiRuntimeConfig? a, PiRuntimeConfig b) =>
      a != null &&
      a.executable == b.executable &&
      a.workingDirectory == b.workingDirectory &&
      listEquals(a.extraPathEntries, b.extraPathEntries);

  Future<void> _replaceRuntime(PiRuntimeConfig config) async {
    await _sub?.cancel();
    await _runtime?.dispose();
    _config = config;
    final runtime = _runtime = _factory(config);
    state = runtime.state;
    _sub = runtime.events.listen(_onEvent);
  }

  void _onEvent(RuntimeEvent event) {
    switch (event) {
      case RuntimeStateChanged(:final state):
        this.state = state;
      case RuntimeInfo(:final message):
        info = message;
      case RuntimeTextDelta(:final text):
        (_current ??= _newAssistant()).text.write(text);
      case RuntimeRetrying(:final attempt, :final maxAttempts, :final reason):
        retryNotice = 'Retrying ($attempt/$maxAttempts): $reason';
      case RuntimeTurnFinished(:final aborted):
        retryNotice = null;
        _current?.stopped = aborted;
        _current = null;
      case RuntimeError(:final message):
        error = message;
        retryNotice = null;
      case RuntimeDiagnostic(:final line):
        diagnostics.add(line);
        if (diagnostics.length > 100) diagnostics.removeAt(0);
    }
    notifyListeners();
  }

  ChatLine _newAssistant() {
    final c = ChatLine(Author.assistant);
    lines.add(c);
    return c;
  }

  /// Shut the child down (used on window close / app exit).
  Future<void> shutdown() async {
    await _sub?.cancel();
    _sub = null;
    await _runtime?.dispose();
    _runtime = null;
  }

  @override
  void dispose() {
    unawaited(shutdown());
    super.dispose();
  }
}
