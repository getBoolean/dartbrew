import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

Future<void> _holdIsolate(SendPort readyPort) async {
  final stop = ReceivePort();
  try {
    readyPort.send(stop.sendPort);
    await stop.first;
  } finally {
    stop.close();
  }
}

Future<void> main() =>
    exerciseLimits(measure: const bool.fromEnvironment('MEASURE_LIMITS'));

/// The standalone fixture needs no native module. The resource probe samples
/// the kernel's thread counters while the same isolates and buffers are live.
Future<void> exerciseLimits({
  required bool measure,
  void Function()? sampleThreads,
}) async {
  final baseline = measure ? ProcessInfo.currentRss : 0;
  var peak = baseline;
  // 1. Exhaust Dart old-gen heap until OutOfMemoryError is caught, clear
  //    retained chunks before printing/allocating, and verify recovery.
  var caughtOom = false;
  var allocatedChunks = 0;
  final chunks = <Uint8List>[];
  try {
    // 256 KiB chunks up to 256 MiB (well above CTR's capped old-gen heap).
    for (var i = 0; i < 1024; i++) {
      final block = Uint8List(256 * 1024);
      block[0] = i & 0xff;
      block[block.length - 1] = 0x5a;
      chunks.add(block);
      allocatedChunks++;
      if (measure) peak = ProcessInfo.maxRss;
    }
  } on OutOfMemoryError {
    chunks.clear();
    caughtOom = true;
  }
  // Verify the isolate can allocate and compute cleanly after OOM recovery.
  final postOom = Uint8List(64 * 1024);
  postOom[0] = 7;
  postOom[postOom.length - 1] = 9;
  final recovered = caughtOom && allocatedChunks > 0 && postOom[0] == 7;
  print('oom:$caughtOom:$recovered');
  if (measure) {
    print(
      'memory:baseline=$baseline peak=$peak '
      'retained=${allocatedChunks * 256 * 1024}',
    );
  }

  // 2. Spawn up to CTR's 32 live child-isolate limit and verify the 33rd fails
  //    with a catchable IsolateSpawnException, then drain and spawn again.
  const limit = 32;
  final readyPort = ReceivePort();
  final readyIterator = StreamIterator<Object?>(readyPort);
  final stopPorts = <SendPort>[];
  final exitPort = ReceivePort();
  final exitDone = Completer<void>();
  int? expectedExits;
  var exitedCount = 0;
  exitPort.listen((_) {
    exitedCount++;
    if (expectedExits != null &&
        exitedCount >= expectedExits! &&
        !exitDone.isCompleted) {
      exitDone.complete();
    }
  });

  var spawned = 0;
  var hitLimit = false;
  try {
    try {
      for (var i = 0; i < limit + 4; i++) {
        await Isolate.spawn(
          _holdIsolate,
          readyPort.sendPort,
          onExit: exitPort.sendPort,
        );
        if (await readyIterator.moveNext()) {
          stopPorts.add(readyIterator.current! as SendPort);
          spawned++;
          if (measure) peak = ProcessInfo.maxRss;
          sampleThreads?.call();
        }
      }
    } on IsolateSpawnException {
      hitLimit = true;
    }

    expectedExits = stopPorts.length;
    if (exitedCount >= expectedExits && !exitDone.isCompleted) {
      exitDone.complete();
    }
    for (final port in stopPorts) {
      port.send(null);
    }
    if (stopPorts.isNotEmpty) {
      await exitDone.future.timeout(const Duration(seconds: 10));
    }
  } finally {
    for (final port in stopPorts) {
      port.send(null);
    }
    await readyIterator.cancel();
    readyPort.close();
    exitPort.close();
  }

  // `onExit` fires right before the VM invokes `CleanupChildIsolate`, so allow
  // a brief bounded yield for the final child slot release on cooperative CTR.
  int? reused;
  for (var attempt = 0; attempt < 20; attempt++) {
    try {
      reused = await Isolate.run(() => 21 * 2);
      break;
    } on IsolateSpawnException {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
  print('isolates:${spawned == limit}:$hitLimit:${reused == 42}');
  if (measure) {
    print('children:live=$spawned peak=$peak');
  }
}
