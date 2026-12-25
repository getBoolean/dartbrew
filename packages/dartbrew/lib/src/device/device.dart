import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../errors.dart';
import 'run_identity.dart';
import 'stream.dart';
import 'verdict.dart';

/// A device that `run` and `test` start an app on: a console or an emulator.
abstract interface class RunDevice {
  /// The environment of runs on this device.
  RunEnvironment get environment;

  /// Whether a connection from [address] can be the app on this device.
  ///
  /// The host listener destroys connections from any other peer, so a
  /// stray or hostile client cannot take over the run.
  bool acceptsPeer(InternetAddress address);

  /// Sends [app] to the device and starts it with the run [identity], telling
  /// it to connect back to the host listener on [hostPort].
  ///
  /// Completes once the device has accepted the app; the connect deadline
  /// starts then.
  Future<void> launch(File app, RunIdentity identity, int hostPort);

  /// Releases the device after the run, for example by closing an emulator.
  Future<void> dispose();
}

/// A [RunDevice] whose app also appends its records to a journal the host
/// can read, such as an emulator's SD card on the host's disk.
///
/// [runOnDevice] reads the journal when the app has not connected back
/// within the connect deadline.
abstract interface class JournalingDevice implements RunDevice {
  /// The bytes appended to the journal since [launch], as they appear.
  ///
  /// Ends when the device stops, for example when the emulator exits.
  /// Cancelling the subscription stops reading.
  Stream<List<int>> journal();
}

/// How long a run may stay silent before the host gives up.
final class RunDeadlines {
  /// How long after [RunDevice.launch] the app has to connect back.
  ///
  /// On a [JournalingDevice] the run then reads the journal instead, and
  /// ends with a connect timeout only if the journal also gains nothing
  /// within this long.
  final Duration connect;

  /// How long the connection may carry no bytes, keepalives included,
  /// before it counts as lost.
  final Duration idle;

  /// The longest the whole run may take after launch, or null for no limit.
  final Duration? timeout;

  const RunDeadlines({
    this.connect = const Duration(seconds: 15),
    this.idle = const Duration(seconds: 10),
    this.timeout,
  });
}

/// The result of [runOnDevice].
final class RunResult {
  final Verdict verdict;

  /// The host observation when the device stopped sending records.
  final StreamEnd streamEnd;

  /// The exit code and message for [verdict] and how the stream ended (see
  /// [exitFor]).
  final RunExit exit;

  const RunResult(this.verdict, this.exit, this.streamEnd);
}

/// Launches [app] on [device] and streams its records from the first
/// connection to [listener] until the app closes the connection or a
/// deadline passes.
///
/// When [device] is a [JournalingDevice] and no connection arrives within
/// the connect deadline or an authenticated stream ends early, records are
/// read from its journal. The current run's records must match every record
/// the socket already delivered before any new records can be accepted.
///
/// [listener] must already be bound, so a fast app cannot miss it. Each
/// accepted output record's text goes to [onOutput] as it arrives.
///
/// When the app connects, [input] is called once for the program's stdin,
/// such as the terminal's. Its bytes go to the app over the connection; when
/// it ends, or cannot be opened, the host closes its sending side, which the
/// app reads as the end of stdin. Reading it stops when the run ends.
/// Without [input] the host sends nothing and keeps its side open.
/// Connections from peers [RunDevice.acceptsPeer] rejects are closed without
/// affecting the run, and connections after the first accepted one are
/// refused. The caller owns the listener. This operation owns [device]
/// through its return handshake, including on launch failure.
///
/// Throws whatever [RunDevice.launch] throws, such as a
/// `DartbrewException` for a failed upload.
Future<RunResult> runOnDevice({
  required RunDevice device,
  required File app,
  required RunIdentity identity,
  required ServerSocket listener,
  RunDeadlines deadlines = const RunDeadlines(),
  void Function(String text)? onOutput,
  void Function(String text)? onError,
  void Function(String text)? onCleanupError,
  Stream<List<int>> Function()? input,
  Future<void>? cancelled,
}) async {
  RunResult? result;
  try {
    result = await _DeviceSession(
      device: device,
      identity: identity,
      listener: listener,
      deadlines: deadlines,
      onOutput: onOutput,
      onError: onError,
      input: input,
    ).run(app, cancelled: cancelled);
  } finally {
    try {
      await device.dispose();
    } on DartbrewException catch (error) {
      final observed = result;
      if (observed == null) {
        // The launch error remains the primary failure; keep cleanup errors
        // out of program stdout/stderr (e.g. test --reporter json).
        onCleanupError?.call(error.message);
      } else {
        final primary =
            (observed.exit.message ??
                    observed.verdict.reason ??
                    'App reported ${observed.verdict.outcome.name}')
                .replaceFirst(RegExp(r'\.+$'), '');
        final reason = '$primary. ${error.message}';
        result = RunResult(
          Verdict(Outcome.incomplete, reason, observed.verdict.output),
          RunExit(1, reason),
          observed.streamEnd,
        );
      }
    }
  }
  return result!;
}

final class _PendingPeer {
  final Socket socket;
  final RuntimeLineParser parser;
  late final StreamSubscription<List<int>> subscription;
  Timer? preAuthTimer;
  var bytesRead = 0;

  _PendingPeer(this.socket, this.parser);
}

/// A bounded digest of the complete records already delivered to the user.
/// The launcher writes each record to the journal before trying the socket.
/// A journal can take over only after replaying the exact same prefix.
final class _RecordPrefix {
  int count = 0;
  Digest? digest;

  void add(RuntimeRecord line) {
    digest = sha256.convert([
      ...?digest?.bytes,
      ...utf8.encode(jsonEncode(line.fields)),
    ]);
    count++;
  }
}

final class _DeviceSession {
  static const _maxPendingPeers = 8;
  static const _maxPreAuthBytes = RuntimeLineParser.maxLineLength;
  static const _maxPreAuthTimeout = Duration(seconds: 3);

  final RunDevice device;
  final RunIdentity identity;
  final ServerSocket listener;
  final RunDeadlines deadlines;
  final void Function(String text)? onOutput;
  final void Function(String text)? onError;
  final Stream<List<int>> Function()? input;

  final VerdictAccumulator _accumulator;
  final _ended = Completer<StreamEnd>();
  final _delivered = _RecordPrefix();
  bool _recovering = false;
  bool _launched = false;
  final _pending = <Socket, _PendingPeer>{};

  RuntimeLineParser? _parser;
  Socket? _connection;
  StreamSubscription<Socket>? _accepting;
  StreamSubscription<List<int>>? _forwarding;
  StreamSubscription<List<int>>? _journal;
  Timer? _connect;
  Timer? _idle;
  Timer? _overall;
  Timer? _journalSilent;

  _DeviceSession({
    required this.device,
    required this.identity,
    required this.listener,
    required this.deadlines,
    this.onOutput,
    this.onError,
    this.input,
  }) : _accumulator = VerdictAccumulator(identity);

  Future<RunResult> run(File app, {Future<void>? cancelled}) async {
    cancelled?.then((_) => _end(StreamEnd.closed));
    _accepting = listener.listen(_onSocket, onError: (Object _) {});
    try {
      await device.launch(app, identity, listener.port);
      _launched = true;
      if (_recovering && !_ended.isCompleted) {
        _readJournal(device as JournalingDevice);
      }
      if (_connection == null && !_ended.isCompleted) {
        _connect = Timer(deadlines.connect, _onConnectTimeout);
      }
      if (deadlines.timeout case final timeout?) {
        _overall = Timer(timeout, () => _end(StreamEnd.userTimeout));
      }
      final reason = await _ended.future;
      if (reason == StreamEnd.closed && _parser != null) {
        _feed(_parser!.close());
      }
      final verdict = _accumulator.finish();
      return RunResult(
        verdict,
        exitFor(verdict, reason, port: listener.port),
        reason,
      );
    } finally {
      await _dispose();
    }
  }

  void _end(StreamEnd reason) {
    if (!_ended.isCompleted) _ended.complete(reason);
  }

  void _feed(List<RuntimeLine> lines) {
    for (final line in lines) {
      final record = _accumulator.addRecord(line);
      if (_parser != null &&
          device is JournalingDevice &&
          _accumulator.hasBegun &&
          line is RuntimeRecord) {
        _delivered.add(line);
      }
      if (record == null) continue;
      if (record.stream == OutputStream.stderr && onError != null) {
        onError!(record.text);
      } else {
        onOutput?.call(record.text);
      }
    }
  }

  void _onSocket(Socket socket) {
    bool expected;
    try {
      expected = device.acceptsPeer(socket.remoteAddress);
    } on SocketException {
      expected = false; // The peer is already gone.
    }
    if (!expected ||
        _connection != null ||
        _journal != null ||
        _recovering ||
        _ended.isCompleted) {
      socket.destroy();
      return;
    }
    if (_pending.length >= _maxPendingPeers) {
      _dropPending(_pending.keys.first);
    }
    final peer = _PendingPeer(
      socket,
      RuntimeLineParser(expectedRunId: identity.runId),
    );
    _pending[socket] = peer;
    final preAuthDuration = deadlines.connect < _maxPreAuthTimeout
        ? deadlines.connect
        : _maxPreAuthTimeout;
    peer.preAuthTimer = Timer(preAuthDuration, () => _dropPending(socket));
    peer.subscription = socket.listen(
      (chunk) => _onChunk(peer, chunk),
      onDone: () => _onPeerClosed(peer),
      onError: (Object _) => _onPeerClosed(peer),
      cancelOnError: true,
    );
  }

  void _onChunk(_PendingPeer peer, List<int> chunk) {
    if (_ended.isCompleted || _recovering) return;
    if (_connection == peer.socket) {
      _resetIdle();
      _feed(_parser!.feed(chunk));
      if (_accumulator.error != null) _end(StreamEnd.closed);
      return;
    }
    peer.bytesRead += chunk.length;
    final lines = peer.parser.feed(chunk);
    final authenticates = lines.any(
      (line) => line is RuntimeRecord && _accumulator.acceptsBegin(line),
    );
    if (!authenticates) {
      if (peer.bytesRead > _maxPreAuthBytes) _dropPending(peer.socket);
      return;
    }
    _promote(peer, lines);
  }

  void _promote(_PendingPeer peer, List<RuntimeLine> lines) {
    peer.preAuthTimer?.cancel();
    _pending.remove(peer.socket);
    _dropAllPending();
    _connect?.cancel();
    _connection = peer.socket;
    _parser = peer.parser;
    _resetIdle();
    _feed(lines);
    if (_accumulator.error != null) {
      _end(StreamEnd.closed);
      return;
    }
    if (_accumulator.hasBegun && !_ended.isCompleted) {
      _attachInput(peer.socket);
    }
  }

  void _connectionLost(StreamEnd reason) {
    if (_ended.isCompleted || _recovering) return;
    final source = device;
    if (source is! JournalingDevice ||
        !_accumulator.hasBegun ||
        _accumulator.hasTerminal ||
        _accumulator.error != null) {
      _end(reason);
      return;
    }
    _idle?.cancel();
    _recovering = true;
    // A chunk may end mid-record or even mid-character. Only complete
    // records have been presented. The journal will supply the next one.
    _parser = null;
    _connection?.destroy();
    if (_launched) _readJournal(source);
  }

  void _onPeerClosed(_PendingPeer peer) {
    if (_connection == peer.socket) {
      _connectionLost(StreamEnd.closed);
    } else {
      _dropPending(peer.socket);
    }
  }

  void _dropPending(Socket socket) {
    final peer = _pending.remove(socket);
    if (peer == null) return;
    peer.preAuthTimer?.cancel();
    peer.subscription.cancel().ignore();
    socket.destroy();
  }

  void _dropAllPending() {
    for (final peer in _pending.values.toList()) {
      peer.preAuthTimer?.cancel();
      peer.subscription.cancel().ignore();
      peer.socket.destroy();
    }
    _pending.clear();
  }

  void _resetIdle() {
    _idle?.cancel();
    _idle = Timer(deadlines.idle, () => _connectionLost(StreamEnd.idleTimeout));
  }

  void _attachInput(Socket socket) {
    final openInput = input;
    if (openInput == null) return;
    void endInput() {
      if (!_ended.isCompleted) socket.close().ignore();
    }

    // A failed write (the console dropped off Wi-Fi) also ends the reading
    // side, which reports the lost connection; it must not surface here.
    socket.done.ignore();
    try {
      _forwarding = openInput().listen(
        (chunk) {
          if (_ended.isCompleted) return;
          try {
            socket.add(chunk);
          } on Object {
            endInput();
          }
        },
        onDone: endInput,
        onError: (Object _) => endInput(),
        cancelOnError: true,
      );
    } on Object {
      // This process has no usable stdin (or a single-subscription stream was
      // already listened to): close the sending side cleanly.
      endInput();
    }
  }

  void _onConnectTimeout() {
    if (_connection != null || _ended.isCompleted) return;
    _dropAllPending();
    if (device case final JournalingDevice journaling) {
      _readJournal(journaling);
    } else {
      _end(StreamEnd.connectTimeout);
    }
  }

  void _readJournal(JournalingDevice journaling) {
    final journalParser = RuntimeLineParser(expectedRunId: identity.runId);
    final prefix = _RecordPrefix();
    void feedJournal(List<RuntimeLine> lines) {
      var firstNew = 0;
      while (prefix.count < _delivered.count && firstNew < lines.length) {
        final line = lines[firstNew++];
        if (prefix.count == 0 &&
            (line is! RuntimeRecord ||
                line.fields['run_id'] != identity.runId)) {
          continue; // Old records before this launch.
        }
        if (line is! RuntimeRecord) {
          _end(StreamEnd.closed);
          return;
        }
        prefix.add(line);
        if (prefix.count == _delivered.count &&
            prefix.digest != _delivered.digest) {
          _end(StreamEnd.closed);
          return;
        }
      }
      _feed(lines.sublist(firstNew));
      final terminal = lines.any(
        (line) =>
            line is RuntimeRecord &&
            line.fields['run_id'] == identity.runId &&
            line.fields['event'] == 'terminal',
      );
      if (terminal || _accumulator.error != null) _end(StreamEnd.closed);
    }

    _journalSilent = Timer(
      deadlines.connect,
      () => _end(StreamEnd.connectTimeout),
    );
    _journal = journaling.journal().listen(
      (chunk) {
        if (_ended.isCompleted) return;
        _journalSilent?.cancel();
        feedJournal(journalParser.feed(chunk));
      },
      onDone: () {
        if (_ended.isCompleted) return;
        feedJournal(journalParser.close());
        _end(StreamEnd.closed);
      },
      onError: (Object _) => _end(StreamEnd.closed),
      cancelOnError: true,
    );
  }

  Future<void> _dispose() async {
    _connect?.cancel();
    _overall?.cancel();
    _idle?.cancel();
    _journalSilent?.cancel();
    _dropAllPending();
    await _journal?.cancel();
    await _forwarding?.cancel();
    await _accepting?.cancel();
    _connection?.destroy();
  }
}
