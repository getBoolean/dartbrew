import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/hot_reload/terminal_key_controller.dart';
import 'package:test/test.dart';

final class _FakeTerminalInput implements TerminalInput {
  @override
  final bool hasTerminal;
  bool _echoMode;
  bool _lineMode;
  final bool throwOnRestore;
  final bool throwOnLineModeDisable;
  final bool throwOnListen;
  final StreamController<List<int>> controller =
      StreamController<List<int>>.broadcast();

  _FakeTerminalInput({
    required this.hasTerminal,
    bool echoMode = true,
    bool lineMode = true,
    this.throwOnRestore = false,
    this.throwOnLineModeDisable = false,
    this.throwOnListen = false,
  }) : _echoMode = echoMode,
       _lineMode = lineMode;

  int setEchoCalls = 0;
  int setLineCalls = 0;

  @override
  bool get echoMode => _echoMode;

  @override
  set echoMode(bool value) {
    setEchoCalls++;
    if (value && !_lineMode) {
      throw const StdinException(
        'Cannot enable echo mode while line mode is disabled',
      );
    }
    if (throwOnRestore && value) {
      throw const StdinException('terminal closed');
    }
    _echoMode = value;
  }

  @override
  bool get lineMode => _lineMode;

  @override
  set lineMode(bool value) {
    setLineCalls++;
    if (throwOnLineModeDisable && !value) {
      throw const StdinException('cannot disable line mode');
    }
    if (throwOnRestore && value) {
      throw const StdinException('terminal closed');
    }
    _lineMode = value;
  }

  @override
  Stream<List<int>> get bytes => throwOnListen
      ? (throw const StdinException('listen failed'))
      : controller.stream;
}

void main() {
  test('disables echo and line modes, maps keys and SIGINTs, and restores '
      'modes idempotently', () async {
    final input = _FakeTerminalInput(
      hasTerminal: true,
      echoMode: true,
      lineMode: true,
    );
    final interrupts = StreamController<ProcessSignal>();
    addTearDown(interrupts.close);
    addTearDown(input.controller.close);

    final controller = TerminalKeyController(
      input: input,
      interrupts: () => interrupts.stream,
    );
    expect(input.echoMode, isFalse);
    expect(input.lineMode, isFalse);

    final actions = <TerminalAction>[];
    final subscription = controller.actions.listen(actions.add);

    input.controller.add(utf8.encode('rRdqchx'));
    interrupts.add(ProcessSignal.sigint);
    interrupts.add(ProcessSignal.sigint);
    await pumpEventQueue();

    expect(actions, [
      TerminalAction.hotReload,
      TerminalAction.hotRestart,
      TerminalAction.openDevTools,
      TerminalAction.quit,
      TerminalAction.clearScreen,
      TerminalAction.showHelp,
      TerminalAction.quit,
      TerminalAction.forceQuit,
    ]);

    await controller.dispose();
    await controller.dispose();
    await subscription.cancel();

    expect(input.echoMode, isTrue);
    expect(input.lineMode, isTrue);
    expect(input.setEchoCalls, 2);
    expect(input.setLineCalls, 2);
  });

  test('does not touch terminal modes when hasTerminal is false, still maps '
      'piped keys and handles SIGINT', () async {
    final input = _FakeTerminalInput(
      hasTerminal: false,
      echoMode: true,
      lineMode: true,
    );
    final interrupts = StreamController<ProcessSignal>();
    addTearDown(interrupts.close);
    addTearDown(input.controller.close);

    final controller = TerminalKeyController(
      input: input,
      interrupts: () => interrupts.stream,
    );
    final actions = <TerminalAction>[];
    final subscription = controller.actions.listen(actions.add);

    input.controller.add(utf8.encode('rRdqchx'));
    interrupts.add(ProcessSignal.sigint);
    interrupts.add(ProcessSignal.sigint);
    await pumpEventQueue();

    expect(actions, [
      TerminalAction.hotReload,
      TerminalAction.hotRestart,
      TerminalAction.openDevTools,
      TerminalAction.quit,
      TerminalAction.clearScreen,
      TerminalAction.showHelp,
      TerminalAction.quit,
      TerminalAction.forceQuit,
    ]);
    expect(input.setEchoCalls, 0);
    expect(input.setLineCalls, 0);

    await controller.dispose();
    await subscription.cancel();
  });

  test(
    'dispose swallows StdinException when restoring closed terminal',
    () async {
      final input = _FakeTerminalInput(
        hasTerminal: true,
        echoMode: true,
        lineMode: true,
        throwOnRestore: true,
      );
      final interrupts = StreamController<ProcessSignal>();
      addTearDown(interrupts.close);
      addTearDown(input.controller.close);

      final controller = TerminalKeyController(
        input: input,
        interrupts: () => interrupts.stream,
      );
      await expectLater(controller.dispose(), completes);
      await expectLater(controller.dispose(), completes);
    },
  );

  test('rolls back terminal modes when constructor fails partway', () {
    final lineFailInput = _FakeTerminalInput(
      hasTerminal: true,
      echoMode: true,
      lineMode: true,
      throwOnLineModeDisable: true,
    );
    expect(
      () => TerminalKeyController(
        input: lineFailInput,
        interrupts: () => const Stream.empty(),
      ),
      throwsA(isA<StdinException>()),
    );
    expect(lineFailInput.lineMode, isTrue);
    expect(lineFailInput.echoMode, isTrue);

    final listenFailInput = _FakeTerminalInput(
      hasTerminal: true,
      echoMode: true,
      lineMode: true,
      throwOnListen: true,
    );
    expect(
      () => TerminalKeyController(
        input: listenFailInput,
        interrupts: () => const Stream.empty(),
      ),
      throwsA(isA<StdinException>()),
    );
    expect(listenFailInput.lineMode, isTrue);
    expect(listenFailInput.echoMode, isTrue);
  });
}
