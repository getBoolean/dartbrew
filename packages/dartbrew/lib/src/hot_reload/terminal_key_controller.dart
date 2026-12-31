import 'dart:async';
import 'dart:io';

/// Interactive commands triggered from the terminal or process signals.
enum TerminalAction {
  hotReload,
  hotRestart,
  openDevTools,
  quit,
  clearScreen,
  showHelp,
  forceQuit,
}

/// Narrow abstraction over terminal input so [TerminalKeyController] can be
/// exercised without mutating the process's real standard input.
abstract interface class TerminalInput {
  bool get hasTerminal;
  bool get echoMode;
  set echoMode(bool value);
  bool get lineMode;
  set lineMode(bool value);
  Stream<List<int>> get bytes;
}

final class _StdinTerminalInput implements TerminalInput {
  const _StdinTerminalInput();

  @override
  bool get hasTerminal => stdin.hasTerminal;

  @override
  bool get echoMode => stdin.echoMode;

  @override
  set echoMode(bool value) => stdin.echoMode = value;

  @override
  bool get lineMode => stdin.lineMode;

  @override
  set lineMode(bool value) => stdin.lineMode = value;

  @override
  Stream<List<int>> get bytes => stdin;
}

/// Translates raw terminal keystrokes and `SIGINT` signals into
/// [TerminalAction] values while owning terminal mode restoration.
final class TerminalKeyController {
  final TerminalInput _input;
  final _actions = StreamController<TerminalAction>();

  bool? _previousEchoMode;
  bool? _previousLineMode;
  StreamSubscription<List<int>>? _keySubscription;
  StreamSubscription<ProcessSignal>? _signalSubscription;
  Future<void>? _disposeFuture;
  var _interruptCount = 0;
  var _disposed = false;

  /// Creates and starts listening for keystrokes and interrupts.
  ///
  /// When [TerminalInput.hasTerminal] is `true`, `echoMode` and `lineMode` are
  /// disabled immediately and restored unconditionally by [dispose].
  TerminalKeyController({
    TerminalInput? input,
    Stream<ProcessSignal> Function()? interrupts,
  }) : _input = input ?? const _StdinTerminalInput() {
    if (_input.hasTerminal) {
      _previousEchoMode = _input.echoMode;
      _previousLineMode = _input.lineMode;
      try {
        _input.echoMode = false;
        _input.lineMode = false;
      } on Object {
        _restoreTerminalModes();
        rethrow;
      }
    }
    try {
      _keySubscription = _input.bytes.listen(_onBytes, onError: (Object _) {});
    } on Object {
      _restoreTerminalModes();
      rethrow;
    }

    final watchInterrupts = interrupts ?? ProcessSignal.sigint.watch;
    try {
      _signalSubscription = watchInterrupts().listen(
        _onInterrupt,
        onError: (Object _) {},
      );
    } on SignalException {
      // Signal watching is unavailable in this environment.
    } on UnsupportedError {
      // Signal watching is unavailable on this platform.
    }
  }

  /// Stream of mapped interactive actions.
  Stream<TerminalAction> get actions => _actions.stream;

  /// Cancels input/signal subscriptions and restores saved terminal modes.
  ///
  /// Safe to call multiple times; ignores `StdinException` when the terminal
  /// has already closed.
  Future<void> dispose() => _disposeFuture ??= _close();

  Future<void> _close() async {
    _disposed = true;
    await _keySubscription?.cancel();
    _keySubscription = null;
    await _signalSubscription?.cancel();
    _signalSubscription = null;
    _restoreTerminalModes();
    if (_actions.hasListener) {
      await _actions.close();
    } else {
      unawaited(_actions.close());
    }
  }

  void _restoreTerminalModes() {
    final previousEchoMode = _previousEchoMode;
    final previousLineMode = _previousLineMode;
    _previousEchoMode = null;
    _previousLineMode = null;
    if (previousLineMode != null) {
      try {
        _input.lineMode = previousLineMode;
      } on StdinException {
        // Terminal already closed; nothing left to restore.
      } on OSError {
        // Terminal descriptor is no longer valid.
      }
    }
    if (previousEchoMode != null) {
      try {
        _input.echoMode = previousEchoMode;
      } on StdinException {
        // Terminal already closed; nothing left to restore.
      } on OSError {
        // Terminal descriptor is no longer valid.
      }
    }
  }

  void _onBytes(List<int> chunk) {
    if (_disposed) return;
    for (final byte in chunk) {
      final action = switch (byte) {
        0x72 => TerminalAction.hotReload, // 'r'
        0x52 => TerminalAction.hotRestart, // 'R'
        0x64 => TerminalAction.openDevTools, // 'd'
        0x71 => TerminalAction.quit, // 'q'
        0x63 => TerminalAction.clearScreen, // 'c'
        0x68 => TerminalAction.showHelp, // 'h'
        _ => null,
      };
      if (action != null) {
        _actions.add(action);
      }
    }
  }

  void _onInterrupt(ProcessSignal _) {
    if (_disposed) return;
    _interruptCount++;
    _actions.add(
      _interruptCount == 1 ? TerminalAction.quit : TerminalAction.forceQuit,
    );
  }
}
