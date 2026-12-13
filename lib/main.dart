import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import 'chat_controller.dart';
import 'runtime/pi_config.dart';
import 'runtime/pi_rpc_runtime.dart';
import 'runtime/runtime_event.dart';

void main() {
  runApp(PieApp(
    controller: ChatController(
      runtimeFactory: (config) => PiRpcRuntime(config),
    ),
  ));
}

class PieApp extends StatefulWidget {
  const PieApp({super.key, required this.controller});
  final ChatController controller;

  @override
  State<PieApp> createState() => _PieAppState();
}

class _PieAppState extends State<PieApp> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // Make sure the Pi child does not outlive the app. (If the app dies
    // abruptly the pipe closes and Pi exits on stdin EOF by itself.)
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      await widget.controller.shutdown();
      return AppExitResponse.exit;
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'pie',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: ChatPage(controller: widget.controller),
    );
  }
}

/// Initial values come from `--dart-define` so no machine specific path is
/// committed, e.g. `flutter run -d macos --dart-define=PIE_PI_PATH=/path/pi`.
const _definedPiPath = String.fromEnvironment('PIE_PI_PATH');
const _definedExtraPath = String.fromEnvironment('PIE_EXTRA_PATH');

class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.controller});
  final ChatController controller;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _piPath = TextEditingController(text: _definedPiPath);
  final _extraPath = TextEditingController(text: _definedExtraPath);
  final _workdir = TextEditingController();
  final _input = TextEditingController();
  final _scroll = ScrollController();

  ChatController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_onChanged);
    _piPath.addListener(() => setState(() {}));
    _workdir.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    c.removeListener(_onChanged);
    _piPath.dispose();
    _extraPath.dispose();
    _workdir.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  PiRuntimeConfig _config() {
    final extra = _extraPath.text
        .split(':')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    // `pi` is a Node script; Node usually sits next to it (Homebrew, nvm,
    // fnm...), so default to the same directory when nothing was entered.
    if (extra.isEmpty && _piPath.text.contains('/')) {
      extra.add(File(_piPath.text.trim()).parent.path);
    }
    return PiRuntimeConfig(
      executable: _piPath.text.trim(),
      workingDirectory: _workdir.text.trim(),
      extraPathEntries: extra,
    );
  }

  Future<void> _pickDir() async {
    final path = await getDirectoryPath(confirmButtonText: 'Use as workspace');
    if (path != null) _workdir.text = path;
  }

  Future<void> _tempDir() async {
    final dir = await Directory.systemTemp.createTemp('pie-workspace-');
    _workdir.text = dir.path;
  }

  Future<void> _send() async {
    final text = _input.text;
    if (text.trim().isEmpty || !c.canSend) return;
    _input.clear();
    await c.send(_config(), text);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final locked = c.busy;
    return Scaffold(
      appBar: AppBar(
        title: const Text('pie · Pi RPC PoC'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(
              child: Chip(
                key: const Key('status'),
                label: Text(c.state.name),
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Column(children: [
              TextField(
                key: const Key('piPath'),
                controller: _piPath,
                enabled: !locked,
                decoration: const InputDecoration(
                  labelText: 'Pi executable (absolute path)',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                key: const Key('extraPath'),
                controller: _extraPath,
                enabled: !locked,
                decoration: const InputDecoration(
                  labelText: 'Extra PATH dirs for Pi, ":" separated '
                      '(must contain node; default: Pi\'s own directory)',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(
                  child: TextField(
                    key: const Key('workdir'),
                    controller: _workdir,
                    enabled: !locked,
                    decoration: const InputDecoration(
                      labelText: 'Test working directory',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: const Key('pickDir'),
                  onPressed: locked ? null : _pickDir,
                  child: const Text('Choose…'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: const Key('tempDir'),
                  onPressed: locked ? null : _tempDir,
                  child: const Text('New temp dir'),
                ),
              ]),
            ]),
          ),
          if (c.info != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(c.info!, style: Theme.of(context).textTheme.bodySmall),
              ),
            ),
          if (c.error != null)
            Container(
              key: const Key('errorBanner'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              padding: const EdgeInsets.all(10),
              color: scheme.errorContainer,
              child: SelectableText(
                c.error!,
                style: TextStyle(color: scheme.onErrorContainer),
              ),
            ),
          if (c.retryNotice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text(c.retryNotice!, key: const Key('retryNotice')),
            ),
          Expanded(
            child: ListView.builder(
              key: const Key('transcript'),
              controller: _scroll,
              padding: const EdgeInsets.all(12),
              itemCount: c.lines.length,
              itemBuilder: (context, i) {
                final line = c.lines[i];
                final mine = line.author == Author.user;
                final suffix = line.stopped ? '\n[stopped]' : '';
                return Align(
                  alignment:
                      mine ? Alignment.centerRight : Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    padding: const EdgeInsets.all(10),
                    constraints: const BoxConstraints(maxWidth: 640),
                    color: mine
                        ? scheme.primaryContainer
                        : scheme.surfaceContainerHighest,
                    child: SelectableText('${line.text}$suffix'),
                  ),
                );
              },
            ),
          ),
          if (c.diagnostics.isNotEmpty)
            ExpansionTile(
              key: const Key('diagnostics'),
              dense: true,
              title: Text('Pi stderr (redacted, ${c.diagnostics.length})'),
              children: [
                SizedBox(
                  height: 100,
                  child: SingleChildScrollView(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SelectableText(
                        c.diagnostics.join('\n'),
                        style: const TextStyle(fontFamily: 'monospace'),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              Expanded(
                child: TextField(
                  key: const Key('input'),
                  controller: _input,
                  enabled: c.canSend,
                  onSubmitted: (_) => _send(),
                  decoration: const InputDecoration(
                    hintText: 'Message',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('send'),
                onPressed: c.canSend ? _send : null,
                child: const Text('Send'),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('stop'),
                onPressed: c.canStop ? c.stop : null,
                child: Text(c.state == RuntimeState.stopping
                    ? 'Stopping…'
                    : 'Stop'),
              ),
            ]),
          ),
        ],
      ),
    );
  }
}
