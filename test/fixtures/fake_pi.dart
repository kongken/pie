// A scripted stand-in for `pi --mode rpc`, used by the runtime tests.
//
// Run as: dart test/fixtures/fake_pi.dart [fake flags] --mode rpc ...
// Behaviour is selected by the text of the prompt (see `_onPrompt`).
// Fake flags (parsed from argv, others are ignored but echoed by get_state):
//   --ignore-eof       keep running after stdin closes
//   --ignore-sigterm   ignore SIGTERM (only SIGKILL stops it)
//   --silent           never answer anything
//   --exit-on-start    exit(5) immediately, writing to stderr
import 'dart:async';
import 'dart:convert';
import 'dart:io';

final out = stdout;
bool abortRequested = false;
Timer? ticker;
String? activePromptId;
String activeMode = '';

late bool ignoreEof;

void writeRaw(List<int> bytes) {
  out.add(bytes);
}

void send(Map<String, Object?> record) =>
    writeRaw(utf8.encode('${jsonEncode(record)}\n'));

void event(String type, [Map<String, Object?> extra = const {}]) =>
    send({'type': type, ...extra});

void delta(String text) => event('message_update', {
      'usage': {'input': 1},
      'assistantMessageEvent': {
        'type': 'text_delta',
        'contentIndex': 0,
        'delta': text,
      },
    });

void response(String? id, String command, bool ok,
    {Object? data, String? error}) {
  send({
    'id': ?id,
    'type': 'response',
    'command': command,
    'success': ok,
    'data': ?data,
    'error': ?error,
  });
}

Future<void> settle({bool aborted = false}) async {
  event('agent_end', {'messages': [], 'willRetry': false});
  event('agent_settled', {'aborted': aborted});
}

Future<void> main(List<String> args) async {
  ignoreEof = args.contains('--ignore-eof');
  if (args.contains('--ignore-sigterm')) {
    ProcessSignal.sigterm.watch().listen((_) {});
  }
  if (args.contains('--exit-on-start')) {
    stderr.writeln('boot failure: token=abcdef123456 missing');
    exit(5);
  }
  final silent = args.contains('--silent');

  final buffer = <int>[];
  final done = Completer<void>();
  stdin.listen((chunk) {
    for (final b in chunk) {
      if (b == 0x0A) {
        final line = utf8.decode(buffer);
        buffer.clear();
        if (line.trim().isNotEmpty && !silent) {
          unawaited(onLine(line, args));
        }
      } else {
        buffer.add(b);
      }
    }
  }, onDone: () {
    if (!ignoreEof) {
      ticker?.cancel();
      exit(0);
    }
    done.complete();
  });
  // Keep alive until stdin ends (or forever with --ignore-eof).
  await done.future;
  await Completer<void>().future;
}

Future<void> onLine(String line, List<String> args) async {
  final Map<String, dynamic> cmd = jsonDecode(line) as Map<String, dynamic>;
  final id = cmd['id'] as String?;
  switch (cmd['type']) {
    case 'get_state':
      if (!args.contains('--no-tools') || !args.contains('rpc')) {
        response(id, 'get_state', false,
            error: 'fake pi: launched without --mode rpc / --no-tools');
        return;
      }
      response(id, 'get_state', true, data: {
        'model': {'id': 'fake-model', 'provider': 'fake'},
        'isStreaming': false,
        'argv': args,
      });
    case 'prompt':
      await onPrompt(id, cmd['message'] as String);
    case 'abort':
      await onAbort(id);
    default:
      response(id, cmd['type'] as String, false, error: 'unsupported');
  }
}

Future<void> onAbort(String? id) async {
  abortRequested = true;
  ticker?.cancel();
  switch (activeMode) {
    case 'slow':
    case 'tool':
      // Real Pi: idle first, then answer abort. Settled precedes response.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await settle(aborted: true);
      response(id, 'abort', true);
      activePromptId = null;
    case 'slow-late':
      // Response first, settled much later; client must keep waiting.
      response(id, 'abort', true);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await settle(aborted: true);
      activePromptId = null;
    case 'never-settle':
      response(id, 'abort', true);
    default:
      response(id, 'abort', true);
  }
}

Future<void> onPrompt(String? id, String message) async {
  abortRequested = false;
  activePromptId = id;
  activeMode = message.split(' ').first;
  switch (activeMode) {
    case 'hello':
      event('agent_start');
      delta('Hel'); // event BEFORE the response: must be handled
      response('stale-id', 'prompt', false, error: 'not for you');
      response(id, 'prompt', true, data: {'disposition': 'started'});
      delta('lo ');
      // Multi-byte text, written in two chunks, split mid-character and
      // mid-record.
      final bytes = utf8.encode(
        '${jsonEncode({
              'type': 'message_update',
              'assistantMessageEvent': {
                'type': 'text_delta',
                'contentIndex': 0,
                'delta': '你好🙂\u2028end',
              },
            })}\n',
      );
      final cut = bytes.indexOf(0xF0) + 2; // inside the 4-byte emoji
      writeRaw(bytes.sublist(0, cut));
      await out.flush();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      writeRaw(bytes.sublist(cut));
      await settle();
    case 'crlf':
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      writeRaw(utf8.encode(
          '${jsonEncode({
                'type': 'message_update',
                'assistantMessageEvent': {
                  'type': 'text_delta',
                  'delta': 'crlf-ok',
                },
              })}\r\n'));
      await settle();
    case 'slow':
    case 'slow-late':
    case 'never-settle':
    case 'tool':
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      if (activeMode == 'tool') {
        event('tool_execution_start', {
          'toolCallId': 'c1',
          'toolName': 'bash',
          'args': {'command': 'ls'},
        });
      }
      var n = 0;
      ticker = Timer.periodic(const Duration(milliseconds: 40), (_) {
        delta('tick${n++} ');
      });
    case 'reject':
      response(id, 'prompt', false, error: 'Agent is already processing');
    case 'handled':
      response(id, 'prompt', true, data: {'disposition': 'handled'});
    case 'crash':
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      delta('partial');
      // Half a record, then die with a credential-looking stderr line.
      writeRaw(utf8.encode('{"type":"message_upd'));
      await out.flush();
      stderr.writeln('fatal: api_key=sk-abcdef1234567890 exploded');
      await stderr.flush();
      exit(3);
    case 'retry':
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      event('message_end', {
        'message': {
          'role': 'assistant',
          'stopReason': 'error',
          'errorMessage': '503 overloaded',
        },
      });
      event('agent_end', {'messages': [], 'willRetry': true});
      event('auto_retry_start', {
        'attempt': 1,
        'maxAttempts': 2,
        'delayMs': 10,
        'errorMessage': '503 overloaded',
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      event('auto_retry_end', {
        'success': false,
        'attempt': 2,
        'finalError': 'giving up, Bearer abcdefghijklmnop',
      });
      event('agent_settled', {'aborted': false});
    case 'badtools':
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      event('message_start', {
        'message': {
          'role': 'system',
          'sections': {'tools': '<tools>\n- bash\n- write\n</tools>'},
        },
      });
      ticker = Timer.periodic(const Duration(seconds: 1), (_) {});
    case 'stderr':
      stderr.writeln('warn: Authorization: Bearer abcdefghij1234567890');
      stderr.writeln('plain diagnostic');
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      delta('ok');
      await settle();
    default:
      response(id, 'prompt', true, data: {'disposition': 'started'});
      event('agent_start');
      delta('echo:$message');
      await settle();
  }
}
