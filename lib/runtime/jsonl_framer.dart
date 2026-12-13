import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// Splits a byte stream into records on LF only, as Pi's RPC framing requires.
///
/// * Splitting happens on raw bytes, so a multi-byte UTF-8 sequence split
///   across chunks is never decoded half-way.
/// * U+2028 / U+2029 (valid inside JSON strings) are NOT boundaries, unlike
///   `LineSplitter` / Node's `readline`.
/// * An optional CR before the LF is stripped. Empty records are skipped.
/// * A trailing unterminated fragment at EOF is emitted as a final record
///   (it will normally fail JSON parsing and be reported by the caller).
class JsonlFramer extends StreamTransformerBase<List<int>, String> {
  const JsonlFramer();

  @override
  Stream<String> bind(Stream<List<int>> stream) async* {
    final pending = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      var start = 0;
      while (true) {
        final lf = chunk.indexOf(0x0A, start);
        if (lf < 0) {
          if (start < chunk.length) {
            pending.add(Uint8List.fromList(chunk.sublist(start)));
          }
          break;
        }
        pending.add(Uint8List.fromList(chunk.sublist(start, lf)));
        final record = _decode(pending.takeBytes());
        if (record.isNotEmpty) yield record;
        start = lf + 1;
      }
    }
    final rest = _decode(pending.takeBytes());
    if (rest.isNotEmpty) yield rest;
  }

  static String _decode(Uint8List bytes) {
    var end = bytes.length;
    if (end > 0 && bytes[end - 1] == 0x0D) end--;
    return utf8.decode(Uint8List.sublistView(bytes, 0, end),
        allowMalformed: true);
  }
}
