/// Best-effort scrubbing of credential-looking text before it reaches any
/// log, diagnostics buffer or UI. It is a safety net, not a guarantee; the
/// runtime never logs stdout and only surfaces redacted stderr.
class Redactor {
  const Redactor();

  static final List<RegExp> _patterns = [
    // Authorization headers / bearer tokens.
    RegExp(r'(bearer\s+)[A-Za-z0-9._~+/=-]{8,}', caseSensitive: false),
    // key=value / key: value / "key":"value" for secret-ish names.
    RegExp(
      r'''((?:api[_-]?key|apikey|token|secret|password|passwd|authorization|access[_-]?key|refresh[_-]?token)["']?\s*[:=]\s*["']?)[^\s"',;}]+''',
      caseSensitive: false,
    ),
    // Common provider key shapes.
    RegExp(r'\b(sk|pk|rk)-[A-Za-z0-9_-]{8,}'),
    RegExp(r'\b(ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{8,}'),
    RegExp(r'\bAIza[0-9A-Za-z_-]{20,}'),
    RegExp(r'\bxox[abprs]-[A-Za-z0-9-]{8,}'),
    // JWT-ish.
    RegExp(r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*'),
  ];

  static const String mask = '[REDACTED]';

  String redact(String input) {
    var out = input;
    for (final p in _patterns) {
      out = out.replaceAllMapped(p, (m) {
        // Keep the "name=" / "Bearer " prefix when the pattern captured one.
        final prefix = m.groupCount >= 1 ? m.group(1) : null;
        if (prefix != null && !_isKeyShapePrefix(prefix)) {
          return '$prefix$mask';
        }
        return mask;
      });
    }
    return out;
  }

  static bool _isKeyShapePrefix(String p) =>
      RegExp(r'^(sk|pk|rk|ghp|gho|ghu|ghs|ghr|github_pat)$').hasMatch(p);
}
