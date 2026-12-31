import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../errors.dart';
import '../hot_reload/vm_service_uri.dart';
import 'run_identity.dart';
import 'stream.dart';
import 'tls_session.dart';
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

  /// Whether device teardown (such as a paired-link return receipt) succeeded.
  final bool returnConfirmed;

  /// Teardown error message when [returnConfirmed] is `false`.
  final String? cleanupError;

  const RunResult(
    this.verdict,
    this.exit,
    this.streamEnd, {
    this.returnConfirmed = true,
    this.cleanupError,
  });
}

/// Bidirectional byte connection over an accepted host-listener peer
/// (plaintext [RawSocket] or TLS [RawSecureSocket]).
abstract interface class PeerConnection {
  /// Incoming bytes from the peer; closes after peer EOF or [destroy].
  Stream<Uint8List> get stream;

  /// Enqueues raw [bytes] for delivery to the peer.
  void add(List<int> bytes);

  /// Encodes [text] as UTF-8 and enqueues it for delivery to the peer.
  void write(String text);

  /// Closes the write side once queued bytes finish flushing.
  void closeWrite();

  /// Immediately aborts the underlying socket and closes [stream]. Idempotent.
  void destroy();
}

/// [PeerConnection] backed by a [RawSocket] (including [RawSecureSocket]).
final class RawPeerConnection implements PeerConnection {
  final RawSocket _raw;
  final _writeQueue = Queue<Uint8List>();
  late final StreamController<Uint8List> _controller;
  StreamSubscription<RawSocketEvent>? _subscription;
  var _wantCloseWrite = false;
  var _writeClosed = false;
  var _readClosed = false;
  var _destroyed = false;

  RawPeerConnection(this._raw) {
    try {
      _raw.writeEventsEnabled = false;
    } on Object {
      // Underlying socket may already be closed.
    }
    _controller = StreamController<Uint8List>(
      onListen: _start,
      onPause: () {
        if (_destroyed) return;
        try {
          _raw.readEventsEnabled = false;
        } on Object {
          // Underlying socket may already be closed.
        }
      },
      onResume: () {
        if (_destroyed) return;
        try {
          _raw.readEventsEnabled = true;
        } on Object {
          // Underlying socket may already be closed.
        }
        scheduleMicrotask(_drainRead);
      },
      onCancel: destroy,
    );
  }

  @override
  Stream<Uint8List> get stream => _controller.stream;

  void _start() {
    if (_destroyed) return;
    _subscription = _raw.listen(
      _onEvent,
      onError: (Object error, StackTrace stack) {
        if (!_controller.isClosed) _controller.addError(error, stack);
        destroy();
      },
      onDone: destroy,
      cancelOnError: true,
    );
    scheduleMicrotask(_drainRead);
  }

  void _onEvent(RawSocketEvent event) {
    if (_destroyed) return;
    switch (event) {
      case RawSocketEvent.read:
        _drainRead();
      case RawSocketEvent.readClosed:
        _readClosed = true;
        _drainRead();
      case RawSocketEvent.write:
        _flushWrite();
      case RawSocketEvent.closed:
        _readClosed = true;
        _drainRead();
        destroy();
    }
  }

  void _drainRead() {
    if (_destroyed ||
        !_controller.hasListener ||
        _controller.isPaused ||
        _controller.isClosed) {
      return;
    }
    var drained = false;
    while (!_destroyed &&
        _controller.hasListener &&
        !_controller.isPaused &&
        !_controller.isClosed) {
      final Uint8List? chunk;
      try {
        if (_raw.available() <= 0) {
          drained = true;
          break;
        }
        chunk = _raw.read();
      } on Object {
        destroy();
        return;
      }
      if (chunk == null) {
        drained = true;
        break;
      }
      if (chunk.isNotEmpty && !_controller.isClosed) {
        _controller.add(chunk);
      }
    }
    if (drained && _readClosed && !_destroyed && !_controller.isClosed) {
      unawaited(_controller.close());
    }
  }

  void _flushWrite() {
    if (_destroyed) return;
    try {
      while (_writeQueue.isNotEmpty && !_destroyed) {
        final head = _writeQueue.first;
        final written = _raw.write(head);
        if (written <= 0) {
          _raw.writeEventsEnabled = true;
          return;
        }
        if (written < head.length) {
          _writeQueue.removeFirst();
          _writeQueue.addFirst(Uint8List.sublistView(head, written));
          _raw.writeEventsEnabled = true;
          return;
        }
        _writeQueue.removeFirst();
      }
      _raw.writeEventsEnabled = false;
      if (_wantCloseWrite && !_writeClosed && !_destroyed) {
        _writeClosed = true;
        _raw.shutdown(SocketDirection.send);
      }
    } on Object {
      destroy();
    }
  }

  @override
  void add(List<int> bytes) {
    if (_destroyed || _wantCloseWrite || bytes.isEmpty) return;
    _writeQueue.add(Uint8List.fromList(bytes));
    _flushWrite();
  }

  @override
  void write(String text) {
    if (text.isEmpty) return;
    add(utf8.encode(text));
  }

  @override
  void closeWrite() {
    if (_destroyed || _wantCloseWrite) return;
    _wantCloseWrite = true;
    _flushWrite();
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _writeQueue.clear();
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    unawaited(_raw.close().catchError((Object _) => _raw));
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
  }
}

/// Authenticates and accepts secondary connections on the run's host
/// listener without disturbing the primary runtime stream.
abstract interface class SecondarySocketAcceptor {
  /// Maximum bytes allowed on the first handshake line (excluding `\n`).
  int get maxAuthLineBytes;

  /// Deadline for completing the first handshake line.
  Duration get authTimeout;

  /// Returns `true` when [line] authenticates this secondary connection.
  bool authenticate(String line);

  /// Takes ownership of the authenticated [connection].
  ///
  /// [remainder] holds bytes received in the same chunk immediately after the
  /// handshake line's `\n`, and [data] delivers all subsequent chunks.
  void accept(
    PeerConnection connection,
    List<int> remainder,
    Stream<Uint8List> data,
  );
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
  required RawServerSocket listener,
  RunDeadlines deadlines = const RunDeadlines(),
  void Function(String text)? onOutput,
  void Function(String text)? onError,
  void Function(String text)? onCleanupError,
  void Function(VmServiceUri uri)? onVmService,
  void Function(IsolateLifecycleState state)? onIsolateState,
  SecondarySocketAcceptor? secondaryAcceptor,
  TlsSession? tlsSession,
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
      onVmService: onVmService,
      onIsolateState: onIsolateState,
      secondaryAcceptor: secondaryAcceptor,
      tlsSession: tlsSession,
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
          returnConfirmed: false,
          cleanupError: error.message,
        );
      }
    }
  }
  return result!;
}

final class _PendingPeer {
  final PeerConnection connection;
  final RuntimeLineParser parser;
  late final StreamSubscription<Uint8List> subscription;
  Timer? preAuthTimer;
  var bytesRead = 0;
  final firstLine = <int>[];
  var firstLineDone = false;

  _PendingPeer(this.connection, this.parser);
}

final class _PendingSecondary {
  final PeerConnection connection;
  late final StreamSubscription<Uint8List> subscription;
  Timer? authTimer;
  final line = <int>[];

  _PendingSecondary(this.connection);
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
  static const _maxPendingTls = 16;
  static const _maxPendingSecondary = 8;
  static const _maxPreAuthBytes = RuntimeLineParser.maxLineLength;
  static const _maxPreAuthTimeout = Duration(seconds: 3);
  static const _maxTlsHandshakeTimeout = Duration(seconds: 5);

  final RunDevice device;
  final RunIdentity identity;
  final RawServerSocket listener;
  final RunDeadlines deadlines;
  final void Function(String text)? onOutput;
  final void Function(String text)? onError;
  final void Function(VmServiceUri uri)? onVmService;
  final void Function(IsolateLifecycleState state)? onIsolateState;
  final SecondarySocketAcceptor? secondaryAcceptor;
  final TlsSession? tlsSession;
  final Stream<List<int>> Function()? input;

  final VerdictAccumulator _accumulator;
  final _ended = Completer<StreamEnd>();
  final _delivered = _RecordPrefix();
  bool _recovering = false;
  bool _launched = false;
  final _pending = <PeerConnection, _PendingPeer>{};
  final _pendingTls = <RawSocket>{};
  final _pendingSecondary = <PeerConnection, _PendingSecondary>{};

  RuntimeLineParser? _parser;
  PeerConnection? _connection;
  StreamSubscription<RawSocket>? _accepting;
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
    this.onVmService,
    this.onIsolateState,
    this.secondaryAcceptor,
    this.tlsSession,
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
      final event = _accumulator.addEvent(line);
      final isControlEvent =
          event is VmServiceEvent || event is IsolateStateEvent;
      if (_parser != null &&
          device is JournalingDevice &&
          _accumulator.hasBegun &&
          _accumulator.error == null &&
          line is RuntimeRecord &&
          !isControlEvent) {
        _delivered.add(line);
      }
      switch (event) {
        case null:
          break;
        case OutputEvent(:final record):
          if (record.stream == OutputStream.stderr && onError != null) {
            onError!(record.text);
          } else {
            onOutput?.call(record.text);
          }
        case VmServiceEvent(:final uri, :final tlsSha256):
          if (identity.hostTlsSha256 != null && tlsSha256 == null) {
            _accumulator.reject('vm_service missing tls_sha256 for TLS run');
            return;
          }
          final parsed = VmServiceUri.tryParse(
            uri,
            peerMatcher: device.acceptsPeer,
            tlsFingerprint: tlsSha256,
          );
          if (parsed == null) {
            _accumulator.reject('invalid vm_service uri');
            return;
          }
          onVmService?.call(parsed);
        case IsolateStateEvent(:final state):
          onIsolateState?.call(state);
      }
    }
  }

  void _onSocket(RawSocket raw) {
    bool expected;
    try {
      expected = device.acceptsPeer(raw.remoteAddress);
    } on SocketException {
      expected = false; // The peer is already gone.
    }
    if (!expected || _journal != null || _recovering || _ended.isCompleted) {
      unawaited(raw.close().catchError((Object _) => raw));
      return;
    }
    final session = tlsSession;
    if (session != null) {
      _upgradeTlsPeer(raw, session);
      return;
    }
    _acceptConnection(RawPeerConnection(raw));
  }

  void _upgradeTlsPeer(RawSocket raw, TlsSession session) {
    if (_pendingTls.length >= _maxPendingTls) {
      final oldest = _pendingTls.first;
      _pendingTls.remove(oldest);
      unawaited(oldest.close().catchError((Object _) => oldest));
    }
    _pendingTls.add(raw);
    final handshakeTimeout = deadlines.connect < _maxTlsHandshakeTimeout
        ? deadlines.connect
        : _maxTlsHandshakeTimeout;
    final handshake = RawSecureSocket.secureServer(
      raw,
      session.serverSecurityContext(),
    );
    unawaited(
      handshake
          .timeout(
            handshakeTimeout,
            onTimeout: () {
              unawaited(
                handshake.then(
                  (lateSocket) => unawaited(
                    lateSocket.close().catchError((Object _) => lateSocket),
                  ),
                  onError: (Object _) {},
                ),
              );
              throw TimeoutException(
                'TLS handshake timed out',
                handshakeTimeout,
              );
            },
          )
          .then(
            (upgraded) {
              if (!_pendingTls.remove(raw) ||
                  _journal != null ||
                  _recovering ||
                  _ended.isCompleted) {
                unawaited(upgraded.close().catchError((Object _) => upgraded));
                unawaited(raw.close().catchError((Object _) => raw));
                return;
              }
              _acceptConnection(RawPeerConnection(upgraded));
            },
            onError: (Object _) {
              _pendingTls.remove(raw);
              unawaited(raw.close().catchError((Object _) => raw));
            },
          ),
    );
  }

  void _acceptConnection(PeerConnection connection) {
    if (_journal != null || _recovering || _ended.isCompleted) {
      connection.destroy();
      return;
    }
    if (_connection != null) {
      final acceptor = secondaryAcceptor;
      if (acceptor == null) {
        connection.destroy();
        return;
      }
      _acceptSecondary(connection, acceptor);
      return;
    }
    if (_pending.length >= _maxPendingPeers) {
      _dropPending(_pending.keys.first);
    }
    final peer = _PendingPeer(
      connection,
      RuntimeLineParser(expectedRunId: identity.runId),
    );
    _pending[connection] = peer;
    final preAuthDuration = deadlines.connect < _maxPreAuthTimeout
        ? deadlines.connect
        : _maxPreAuthTimeout;
    peer.preAuthTimer = Timer(preAuthDuration, () => _dropPending(connection));
    peer.subscription = connection.stream.listen(
      (chunk) => _onChunk(peer, chunk),
      onDone: () => _onPeerClosed(peer),
      onError: (Object _) => _onPeerClosed(peer),
      cancelOnError: true,
    );
  }

  void _acceptSecondary(
    PeerConnection connection,
    SecondarySocketAcceptor acceptor,
  ) {
    if (_pendingSecondary.length >= _maxPendingSecondary) {
      _dropPendingSecondary(_pendingSecondary.keys.first);
    }
    final pending = _PendingSecondary(connection);
    _pendingSecondary[connection] = pending;
    pending.authTimer = Timer(
      acceptor.authTimeout,
      () => _dropPendingSecondary(connection),
    );
    pending.subscription = connection.stream.listen(
      (chunk) => _onSecondaryChunk(pending, acceptor, chunk),
      onDone: () => _dropPendingSecondary(connection),
      onError: (Object _) => _dropPendingSecondary(connection),
      cancelOnError: true,
    );
  }

  void _onSecondaryChunk(
    _PendingSecondary pending,
    SecondarySocketAcceptor acceptor,
    Uint8List chunk,
  ) {
    if (_ended.isCompleted || _recovering) {
      _dropPendingSecondary(pending.connection);
      return;
    }
    final newline = chunk.indexOf(0x0a);
    if (newline < 0) {
      if (pending.line.length + chunk.length > acceptor.maxAuthLineBytes) {
        _dropPendingSecondary(pending.connection);
        return;
      }
      pending.line.addAll(chunk);
      return;
    }
    if (pending.line.length + newline > acceptor.maxAuthLineBytes) {
      _dropPendingSecondary(pending.connection);
      return;
    }
    pending.line.addAll(chunk.sublist(0, newline));
    if (pending.line.isNotEmpty && pending.line.last == 0x0d) {
      pending.line.removeLast();
    }
    final String authLine;
    try {
      authLine = utf8.decode(pending.line);
    } on FormatException {
      _dropPendingSecondary(pending.connection);
      return;
    }
    if (!acceptor.authenticate(authLine)) {
      _dropPendingSecondary(pending.connection);
      return;
    }
    pending.authTimer?.cancel();
    _pendingSecondary.remove(pending.connection);
    final remainder = newline + 1 < chunk.length
        ? chunk.sublist(newline + 1)
        : const <int>[];
    _handoffSecondary(
      pending.connection,
      pending.subscription,
      acceptor,
      remainder,
    );
  }

  void _handoffSecondary(
    PeerConnection connection,
    StreamSubscription<Uint8List> subscription,
    SecondarySocketAcceptor acceptor,
    List<int> remainder,
  ) {
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(
      onPause: subscription.pause,
      onResume: subscription.resume,
      onCancel: () {
        connection.destroy();
        return subscription.cancel();
      },
    );
    subscription
      ..onData((chunk) {
        if (!controller.isClosed) controller.add(chunk);
      })
      ..onDone(() {
        if (!controller.isClosed) controller.close().ignore();
      })
      ..onError((Object error, StackTrace stack) {
        if (!controller.isClosed) controller.addError(error, stack);
      });
    acceptor.accept(connection, remainder, controller.stream);
  }

  void _onChunk(_PendingPeer peer, Uint8List chunk) {
    if (_ended.isCompleted || _recovering) return;
    if (_connection == peer.connection) {
      _resetIdle();
      _feed(_parser!.feed(chunk));
      if (_accumulator.error != null) _end(StreamEnd.closed);
      return;
    }
    final acceptor = secondaryAcceptor;
    if (acceptor != null && !peer.firstLineDone) {
      final newline = chunk.indexOf(0x0a);
      if (newline < 0) {
        if (peer.firstLine.length + chunk.length <= acceptor.maxAuthLineBytes) {
          peer.firstLine.addAll(chunk);
        } else {
          peer.firstLineDone = true;
          peer.firstLine.clear();
        }
      } else {
        peer.firstLineDone = true;
        if (peer.firstLine.length + newline <= acceptor.maxAuthLineBytes) {
          peer.firstLine.addAll(chunk.sublist(0, newline));
          if (peer.firstLine.isNotEmpty && peer.firstLine.last == 0x0d) {
            peer.firstLine.removeLast();
          }
          String? first;
          try {
            first = utf8.decode(peer.firstLine);
          } on FormatException {
            first = null;
          }
          peer.firstLine.clear();
          if (first != null && acceptor.authenticate(first)) {
            peer.preAuthTimer?.cancel();
            _pending.remove(peer.connection);
            final remainder = newline + 1 < chunk.length
                ? chunk.sublist(newline + 1)
                : const <int>[];
            _handoffSecondary(
              peer.connection,
              peer.subscription,
              acceptor,
              remainder,
            );
            return;
          }
        } else {
          peer.firstLine.clear();
        }
      }
    }
    peer.bytesRead += chunk.length;
    final lines = peer.parser.feed(chunk);
    final authenticates = lines.any(
      (line) => line is RuntimeRecord && _accumulator.acceptsBegin(line),
    );
    if (!authenticates) {
      if (peer.bytesRead > _maxPreAuthBytes) _dropPending(peer.connection);
      return;
    }
    _promote(peer, lines);
  }

  void _promote(_PendingPeer peer, List<RuntimeLine> lines) {
    peer.preAuthTimer?.cancel();
    _pending.remove(peer.connection);
    final acceptor = secondaryAcceptor;
    if (acceptor == null) {
      _dropAllPending();
    } else {
      _migratePendingToSecondary(acceptor);
    }
    _connect?.cancel();
    _connection = peer.connection;
    _parser = peer.parser;
    _resetIdle();
    _feed(lines);
    if (_accumulator.error != null) {
      _end(StreamEnd.closed);
      return;
    }
    if (_accumulator.hasBegun && !_ended.isCompleted) {
      _attachInput(peer.connection);
    }
  }

  void _migratePendingToSecondary(SecondarySocketAcceptor acceptor) {
    for (final other in _pending.values.toList()) {
      _pending.remove(other.connection);
      other.preAuthTimer?.cancel();
      if (other.firstLineDone ||
          _pendingSecondary.length >= _maxPendingSecondary) {
        other.subscription.cancel().ignore();
        other.connection.destroy();
        continue;
      }
      final migrated = _PendingSecondary(other.connection)
        ..subscription = other.subscription
        ..line.addAll(other.firstLine);
      other.firstLine.clear();
      _pendingSecondary[other.connection] = migrated;
      migrated.subscription
        ..onData((chunk) => _onSecondaryChunk(migrated, acceptor, chunk))
        ..onDone(() => _dropPendingSecondary(other.connection))
        ..onError((Object _) => _dropPendingSecondary(other.connection));
      migrated.authTimer = Timer(
        acceptor.authTimeout,
        () => _dropPendingSecondary(other.connection),
      );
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
    if (_connection == peer.connection) {
      _connectionLost(StreamEnd.closed);
    } else {
      _dropPending(peer.connection);
    }
  }

  void _dropPending(PeerConnection connection) {
    final peer = _pending.remove(connection);
    if (peer == null) return;
    peer.preAuthTimer?.cancel();
    peer.subscription.cancel().ignore();
    connection.destroy();
  }

  void _dropPendingSecondary(PeerConnection connection) {
    final peer = _pendingSecondary.remove(connection);
    if (peer == null) return;
    peer.authTimer?.cancel();
    peer.subscription.cancel().ignore();
    connection.destroy();
  }

  void _dropAllPending() {
    for (final peer in _pending.values.toList()) {
      peer.preAuthTimer?.cancel();
      peer.subscription.cancel().ignore();
      peer.connection.destroy();
    }
    _pending.clear();
  }

  void _dropAllPendingSecondary() {
    for (final peer in _pendingSecondary.values.toList()) {
      peer.authTimer?.cancel();
      peer.subscription.cancel().ignore();
      peer.connection.destroy();
    }
    _pendingSecondary.clear();
  }

  void _resetIdle() {
    _idle?.cancel();
    _idle = Timer(deadlines.idle, () => _connectionLost(StreamEnd.idleTimeout));
  }

  void _attachInput(PeerConnection connection) {
    final openInput = input;
    if (openInput == null) return;
    void endInput() {
      if (!_ended.isCompleted) connection.closeWrite();
    }

    try {
      _forwarding = openInput().listen(
        (chunk) {
          if (_ended.isCompleted) return;
          try {
            connection.add(chunk);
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
        if (line.fields['event'] == 'vm_service' ||
            line.fields['event'] == 'isolate_state') {
          continue;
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
    _dropAllPendingSecondary();
    for (final raw in _pendingTls.toList()) {
      unawaited(raw.close().catchError((Object _) => raw));
    }
    _pendingTls.clear();
    await _journal?.cancel();
    await _forwarding?.cancel();
    await _accepting?.cancel();
    _connection?.destroy();
  }
}
