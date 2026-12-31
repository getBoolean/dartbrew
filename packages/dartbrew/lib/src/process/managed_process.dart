import 'dart:async';
import 'dart:io';

import 'process.dart';
import 'tool_group.dart';

/// Owns a spawned child process and tears down its process tree cleanly on
/// cancellation, shutdown, or owner exit.
///
/// On Windows, real processes started with [startProcess] are assigned to a
/// [WindowsToolJob] so terminating the parent also terminates descendants.
final class ManagedProcess {
  static const defaultGracePeriod = Duration(seconds: 2);

  final Process process;
  final WindowsToolJob? _windowsJob;
  Future<void>? _stopFuture;
  bool _exited = false;

  ManagedProcess._(this.process, this._windowsJob) {
    unawaited(
      process.exitCode.then(
        (_) => _exited = true,
        onError: (Object _) => _exited = true,
      ),
    );
  }

  /// Starts [executable] with [arguments] under [ManagedProcess] lifecycle
  /// ownership.
  ///
  /// Uses a Windows Job Object when running on Windows with the real
  /// [startProcess] starter and a non-detached [mode].
  static Future<ManagedProcess> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    ProcessStartMode mode = ProcessStartMode.normal,
    ProcessStarter start = startProcess,
  }) async {
    final useWindowsJob =
        Platform.isWindows &&
        start == startProcess &&
        mode != ProcessStartMode.detached &&
        mode != ProcessStartMode.detachedWithStdio;
    final job = useWindowsJob ? await WindowsToolJob.create() : null;
    try {
      final child = await start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
        mode: mode,
      );
      WindowsToolJob? assignedJob = job;
      if (job != null) {
        final bool assigned;
        try {
          assigned = job.assignPid(child.pid);
        } catch (_) {
          child.kill(ProcessSignal.sigkill);
          await child.exitCode.timeout(defaultGracePeriod, onTimeout: () => -1);
          rethrow;
        }
        if (!assigned) {
          await job.terminate();
          assignedJob = null;
        }
      }
      return ManagedProcess._(child, assignedJob);
    } catch (_) {
      if (job != null) {
        try {
          await job.terminate();
        } on Object {
          // Best-effort cleanup after launch failure.
        }
      }
      rethrow;
    }
  }

  /// Whether the child has not yet reported an exit code.
  bool get isRunning => !_exited;

  /// The child's exit code future.
  Future<int> get exitCode => process.exitCode;

  /// Requests graceful shutdown, escalates to forced tree termination after
  /// [gracePeriod], and awaits process exit.
  ///
  /// Safe to call multiple times concurrently.
  Future<void> stop({
    Duration gracePeriod = defaultGracePeriod,
    Future<void> Function()? requestGracefulStop,
  }) => _stopFuture ??= _terminate(gracePeriod, requestGracefulStop);

  Future<void> _terminate(
    Duration gracePeriod,
    Future<void> Function()? requestGracefulStop,
  ) async {
    if (requestGracefulStop != null && !_exited) {
      try {
        await requestGracefulStop().timeout(gracePeriod);
      } on Object {
        // Proceed with signal escalation.
      }
    }

    var exitedInTime = _exited;
    if (!exitedInTime && _windowsJob == null) {
      try {
        process.kill(ProcessSignal.sigterm);
      } on Object {
        // Process may already have exited.
      }
      exitedInTime = await process.exitCode
          .then((_) => true, onError: (Object _) => true)
          .timeout(gracePeriod, onTimeout: () => false);
    } else if (!exitedInTime) {
      // Wait briefly when the caller requested graceful shutdown; on Windows
      // Process.kill() cannot deliver a soft SIGTERM to console tools.
      if (requestGracefulStop != null) {
        exitedInTime = await process.exitCode
            .then((_) => true, onError: (Object _) => true)
            .timeout(gracePeriod, onTimeout: () => false);
      }
    }

    final job = _windowsJob;
    if (job != null) {
      try {
        await job.terminate();
      } on Object {
        if (!_exited) {
          try {
            process.kill(ProcessSignal.sigkill);
          } on Object {
            // Process may already have exited.
          }
        }
      }
    } else if (!exitedInTime) {
      try {
        process.kill(ProcessSignal.sigkill);
      } on Object {
        // Process may already have exited.
      }
    }

    await process.exitCode
        .then((_) {}, onError: (Object _) {})
        .timeout(defaultGracePeriod, onTimeout: () {});
    _exited = true;
  }
}
