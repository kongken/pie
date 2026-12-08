import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pie/runtime/jsonl_framer.dart';
import 'package:pie/runtime/pi_config.dart';
import 'package:pie/runtime/redactor.dart';

Future<List<String>> frame(List<List<int>> chunks) =>
    Stream.fromIterable(chunks).transform(const JsonlFramer()).toList();

void main() {
  group('JsonlFramer', () {
    test('splits records spread over arbitrary chunk boundaries', () async {
      final all = utf8.encode('{"a":1}\n{"b":2}\n{"c":3}\n');
      // One byte per chunk is the worst case.
      final out = await frame([for (final b in all) [b]]);
      expect(out, ['{"a":1}', '{"b":2}', '{"c":3}']);
    });

    test('several records in one chunk', () async {
      expect(await frame([utf8.encode('x\ny\nz\n')]), ['x', 'y', 'z']);
    });

    test('never decodes half a multi-byte character', () async {
      final bytes = utf8.encode('{"t":"你好🙂"}\n');
      for (var cut = 1; cut < bytes.length; cut++) {
        final out =
            await frame([bytes.sublist(0, cut), bytes.sublist(cut)]);
        expect(out, ['{"t":"你好🙂"}'], reason: 'cut at $cut');
      }
    });

    test('U+2028 / U+2029 are not record boundaries', () async {
      final out = await frame([utf8.encode('{"t":"a\u2028b\u2029c"}\n')]);
      expect(out, hasLength(1));
      expect(jsonDecode(out.single)['t'], 'a\u2028b\u2029c');
    });

    test('strips CR from CRLF and skips empty records', () async {
      expect(await frame([utf8.encode('a\r\n\r\n\nb\r\n')]), ['a', 'b']);
    });

    test('emits an unterminated trailing fragment at EOF', () async {
      expect(await frame([utf8.encode('a\n{"half')]), ['a', '{"half']);
    });
  });

  group('Redactor', () {
    const r = Redactor();

    test('masks bearer tokens, key=value secrets and key shapes', () {
      final out = r.redact(
          'Authorization: Bearer abcdefghijklmnop api_key=sk-1234567890abcd '
          'token: "xyz123456" ghp_abcdefghijklmnop1234');
      expect(out, isNot(contains('abcdefghijklmnop')));
      expect(out, isNot(contains('sk-1234567890abcd')));
      expect(out, isNot(contains('xyz123456')));
      expect(out, isNot(contains('ghp_')));
      expect(out, contains('[REDACTED]'));
    });

    test('leaves ordinary text alone', () {
      const text = 'plain diagnostic: 12 tokens used, retrying in 2s';
      expect(r.redact(text), text);
    });
  });

  group('PiRuntimeConfig', () {
    test('launches Pi as RPC with tools and extension paths disabled', () {
      const config = PiRuntimeConfig(
          executable: '/x/pi', workingDirectory: '/tmp/w');
      final args = config.arguments;
      expect(args, containsAllInOrder(['--mode', 'rpc']));
      for (final flag in [
        '--no-tools',
        '--no-mcp',
        '--no-extensions',
        '--no-skills',
        '--no-prompt-templates',
        '--no-context-files',
        '--no-session',
      ]) {
        expect(args, contains(flag));
      }
      // Never re-enable tools through an allowlist.
      expect(args, isNot(contains('--tools')));
      expect(args, isNot(contains('-t')));
    });

    test('PATH puts extra entries first and keeps system dirs', () {
      const config = PiRuntimeConfig(
        executable: '/x/pi',
        workingDirectory: '/tmp/w',
        extraPathEntries: ['/opt/node/bin'],
      );
      final path = config.effectivePath({'PATH': '/usr/bin:/custom'});
      expect(path.split(':').first, '/opt/node/bin');
      expect(path, contains('/custom'));
      expect(path, contains('/bin'));
      expect(path, contains('/sbin'));
      // A Finder-like empty environment still gets a usable PATH.
      expect(config.effectivePath({}), startsWith('/opt/node/bin:/usr/bin'));
    });
  });
}
