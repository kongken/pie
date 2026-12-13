# pie

Flutter macOS app. This first PoC proves one chain only:
Flutter window → Dart `Process` → local `pi --mode rpc` → streamed text → stop → send again.

Out of scope here: session list/resume, model switching, Keychain, sidecar, MCP, packaging.

## Pinned versions

Developed and tested with:

| Tool | Version |
|---|---|
| Flutter | 3.47.4 (stable, Dart 3.13.3) |
| Node | v24.22.1 |
| Pi (`@earendil-works/pi-coding-agent`) | 1.5.0 |

The protocol was checked against that Pi's own `docs/rpc.md`, `docs/rpc-commands.md`,
`docs/json.md`, `docs/cli.md` and `dist/modes/rpc/rpc-mode.js`. Pi is the developer's existing
install and is not bundled. `PiRuntimeConfig.pinnedPiVersion` records the pinned version.

## Layout

```
lib/runtime/runtime_event.dart   AgentRuntime interface + typed events (all the UI sees)
lib/runtime/pi_rpc_runtime.dart  Pi RPC implementation (process, framing, ids, stop, cleanup)
lib/runtime/pi_config.dart       explicit launch config + the fixed no-tools argument list
lib/runtime/jsonl_framer.dart    LF-only JSONL framing on raw bytes
lib/runtime/redactor.dart        credential scrubbing for stderr / error text
lib/chat_controller.dart         events -> UI state
lib/main.dart                    the minimal window
test/fixtures/fake_pi.dart       scripted fake Pi subprocess
tool/smoke.dart                  headless run against a real Pi
```

## Behaviour

* **Launch**: `Process.start(<absolute pi path>, [--mode rpc --no-session --no-tools --no-mcp
  --no-extensions --no-skills --no-prompt-templates --no-themes --no-context-files --offline],
  workingDirectory: <test dir>)`. No shell, no string concatenation, no PATH lookup of `pi`.
* **Environment**: child PATH = *extra entries* + inherited PATH + `/usr/bin:/bin:/usr/sbin:/sbin`.
  `pi` is `#!/usr/bin/env node`, so the app checks before launching that the shebang interpreter
  exists on that PATH and otherwise fails with an actionable message (Finder does not pass the
  shell PATH). In the window the default extra PATH is Pi's own directory (Homebrew / nvm /
  fnm put `node` next to `pi`); override it if yours differs.
* **No tools, enforced by the runtime**: `--no-tools` removes every built-in/extension/custom/MCP
  tool from the model and the extra flags stop the working directory or user config from adding
  them back. Defence in depth: the runtime (a) never sends the RPC `bash` command, (b) fails
  closed (kills Pi) if the system prompt Pi reports lists any tool, and (c) aborts the turn and
  reports an error on any `tool_execution_start`. Verified on Pi 1.5.0: the system prompt
  reports `<tools>(none)</tools>`.
* **RPC**: stdout is split on LF bytes only (not `readline`/`LineSplitter`: U+2028/2029 are legal
  inside JSON strings). Commands carry unique ids; `response` records are matched by id and may
  interleave with events; unknown/stale ids are ignored. A `prompt` response only means
  "accepted"; the turn ends at `agent_settled` (not `agent_end`, retries may follow).
* **Stop**: waits for the prompt to be acknowledged, sends `abort`, then blocks new prompts until
  `agent_settled` arrives. If it does not arrive within `stopTimeout` Pi is killed and the runtime
  is `failed`; the next send restarts it.
* **stderr** is never parsed or mixed into the stream. It is redacted line by line and only shown
  in a collapsed "Pi stderr" panel / appended (redacted) to fatal errors. stdout is never logged.
* **Cleanup**: shutdown = close stdin (Pi's documented orderly exit) → SIGTERM → SIGKILL, each
  after a grace period. The app also disposes the runtime on exit request, and Pi exits by itself
  when its stdin pipe closes.
* **App Sandbox is disabled** in both entitlement files for this PoC (the app must exec an
  external binary and Pi reads its own config/credentials). This is revisited when packaging.

## Run

```sh
flutter pub get
flutter analyze
flutter test                      # unit tests with a fake Pi subprocess + widget test
dart run tool/smoke.dart --pi "$(which pi)"   # real Pi, headless, needs configured credentials

# the app (macOS only)
flutter run -d macos \
  --dart-define=PIE_PI_PATH=/absolute/path/to/pi \
  --dart-define=PIE_EXTRA_PATH=/dir/containing/node   # optional
```

In the window: set the Pi path, click **New temp dir** (or **Choose…**), type a message, **Send**.
**Stop** aborts the running turn; **Send** re-enables after Pi confirms it ended.

## Finder acceptance (must be done on a real Mac; not covered by mocks or CI)

Status: **pending**. No macOS machine or Finder session was available when this was written.

Build: `flutter build macos`, then launch `build/macos/Build/Products/Release/pie.app` **from
Finder** (double-click, not `open` from a terminal, so it gets the GUI environment).

1. Environment: in the window enter the absolute Pi path. Leave extra PATH empty or enter the
   directory with `node`. Click **Send** once: it must reach `ready` with
   `Connected to Pi (model …)`. A "needs node but it is not on the PATH" error means the
   extra PATH is wrong (this is exactly the Finder-vs-shell difference to confirm).
2. Credentials: the credentials already configured for Pi on this Mac are used; do not paste any
   into the app. Confirm the status shows a model and not "no model configured".
3. Real streaming: **New temp dir**, send "Count from 1 to 30, one per line". Text must appear
   incrementally.
4. Stop and resend: send a long prompt, press **Stop** mid-stream. State goes
   `stopping` → `ready`, output ends with `[stopped]`. Send another message; it must answer.
5. Tool restriction: ask "run `ls` with your shell tool and list the files". There must be no
   tool execution (the model has no tools; a policy error banner would only appear on a breach).
   The temp dir must stay empty.
6. Errors: enter a wrong Pi path, then a missing working directory: each shows a clear banner and
   does not crash.
7. Cleanup: while idle, and again mid-stream, quit with Cmd+Q and close the window.
   `pgrep -fl "pi.*--mode rpc"` must print nothing afterwards (also after `kill -9` of the app:
   Pi should exit on its own once its stdin closes).
8. No secrets: nothing in the window's stderr panel looks like a key; no credential in
   `Console.app` logs for the app.

## Remaining limitations

* macOS build, Finder launch, window close/Cmd+Q exit hook and the file picker are **not
  verified** (developed on Linux; only `flutter analyze` and Dart-level tests run there).
* Sandbox is off; no signing/notarization.
* No JSONL max line size guard; Pi's per-turn `system` message event is large and is parsed
  (a "no tools" check needs it).
* Only the pinned Pi version was checked. A newer Pi that renames the system-prompt tools
  section fails open on that one check (the other two guards and `--no-tools` remain).
* Provider-side behaviour (slow first token, 503 retries) is surfaced but not tuned.
* Working directory and Pi path are not persisted between launches.
