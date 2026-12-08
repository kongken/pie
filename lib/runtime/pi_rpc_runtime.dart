import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'jsonl_framer.dart';
import 'pi_config.dart';
import 'redactor.dart';
import 'runtime_event.dart';

/// [AgentRuntime] backed by a local `pi --mode rpc` child process.
///
/// Wire handling (see `docs/rpc.md` / `docs/json.md` of the pinned Pi):
///  * stdout is JSONL framed on LF only ([JsonlFramer]).
///  * Commands carry a unique `id`; `response` records are matched by `id`,
///    everything else is an event. Events and responses may interleave.
///  * `prompt`'s response only means "accepted". The turn is over at
///    `agent_settled` (not `agent_end`: retries/compaction may follow).
///  * stderr is diagnostics only, redacted, never parsed.
///
/// The UI only ever sees [RuntimeEvent]s.
class PiRpcRuntime implements AgentRuntime {
  PiRpcRuntime(this.config, {Redactor redactor = const Redactor()})
      : _redactor = redactor; // ignore: prefer_initializing_formals

  final PiRuntimeConfig config;
  final Redactor _redactor;

  final StreamController<RuntimeEvent> _events =
      StreamController<RuntimeEvent>.broadcast();
  RuntimeState _state = RuntimeState.stopped;

  Process? _process;
  bool _intentionalExit = false;
  bool _disposed = false;
  Future<void>? _starting;
  Future<void>? _disposing;

  int _seq = 0;
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};

  _Turn? _turn;
  Completer<void>? _stopCompleter;

  final List<String> _stderrTail = [];
  static const int _stderrTailMax = 40;

  /// pid of the current child, exposed for tests / diagnostics.
  int? get pid => _process?.pid;

  /// Completes when the current child has exited. Null if none.
  Future<int>? get exitCode => _process?.exitCode;

  @override
  RuntimeState get state => _state;

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  // ---------------------------------------------------------------- start

  @override
  Future<void> start() {
    if (_disposed) {
      return Future.error(RuntimeException('Runtime is disposed'));
    }
    switch (_state) {
      case RuntimeState.ready:
      case RuntimeState.running:
      case RuntimeState.stopping:
        return Future.value();
      case RuntimeState.starting:
        return _starting!;
      case RuntimeState.stopped:
      case RuntimeState.failed:
        return _starting = _doStart();
    }
  }

  Future<void> _doStart() async {
    _setState(RuntimeState.starting);
    _stderrTail.clear();
    try {
      final problem = await _preflight();
      if (problem != null) throw RuntimeException(problem);

      final Process process;
      try {
        process = await Process.start(
          config.executable,
          config.arguments,
          workingDirectory: config.workingDirectory,
          environment: config.buildEnvironment(),
          includeParentEnvironment: true,
        );
      } on ProcessException catch (e) {
        throw RuntimeException(
            'Could not launch Pi: ${_redactor.redact(e.message)}');
      }

      _intentionalExit = false;
      _process = process;
      process.stdin.done.then((_) {}, onError: (_) {});
      process.stdout
          .transform(const JsonlFramer())
          .listen((line) => _handleLine(process, line),
              onError: (_) {}, cancelOnError: false);
      process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(_handleStderrLine, onError: (_) {});
      unawaited(process.exitCode.then((code) => _onExit(process, code)));

      final response =
          await _request({'type': 'get_state'}).timeout(config.startupTimeout);
      if (response['success'] != true) {
        throw RuntimeException(
            'Pi rejected get_state: ${_errorText(response)}');
      }
      final model = (response['data'] as Map?)?['model'];
      if (model is Map) {
        _emit(RuntimeInfo(
            'Connected to Pi (model ${model['provider']}/${model['id']})'));
      } else {
        _emit(const RuntimeInfo('Connected to Pi (no model configured)'));
      }
      if (_process == process && _state == RuntimeState.starting) {
        _setState(RuntimeState.ready);
      }
    } on TimeoutException {
      final msg = 'Pi did not answer the startup handshake within '
          '${config.startupTimeout.inSeconds}s.${_stderrHint()}';
      _fail(msg);
      throw RuntimeException(msg);
    } on RuntimeException catch (e) {
      if (_state != RuntimeState.failed) _fail(e.message);
      rethrow;
    }
  }

  /// Validates everything we can before spawning, so Finder-launch problems
  /// produce an actionable message instead of a silent exit code 127.
  Future<String?> _preflight() async {
    final exe = config.executable;
    if (exe.isEmpty) return 'No Pi executable path configured.';
    if (!exe.startsWith('/')) {
      return 'Pi executable must be an absolute path (got "$exe"). '
          'It is not looked up through PATH.';
    }
    final file = File(exe);
    if (!await file.exists()) return 'Pi executable not found at $exe.';
    final stat = await file.stat();
    // 0o111: any execute bit.
    if (stat.mode & 0x49 == 0) return 'Pi at $exe is not executable.';
    if (!await Directory(config.workingDirectory).exists()) {
      return 'Working directory does not exist: ${config.workingDirectory}.';
    }
    // Interpreter check: `pi` is `#!/usr/bin/env node`. Finder does not give
    // us the shell PATH, so make sure `node` is reachable in the child PATH.
    final interpreter = await _shebangInterpreter(file);
    if (interpreter != null) {
      final searchPath = config.effectivePath();
      if (interpreter.startsWith('/')) {
        if (!await File(interpreter).exists()) {
          return 'Interpreter $interpreter (from the shebang of $exe) '
              'does not exist.';
        }
      } else if (!await _existsOnPath(interpreter, searchPath)) {
        return 'Pi needs "$interpreter" (shebang of $exe) but it is not on '
            'the PATH the app gives Pi:\n$searchPath\n'
            'Add the directory containing "$interpreter" to the extra PATH '
            'entries.';
      }
    }
    return null;
  }

  static Future<String?> _shebangInterpreter(File file) async {
    try {
      final raf = await file.open();
      try {
        final head = await raf.read(256);
        if (head.length < 2 || head[0] != 0x23 || head[1] != 0x21) return null;
        final line = utf8
            .decode(head, allowMalformed: true)
            .split('\n')
            .first
            .substring(2)
            .trim();
        final parts = line.split(RegExp(r'\s+'));
        if (parts.isEmpty || parts.first.isEmpty) return null;
        if (parts.first.endsWith('/env')) {
          // `#!/usr/bin/env [-S] node` -> node
          final rest = parts.skip(1).where((p) => !p.startsWith('-'));
          return rest.isEmpty ? null : rest.first;
        }
        return parts.first;
      } finally {
        await raf.close();
      }
    } on FileSystemException {
      return null;
    }
  }

  static Future<bool> _existsOnPath(String name, String path) async {
    for (final dir in path.split(':')) {
      if (dir.isEmpty) continue;
      if (await File('$dir/$name').exists()) return true;
    }
    return false;
  }

  // --------------------------------------------------------------- prompt

  @override
  Future<void> sendPrompt(String text) async {
    if (_state != RuntimeState.ready) {
      throw RuntimeException(
          'Cannot send a prompt while the runtime is ${_state.name}.');
    }
    final turn = _Turn();
    _turn = turn;
    _setState(RuntimeState.running);

    final Map<String, dynamic> response;
    try {
      response = await _request({'type': 'prompt', 'message': text});
    } on RuntimeException {
      turn.responded.complete();
      // Write failure with a live process: give the turn back. (If the
      // process died, _fail already moved us to failed.)
      if (identical(_turn, turn)) {
        _endTurn(aborted: false, emitFinished: false);
      }
      rethrow;
    }

    if (response['success'] != true) {
      turn.responded.complete();
      if (identical(_turn, turn)) {
        _endTurn(aborted: false, emitFinished: false);
      }
      throw RuntimeException('Pi rejected the prompt: ${_errorText(response)}');
    }
    turn.accepted = true;
    turn.responded.complete();
    final disposition = (response['data'] as Map?)?['disposition'];
    if (disposition == 'handled' && identical(_turn, turn)) {
      // Consumed without starting a run: no agent_settled will come.
      _endTurn(aborted: false, emitFinished: true);
    }
  }

  // ----------------------------------------------------------------- stop

  @override
  Future<void> stop() async {
    if (_state == RuntimeState.stopping) return _stopCompleter!.future;
    if (_state != RuntimeState.running) return;
    final turn = _turn!;
    final completer = _stopCompleter = Completer<void>();
    completer.future.ignore(); // errors are delivered to awaiting callers
    _setState(RuntimeState.stopping);

    // Never abort before Pi acknowledged the prompt: an abort that overtakes
    // it would hit an idle session and no agent_settled would follow.
    await turn.responded.future.timeout(config.stopTimeout, onTimeout: () {
      _fail('Pi did not acknowledge the prompt within '
          '${config.stopTimeout.inSeconds}s.');
    });
    if (_state == RuntimeState.failed) {
      throw RuntimeException('Pi stopped responding.');
    }
    if (!identical(_turn, turn)) {
      // Turn already ended (settled early / rejected / handled).
      if (!completer.isCompleted) completer.complete();
      return;
    }

    unawaited(_request({'type': 'abort'}).then((r) {
      if (r['success'] != true) {
        _emit(RuntimeError('Abort failed: ${_errorText(r)}'));
      }
    }, onError: (_) {}));

    try {
      await completer.future.timeout(config.stopTimeout);
    } on TimeoutException {
      const msg = 'Pi did not confirm the end of the turn after abort; '
          'the process was killed. Send a prompt to restart it.';
      _fail(msg);
      throw RuntimeException(msg);
    }
  }

  // ------------------------------------------------------------- dispose

  @override
  Future<void> dispose() => _disposing ??= _doDispose();

  Future<void> _doDispose() async {
    _disposed = true;
    final process = _process;
    if (process != null) {
      _intentionalExit = true;
      _process = null;
      await _terminate(process);
    }
    _failPending(RuntimeException('Runtime disposed'));
    _turn = null;
    final sc = _stopCompleter;
    if (sc != null && !sc.isCompleted) {
      sc.completeError(RuntimeException('Runtime disposed'));
    }
    _state = RuntimeState.stopped;
    await _events.close();
  }

  /// Graceful -> forceful: close stdin (Pi's documented orderly shutdown),
  /// then SIGTERM, then SIGKILL. Always waits for the child to be gone.
  Future<void> _terminate(Process p) async {
    try {
      await p.stdin.close();
    } catch (_) {}
    Future<bool> exitedWithin() => p.exitCode
        .then((_) => true)
        .timeout(config.shutdownGrace, onTimeout: () => false);
    if (await exitedWithin()) return;
    p.kill(ProcessSignal.sigterm);
    if (await exitedWithin()) return;
    p.kill(ProcessSignal.sigkill);
    await p.exitCode;
  }

  // ------------------------------------------------------------- plumbing

  Future<Map<String, dynamic>> _request(Map<String, Object?> command) {
    final process = _process;
    if (process == null) {
      return Future.error(RuntimeException('Pi is not running.'));
    }
    final id = 'pie-${++_seq}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      process.stdin.add(utf8.encode('${jsonEncode({'id': id, ...command})}\n'));
      process.stdin.flush().then((_) {}, onError: (_) {});
    } catch (e) {
      _pending.remove(id);
      return Future.error(RuntimeException('Could not write to Pi: $e'));
    }
    return completer.future;
  }

  void _failPending(RuntimeException error) {
    final pending = _pending.values.toList();
    _pending.clear();
    for (final c in pending) {
      if (!c.isCompleted) c.completeError(error);
    }
  }

  void _handleStderrLine(String raw) {
    var line = _redactor.redact(raw);
    if (line.length > 2000) line = '${line.substring(0, 2000)}…';
    _stderrTail.add(line);
    if (_stderrTail.length > _stderrTailMax) _stderrTail.removeAt(0);
    _emit(RuntimeDiagnostic(line));
  }

  String _stderrHint() {
    if (_stderrTail.isEmpty) return '';
    final tail = _stderrTail.reversed.take(5).toList().reversed.join('\n');
    return '\nstderr (redacted):\n$tail';
  }

  String _errorText(Map<String, dynamic> response) =>
      _redactor.redact('${response['error'] ?? 'unknown error'}');

  void _handleLine(Process source, String line) {
    if (!identical(source, _process)) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      // Do not echo the line: it may contain prompt / credential text.
      _emit(RuntimeError('Malformed JSON record from Pi '
          '(${line.length} chars) ignored.'));
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      _emit(const RuntimeError('Unexpected non-object record from Pi ignored.'));
      return;
    }
    final type = decoded['type'];
    if (type == 'response') {
      _handleResponse(decoded);
    } else if (type is String) {
      _handleEvent(type, decoded);
    }
  }

  void _handleResponse(Map<String, dynamic> record) {
    final id = record['id'];
    if (id is String) {
      final completer = _pending.remove(id);
      if (completer != null) {
        completer.complete(record);
      }
      return; // unknown / stale id: ignore
    }
    if (record['success'] == false) {
      // e.g. command "parse": a record of ours was not valid JSON.
      _emit(RuntimeError('Pi reported: ${_errorText(record)}'));
    }
  }

  void _handleEvent(String type, Map<String, dynamic> e) {
    switch (type) {
      case 'message_update':
        final inner = e['assistantMessageEvent'];
        if (inner is Map && inner['type'] == 'text_delta') {
          final delta = inner['delta'];
          if (delta is String && delta.isNotEmpty && _turn != null) {
            _emit(RuntimeTextDelta(delta));
          }
        }
      case 'message_start':
        _checkToolPolicy(e['message']);
      case 'message_end':
        final m = e['message'];
        if (m is Map && m['role'] == 'assistant' && m['stopReason'] == 'error') {
          _turn?.pendingError = _redactor
              .redact('${m['errorMessage'] ?? 'The model request failed.'}');
        }
      case 'auto_retry_start':
        _turn?.pendingError = null;
        _emit(RuntimeRetrying(
          attempt: (e['attempt'] as num?)?.toInt() ?? 0,
          maxAttempts: (e['maxAttempts'] as num?)?.toInt() ?? 0,
          reason: _redactor.redact('${e['errorMessage'] ?? ''}'),
        ));
      case 'auto_retry_end':
        if (e['success'] == false) {
          _turn?.pendingError = null;
          _emit(RuntimeError(_redactor.redact(
              '${e['finalError'] ?? 'The model request failed after retries.'}')));
          _turn?.errorReported = true;
        } else {
          _turn?.pendingError = null;
        }
      case 'tool_execution_start':
        // Tools are disabled by launch flags; seeing one is a policy breach.
        _emit(RuntimeError(
            'Blocked: Pi tried to run tool "${e['toolName']}" although '
            'tools are disabled. Aborting the turn.'));
        unawaited(stop().then((_) {}, onError: (_) {}));
      case 'agent_settled':
        final turn = _turn;
        if (turn == null) return;
        final pending = turn.pendingError;
        if (pending != null && !turn.errorReported) {
          _emit(RuntimeError(pending));
        }
        _endTurn(aborted: e['aborted'] == true, emitFinished: true);
      case 'extension_ui_request':
        // No extensions are loaded; never leave a dialog hanging if one shows.
        final id = e['id'];
        final method = e['method'];
        if (id is String &&
            const {'select', 'confirm', 'input', 'editor'}.contains(method)) {
          _writeRaw({'type': 'extension_ui_response', 'id': id, 'cancelled': true});
        }
      default:
        break; // agent_start, turn_*, queue_update, ... not needed by the UI
    }
  }

  /// Defence in depth: the system prompt Pi reports must declare no tools.
  void _checkToolPolicy(Object? message) {
    if (message is! Map || message['role'] != 'system') return;
    final sections = message['sections'];
    if (sections is! Map) return;
    final tools = sections['tools'];
    if (tools is String && !tools.contains('(none)')) {
      _fail('Pi reports tools enabled in its system prompt, which violates '
          'the no-tools policy. Process killed.');
    }
  }

  void _writeRaw(Map<String, Object?> record) {
    final p = _process;
    if (p == null) return;
    try {
      p.stdin.add(utf8.encode('${jsonEncode(record)}\n'));
    } catch (_) {}
  }

  void _endTurn({required bool aborted, required bool emitFinished}) {
    _turn = null;
    _setState(RuntimeState.ready);
    if (emitFinished) _emit(RuntimeTurnFinished(aborted: aborted));
    final sc = _stopCompleter;
    if (sc != null && !sc.isCompleted) sc.complete();
  }

  void _onExit(Process p, int code) {
    if (!identical(p, _process)) return; // already replaced / disposed
    _process = null;
    if (_intentionalExit || _disposed) {
      return;
    }
    final msg = 'Pi exited unexpectedly (exit code $code).${_stderrHint()}';
    _fail(msg, kill: false);
  }

  /// Moves to [RuntimeState.failed], reports once, rejects waiters and
  /// (optionally) kills the child.
  void _fail(String message, {bool kill = true}) {
    if (_state == RuntimeState.failed || _disposed) return;
    final process = _process;
    _intentionalExit = true; // suppress a second report from _onExit
    _process = null;
    _turn = null;
    _setState(RuntimeState.failed);
    _emit(RuntimeError(message, fatal: true));
    final error = RuntimeException(message);
    _failPending(error);
    final sc = _stopCompleter;
    if (sc != null && !sc.isCompleted) sc.completeError(error);
    if (kill && process != null) {
      unawaited(_terminate(process));
    }
  }

  void _setState(RuntimeState next) {
    if (_state == next) return;
    _state = next;
    _emit(RuntimeStateChanged(next));
  }

  void _emit(RuntimeEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

class _Turn {
  /// Completed once the response to the `prompt` command arrived (or the
  /// request failed).
  final Completer<void> responded = Completer<void>();
  bool accepted = false;
  String? pendingError;
  bool errorReported = false;
}
