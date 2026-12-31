import 'run_identity.dart';
import 'stream.dart';
import 'tls_session.dart';

/// What the app reported about a run.
enum Outcome { pass, fail, incomplete }

/// Which standard output stream produced an `output` record.
enum OutputStream { stdout, stderr }

/// An accepted output record from a running app.
typedef OutputRecord = ({String text, OutputStream stream});

/// Lifecycle state reported by the launcher for the running isolate.
enum IsolateLifecycleState { running, crashed, idle }

/// An accepted runtime event returned by [VerdictAccumulator.addEvent].
sealed class AcceptedRuntimeEvent {
  const AcceptedRuntimeEvent();
}

/// An accepted stdout/stderr output event.
final class OutputEvent extends AcceptedRuntimeEvent {
  final OutputRecord record;

  const OutputEvent(this.record);
}

/// A sink-only VM Service URI announcement from the launcher.
final class VmServiceEvent extends AcceptedRuntimeEvent {
  final String uri;
  final String? tlsSha256;

  const VmServiceEvent(this.uri, {this.tlsSha256});
}

/// A sink-only isolate lifecycle transition from the launcher.
final class IsolateStateEvent extends AcceptedRuntimeEvent {
  final IsolateLifecycleState state;

  const IsolateStateEvent(this.state);
}

/// What the host saw of the app besides its records.
enum Observation { crash, timeout }

/// Why the record stream stopped.
enum StreamEnd { closed, idleTimeout, connectTimeout, userTimeout }

/// The result of one run.
final class Verdict {
  const Verdict(
    this.outcome,
    this.reason,
    this.output, {
    this.noTerminal = false,
    this.cleanup,
    this.exitCode,
  });

  final Outcome outcome;

  /// Why the outcome is [Outcome.incomplete] because of the records or the
  /// host observation, or null when the app reported the outcome itself.
  final String? reason;

  /// The text of every output record accepted before the verdict was decided.
  final List<String> output;

  /// Whether the journal ended without a complete begin, cleanup and terminal
  /// sequence, so the stream's end decides what to tell the user.
  final bool noTerminal;

  /// The cleanup record for a fully validated run. Never inferred from exit.
  final String? cleanup;

  /// The code the program ended with through `exit` or a nonzero `exitCode`,
  /// from the terminal record's `exit_code`; null when it carried none.
  final int? exitCode;
}

/// The launcher contract schemas a `begin` record may carry.
const supportedSchemas = [1, 2];

/// Computes the verdict of one run from its records, as they arrive.
///
/// After the first rule violation later records are ignored.
final class VerdictAccumulator {
  /// [expected] is the identity of the run the host started.
  VerdictAccumulator(this.expected);

  final RunIdentity expected;
  final _output = <String>[];
  var _active = false;
  String? _cleanup;
  Map<String, Object?>? _terminal;
  String? _error;

  /// The rule violation that decided the verdict, if one has occurred.
  String? get error => _error;

  /// Whether a valid `begin` record matching [expected] has been accepted.
  bool get hasBegun => _active;

  /// A completed stream can never be replaced by another transport.
  bool get hasTerminal => _terminal != null;

  /// Whether [line] is a valid `begin` record matching [expected] and a
  /// supported launcher schema.
  bool acceptsBegin(RuntimeRecord line) {
    final record = line.fields;
    return record['event'] == 'begin' &&
        supportedSchemas.contains(record['schema']) &&
        expected.matchesBegin(record);
  }

  /// Records a host-side protocol violation (such as an invalid `vm_service`
  /// URI) unless an earlier violation already decided the verdict.
  void reject(String reason) {
    _error ??= reason;
  }

  /// Feeds one record and returns its text if it is an accepted output
  /// record, so the caller can print it at once.
  String? add(RuntimeLine line) => addRecord(line)?.text;

  /// Feeds one record and returns its text and stream if it is an accepted
  /// output record.
  OutputRecord? addRecord(RuntimeLine line) => switch (addEvent(line)) {
    OutputEvent(:final record) => record,
    _ => null,
  };

  /// Feeds one record and returns the accepted event (output or sink-only
  /// control event), or `null` when ignored or rejected.
  AcceptedRuntimeEvent? addEvent(RuntimeLine line) {
    if (_error != null) return null;
    try {
      return _add(line);
    } on _Violation catch (violation) {
      _error = violation.reason;
      return null;
    }
  }

  AcceptedRuntimeEvent? _add(RuntimeLine line) {
    if (line is! RuntimeRecord) {
      if (_active) throw const _Violation('malformed current-run record');
      return null;
    }
    final record = line.fields;
    if (record['run_id'] != expected.runId) {
      if (_active) throw const _Violation('interleaved run');
      return null;
    }
    if (_terminal != null) throw const _Violation('record after terminal');
    final event = record['event'];
    if (event == 'begin') {
      if (_active || !expected.matchesBegin(record)) {
        throw const _Violation('duplicate begin or identity mismatch');
      }
      if (!supportedSchemas.contains(record['schema'])) {
        throw const _Violation('unsupported begin schema');
      }
      _active = true;
    } else if (!_active) {
      throw const _Violation('record before begin');
    } else if (event == 'output' && record['text'] is String) {
      final stream = switch (record['stream']) {
        null => OutputStream.stdout,
        'stderr' => OutputStream.stderr,
        _ => throw const _Violation('invalid output stream'),
      };
      final text = record['text'] as String;
      _output.add(text);
      return OutputEvent((text: text, stream: stream));
    } else if (event == 'vm_service') {
      final uri = record['uri'];
      if (uri is! String || uri.isEmpty) {
        throw const _Violation('invalid vm_service uri');
      }
      final hasPin = record.containsKey('tls_sha256');
      final rawPin = record['tls_sha256'];
      final String? tlsSha256;
      if (hasPin) {
        if (rawPin is! String || !isValidTlsFingerprint(rawPin)) {
          throw const _Violation('invalid vm_service tls_sha256');
        }
        tlsSha256 = rawPin;
      } else {
        tlsSha256 = null;
      }
      if ((uri.startsWith('https://') || uri.startsWith('wss://')) &&
          tlsSha256 == null) {
        throw const _Violation('missing vm_service tls_sha256');
      }
      if ((uri.startsWith('http://') || uri.startsWith('ws://')) &&
          tlsSha256 != null) {
        throw const _Violation('unexpected vm_service tls_sha256');
      }
      return VmServiceEvent(uri, tlsSha256: tlsSha256);
    } else if (event == 'isolate_state') {
      final state = switch (record['state']) {
        'running' => IsolateLifecycleState.running,
        'crashed' => IsolateLifecycleState.crashed,
        'idle' => IsolateLifecycleState.idle,
        _ => throw const _Violation('invalid isolate state'),
      };
      return IsolateStateEvent(state);
    } else if (event == 'assert') {
      final status = record['status'];
      if (_cleanup != null ||
          record['name'] != 'cleanup' ||
          (status != 'pass' && status != 'fail')) {
        throw const _Violation('invalid cleanup assertion');
      }
      _cleanup = status as String;
    } else if (event == 'terminal') {
      _terminal = record;
    } else {
      throw const _Violation('unknown event');
    }
    return null;
  }

  /// The verdict for the records fed so far, given what the host observed.
  Verdict finish([Observation? observation]) {
    final output = List<String>.unmodifiable(_output);
    final error = _error;
    if (error != null) return Verdict(Outcome.incomplete, error, output);
    final problem = _finalProblem(observation);
    if (problem != null) {
      return Verdict(
        Outcome.incomplete,
        problem.reason,
        output,
        noTerminal: problem.noTerminal,
      );
    }
    final terminal = _terminal!;
    final outcome = switch (terminal['outcome']) {
      'pass' => Outcome.pass,
      'fail' => Outcome.fail,
      _ => Outcome.incomplete,
    };
    return Verdict(
      outcome,
      null,
      output,
      cleanup: _cleanup,
      exitCode: terminal['exit_code'] as int?,
    );
  }

  ({String reason, bool noTerminal})? _finalProblem(Observation? observation) {
    final terminal = _terminal;
    if (!_active ||
        terminal == null ||
        _cleanup == null ||
        terminal['assertions'] != 1) {
      return (reason: 'missing begin, cleanup or terminal', noTerminal: true);
    }
    final outcome = terminal['outcome'];
    // exit(n) and a nonzero exitCode end the run with exit_code: 0 passes,
    // any other code fails carrying it.
    final exitCode = terminal['exit_code'];
    if (terminal.containsKey('exit_code') && exitCode is! int) {
      return (reason: 'invalid exit code', noTerminal: false);
    }
    if (!const ['pass', 'fail', 'incomplete'].contains(outcome) ||
        (_cleanup == 'fail' && outcome != 'fail') ||
        (exitCode != null &&
            (outcome == 'incomplete' ||
                (outcome == 'pass' && exitCode != 0)))) {
      return (reason: 'contradictory outcome', noTerminal: false);
    }
    if (observation == Observation.crash) {
      return (reason: 'host observed crash', noTerminal: false);
    }
    return null;
  }
}

final class _Violation implements Exception {
  const _Violation(this.reason);

  final String reason;
}

/// How `run` ends: the process exit code and what to tell the user.
final class RunExit {
  const RunExit(this.code, [this.message]);

  final int code;

  /// Null when nothing needs saying, such as a pass or a failure whose error
  /// text was already streamed.
  final String? message;

  @override
  String toString() => 'RunExit($code, $message)';
}

/// Maps [verdict] and the reason the stream ended to the exit code and
/// message of `run`.
///
/// [port] is the port the app should have connected back to, named in the
/// firewall hint.
RunExit exitFor(Verdict verdict, StreamEnd end, {int? port}) {
  switch (verdict.outcome) {
    case Outcome.pass:
      return const RunExit(0);
    case Outcome.fail:
      // The program's own exit code when a process can exit with it (1-255),
      // or 255 for any other failure.
      final code = verdict.exitCode;
      return RunExit(code != null && code >= 1 && code <= 255 ? code : 255);
    case Outcome.incomplete:
      if (verdict.noTerminal) {
        return RunExit(1, switch (end) {
          StreamEnd.closed || StreamEnd.idleTimeout => 'lost connection',
          StreamEnd.connectTimeout =>
            'app never connected back; check the host firewall for inbound '
                'TCP${port == null ? '' : ' on port $port'}',
          StreamEnd.userTimeout => 'timed out',
        });
      }
      return RunExit(1, verdict.reason ?? 'stopped on console');
  }
}
