// Measure the main isolate while two mutators stay in synchronous Dart code.
// Keep this separate from the golden tests. Emulator timing is host-dependent.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

void _busy((int, SendPort) input) {
  final (id, report) = input;
  final clock = Stopwatch()..start();
  var next = 0;
  var value = id;
  // Bound the loop even if the parent fails to schedule a kill.
  while (clock.elapsedMilliseconds < 8000) {
    for (var i = 0; i < 8192; i++) {
      value = (value * 33 + i) & 0x7fffffff;
    }
    final elapsed = clock.elapsedMilliseconds;
    if (elapsed >= next) {
      report.send((id, value));
      next = elapsed + 50;
    }
  }
  throw StateError('Worker outlived the scheduling window');
}

Future<void> main() async {
  final loopback = InternetAddress.loopbackIPv4;
  final server = await ServerSocket.bind(loopback, 0);
  final workers = <Isolate>[];
  final events = ReceivePort();
  final reports = [0, 0];
  final ready = Completer<void>();
  final exits = Completer<void>();
  var exited = 0;
  Object? failure;
  events.listen((message) {
    if (message case (final int id, int _)) {
      reports[id]++;
      if (!ready.isCompleted && reports.every((count) => count > 0)) {
        ready.complete();
      }
    } else if (message == null) {
      if (++exited == 2) exits.complete();
    } else {
      failure = message;
    }
  });

  Socket? client;
  Socket? peer;
  Timer? heartbeat;
  const deadline = Duration(seconds: 3);
  try {
    final accepted = server.first;
    final socket = client = await Socket.connect(loopback, server.port);
    final echo = peer = await accepted;
    for (final endpoint in [socket, echo]) {
      endpoint.setOption(SocketOption.tcpNoDelay, true);
    }
    echo.listen(echo.add, onError: (Object e) => failure = e);
    final bytes = StreamIterator<int>(socket.expand((chunk) => chunk));
    Future<void> roundTrip(int sequence) async {
      socket.add([sequence]);
      await socket.flush();
      if (!await bytes.moveNext() || bytes.current != sequence) {
        throw StateError('Loopback echo mismatch at $sequence');
      }
    }

    await roundTrip(0).timeout(deadline);
    for (var id = 0; id < 2; id++) {
      workers.add(
        await Isolate.spawn(
          _busy,
          (id, events.sendPort),
          onError: events.sendPort,
          onExit: events.sendPort,
        ),
      );
    }
    await ready.future.timeout(deadline);

    final initial = [...reports];
    final clock = Stopwatch()..start();
    const period = Duration(milliseconds: 20);
    var last = 0;
    var maxJitter = 0;
    var pulses = 0;
    final sampled = Completer<void>();
    heartbeat = Timer.periodic(period, (_) {
      final now = clock.elapsedMicroseconds;
      // Measure between actual callbacks so skipped timer ticks count.
      maxJitter = max(maxJitter, (now - last - period.inMicroseconds).abs());
      last = now;
      if (++pulses == 20) sampled.complete();
    });

    var slowest = 0;
    const count = 20;
    for (var sequence = 1; sequence <= count; sequence++) {
      await Future<void>.delayed(period);
      final sent = clock.elapsedMicroseconds;
      await roundTrip(sequence).timeout(deadline);
      slowest = max(slowest, clock.elapsedMicroseconds - sent);
    }
    await sampled.future.timeout(deadline);
    heartbeat.cancel();
    maxJitter = max(
      maxJitter,
      clock.elapsedMicroseconds - last - period.inMicroseconds,
    );
    final progress = min(reports[0] - initial[0], reports[1] - initial[1]);
    if (failure != null || exited != 0 || progress < 2) {
      throw StateError('Both workers must stay active: $reports $failure');
    }
    print(
      'schedule:workers=2 progress=$progress pulses=$pulses '
      'jitter_us=$maxJitter echoes=$count slowest_us=$slowest',
    );
    if (maxJitter >= 100000 || slowest >= 200000 || slowest == 0) {
      throw StateError('Scheduling limits exceeded');
    }
  } finally {
    heartbeat?.cancel();
    for (final worker in workers) {
      worker.kill(priority: Isolate.immediate);
    }
    client?.destroy();
    peer?.destroy();
    await server.close();
    try {
      if (workers.length == 2) await exits.future.timeout(deadline);
    } finally {
      events.close();
    }
  }
}
