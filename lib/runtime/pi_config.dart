import 'dart:io';

/// How to launch Pi. Everything is explicit: nothing is looked up through a
/// login shell, because an app started from Finder does not inherit the
/// interactive shell's PATH.
class PiRuntimeConfig {
  const PiRuntimeConfig({
    required this.executable,
    required this.workingDirectory,
    this.extraPathEntries = const [],
    this.launchPrefixArgs = const [],
    this.startupTimeout = const Duration(seconds: 20),
    this.stopTimeout = const Duration(seconds: 15),
    this.shutdownGrace = const Duration(seconds: 3),
  });

  /// Absolute path of the `pi` executable (not resolved through PATH).
  final String executable;

  /// Directory Pi runs in. Must exist.
  final String workingDirectory;

  /// Directories prepended to the child's PATH. `pi` is a Node script with an
  /// `#!/usr/bin/env node` shebang, so the directory containing `node` must be
  /// reachable here when the app is launched from Finder.
  final List<String> extraPathEntries;

  /// Arguments placed before the fixed Pi arguments. Only used by tests to run
  /// a fake Pi through an interpreter (`dart <script>`); empty in the app.
  final List<String> launchPrefixArgs;

  /// Max time for the initial `get_state` handshake.
  final Duration startupTimeout;

  /// Max time to wait for the turn to settle after an abort before the
  /// process is considered wedged and killed.
  final Duration stopTimeout;

  /// Per-step grace when shutting down: stdin close -> SIGTERM -> SIGKILL.
  final Duration shutdownGrace;

  /// Pi version this PoC was developed and tested against.
  static const String pinnedPiVersion = '1.5.0';

  /// The arguments that make Pi an RPC server with **no tools**.
  ///
  /// `--no-tools` disables every built-in, extension, custom and MCP tool, so
  /// the model is given no read/write/edit/bash. The other flags remove the
  /// ways tools or behaviour could be re-added from the working directory or
  /// the user's global config (extensions, MCP, skills, templates, context
  /// files) and avoid touching disk for sessions.
  static const List<String> restrictedArgs = [
    '--mode',
    'rpc',
    '--no-session',
    '--no-tools',
    '--no-mcp',
    '--no-extensions',
    '--no-skills',
    '--no-prompt-templates',
    '--no-themes',
    '--no-context-files',
    '--offline',
  ];

  List<String> get arguments => [...launchPrefixArgs, ...restrictedArgs];

  /// Environment for the child: parent environment plus a PATH that always
  /// includes [extraPathEntries] and the system directories.
  Map<String, String> buildEnvironment([Map<String, String>? parent]) {
    final base = parent ?? Platform.environment;
    return {'PATH': effectivePath(base)};
  }

  String effectivePath([Map<String, String>? parent]) {
    final base = parent ?? Platform.environment;
    final inherited = (base['PATH'] ?? '')
        .split(':')
        .where((e) => e.isNotEmpty)
        .toList();
    const system = ['/usr/bin', '/bin', '/usr/sbin', '/sbin'];
    final seen = <String>{};
    final out = <String>[];
    for (final e in [...extraPathEntries, ...inherited, ...system]) {
      if (e.isNotEmpty && seen.add(e)) out.add(e);
    }
    return out.join(':');
  }
}
