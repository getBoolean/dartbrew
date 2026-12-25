// Public isolates: Isolate.spawn, Isolate.run, Isolate.exit, SendPort /
// ReceivePort, TransferableTypedData, Capability pause/resume/kill, onExit /
// onError, concurrent cooperative fan-out, and catchable Isolate.spawnUri.
import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

void _echoWorker(SendPort replyTo) {
  final inbox = ReceivePort();
  replyTo.send(inbox.sendPort);
  inbox.listen((message) {
    if (message == 'done') {
      inbox.close();
      return;
    }
    replyTo.send('echo:$message');
  });
}

void _exitWorker(SendPort replyTo) {
  Isolate.exit(replyTo, 6 * 7);
}

void _transferWorker(List<Object?> args) {
  final replyTo = args[0]! as SendPort;
  final data = args[1]! as TransferableTypedData;
  final bytes = data.materialize().asUint8List();
  var sum = 0;
  for (final b in bytes) {
    sum += b;
  }
  replyTo.send(sum);
}

void _timerWorker(List<Object?> args) {
  final id = args[0]! as int;
  final replyTo = args[1]! as SendPort;
  Timer(Duration(milliseconds: 10 * (id + 1)), () {
    replyTo.send(id * id);
  });
}

void _waitingWorker(SendPort replyTo) {
  final port = ReceivePort();
  replyTo.send(port.sendPort);
}

void _busyWorker(SendPort replyTo) {
  final deadline = Stopwatch()..start();
  replyTo.send('started');
  // The bound turns a missed scheduling interrupt into a failure rather than
  // leaving an unkillable loop on the console.
  while (deadline.elapsedMilliseconds < 5000) {}
  replyTo.send('ran to completion');
}

void _errorWorker(Object? _) {
  throw StateError('worker-boom');
}

void _pausableWorker(SendPort replyTo) {
  replyTo.send('resumed');
}

Future<void> main() async {
  // 1. Isolate.spawn + bidirectional ReceivePort/SendPort.
  final echoInbox = ReceivePort();
  final echoEvents = StreamIterator<Object?>(echoInbox);
  final echoExit = ReceivePort();
  await Isolate.spawn(
    _echoWorker,
    echoInbox.sendPort,
    onExit: echoExit.sendPort,
  );
  await echoEvents.moveNext();
  final echoOutbox = echoEvents.current! as SendPort;
  echoOutbox.send('ping');
  await echoEvents.moveNext();
  final echoReply = echoEvents.current! as String;
  echoOutbox.send('done');
  await echoExit.first;
  await echoEvents.cancel();
  echoInbox.close();
  print('spawn:$echoReply');

  // 2. Isolate.run return value and error propagation.
  final computed = await Isolate.run(() => 20 + 22);
  String runError = 'none';
  try {
    await Isolate.run<int>(() => throw FormatException('bad-input'));
  } on FormatException catch (e) {
    runError = e.message;
  }
  print('run:$computed:$runError');

  // 3. Isolate.exit zero-copy handoff.
  final exitPort = ReceivePort();
  await Isolate.spawn(_exitWorker, exitPort.sendPort);
  final exitValue = await exitPort.first;
  print('exit:$exitValue');

  // 4. TransferableTypedData round-trip.
  final transferPort = ReceivePort();
  final payload = TransferableTypedData.fromList([
    Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
  ]);
  await Isolate.spawn(_transferWorker, [transferPort.sendPort, payload]);
  final transferSum = await transferPort.first;
  print('transfer:$transferSum');

  // 5. Paused spawn + resume + onExit.
  final pausedInbox = ReceivePort();
  final pausedExit = ReceivePort();
  final pausedIso = await Isolate.spawn(
    _pausableWorker,
    pausedInbox.sendPort,
    paused: true,
    onExit: pausedExit.sendPort,
  );
  pausedIso.resume(pausedIso.pauseCapability!);
  final resumedMsg = await pausedInbox.first;
  await pausedExit.first;
  print('pause-resume:$resumedMsg');

  // 6. Kill an idle isolate waiting on a ReceivePort and observe onExit.
  final waitPort = ReceivePort();
  final killExit = ReceivePort();
  final killable = await Isolate.spawn(
    _waitingWorker,
    waitPort.sendPort,
    onExit: killExit.sendPort,
  );
  await waitPort.first;
  killable.kill(priority: Isolate.immediate);
  await killExit.first;
  print('kill:ok');

  final busyEvents = ReceivePort();
  final busy = await Isolate.spawn(
    _busyWorker,
    busyEvents.sendPort,
    onExit: busyEvents.sendPort,
  );
  try {
    await for (final event in busyEvents) {
      if (event == null) break;
      if (event != 'started') throw StateError('Busy isolate starved parent');
      busy.kill(priority: Isolate.immediate);
    }
  } finally {
    busyEvents.close();
  }
  print('kill-busy:ok');

  // 7. Error listener with errorsAreFatal: false.
  final errorPort = ReceivePort();
  final errExit = ReceivePort();
  await Isolate.spawn(
    _errorWorker,
    null,
    errorsAreFatal: false,
    onError: errorPort.sendPort,
    onExit: errExit.sendPort,
  );
  final errPayload = (await errorPort.first) as List<Object?>;
  await errExit.first;
  final errText = '${errPayload.first}';
  print('on-error:${errText.contains('worker-boom')}');

  // 8. Concurrent cooperative fan-out (6 isolates sharing the 4-worker pool).
  final fanOutFutures = <Future<int>>[];
  for (var i = 0; i < 6; i++) {
    final port = ReceivePort();
    fanOutFutures.add(
      Isolate.spawn(_timerWorker, [
        i,
        port.sendPort,
      ]).then((_) async => (await port.first) as int),
    );
  }
  final squares = await Future.wait(fanOutFutures);
  print('fan-out:${squares.join(',')}');

  // 9. A missing script must fail cleanly in both AOT and JIT.
  String spawnUriResult = 'unexpected';
  try {
    await Isolate.spawnUri(Uri.parse('file:///missing.dart'), const [], null);
  } on IsolateSpawnException catch (e) {
    spawnUriResult =
        (e.message.contains('Isolate.spawnUri') ||
            e.message.contains('no library tag handler'))
        ? 'unsupported'
        : 'other:${e.message}';
  }
  print('spawn-uri:$spawnUriResult');
}
