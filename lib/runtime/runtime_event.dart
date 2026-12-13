/// Typed events and the small interface the UI uses to talk to an agent
/// runtime. Nothing in here knows about Pi's RPC wire format.
library;

enum RuntimeState {
  /// No process. Initial state, and the state after a clean shutdown.
  stopped,

  /// Process is launching / handshaking.
  starting,

  /// Idle; a new prompt may be sent.
  ready,

  /// A prompt is in flight (accepted or awaiting acceptance).
  running,

  /// Stop was requested; waiting for the runtime to confirm the turn ended.
  stopping,

  /// The process died or violated policy. Call [AgentRuntime.start] again.
  failed,
}

sealed class RuntimeEvent {
  const RuntimeEvent();
}

final class RuntimeStateChanged extends RuntimeEvent {
  const RuntimeStateChanged(this.state);
  final RuntimeState state;

  @override
  String toString() => 'RuntimeStateChanged($state)';
}

/// Human readable one-off information (e.g. connected model).
final class RuntimeInfo extends RuntimeEvent {
  const RuntimeInfo(this.message);
  final String message;
}

final class RuntimeTextDelta extends RuntimeEvent {
  const RuntimeTextDelta(this.text);
  final String text;

  @override
  String toString() => 'RuntimeTextDelta($text)';
}

/// The runtime is retrying after a provider error.
final class RuntimeRetrying extends RuntimeEvent {
  const RuntimeRetrying({
    required this.attempt,
    required this.maxAttempts,
    required this.reason,
  });
  final int attempt;
  final int maxAttempts;
  final String reason;
}

/// The current turn is over and a new prompt can be sent (the matching
/// [RuntimeStateChanged] to [RuntimeState.ready] is emitted just before).
final class RuntimeTurnFinished extends RuntimeEvent {
  const RuntimeTurnFinished({required this.aborted});
  final bool aborted;

  @override
  String toString() => 'RuntimeTurnFinished(aborted: $aborted)';
}

/// A problem. [fatal] means the process is gone / unusable.
final class RuntimeError extends RuntimeEvent {
  const RuntimeError(this.message, {this.fatal = false});
  final String message;
  final bool fatal;

  @override
  String toString() => 'RuntimeError(fatal: $fatal, $message)';
}

/// A (already redacted) line the child wrote to stderr.
final class RuntimeDiagnostic extends RuntimeEvent {
  const RuntimeDiagnostic(this.line);
  final String line;
}

/// Thrown by [AgentRuntime] methods for caller-visible failures.
class RuntimeException implements Exception {
  RuntimeException(this.message);
  final String message;

  @override
  String toString() => 'RuntimeException: $message';
}

abstract interface class AgentRuntime {
  RuntimeState get state;

  /// Broadcast stream of everything the UI needs.
  Stream<RuntimeEvent> get events;

  /// Launch the backing process. Completes when it is ready for prompts.
  /// Throws [RuntimeException] when launching fails.
  Future<void> start();

  /// Send one prompt. Completes when the prompt is accepted; the answer
  /// streams through [events]. Throws [RuntimeException] when the runtime is
  /// not [RuntimeState.ready] or rejects the prompt.
  Future<void> sendPrompt(String text);

  /// Abort the current turn. Completes only after the runtime confirmed the
  /// turn ended (state is then [RuntimeState.ready]), or fails the runtime.
  Future<void> stop();

  /// Shut the process down and release resources. Idempotent.
  Future<void> dispose();
}
