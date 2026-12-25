// exit(n) ends the program at once (U7). The run is expected to fail with
// exit code 3: `dartbrew run --verdict` exits 3, and the journal's terminal
// record carries "outcome":"fail" and "exit_code":3 after a passing cleanup.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

void _sleep(SendPort ready) {
  ready.send(null);
  sleep(const Duration(seconds: 45));
  print('sleep:resumed');
}

Future<void> main() async {
  // The embedder must release all sleeping workers before joining the VM.
  final ready = ReceivePort();
  try {
    for (var i = 0; i < 3; i++) {
      await Isolate.spawn(_sleep, ready.sendPort);
    }
    await ready.take(3).drain<void>();
  } finally {
    ready.close();
  }
  await Future<void>.delayed(const Duration(milliseconds: 40));

  // Neither the pending timer nor the finally block runs after exit.
  Timer(const Duration(milliseconds: 50), () => print('timer:ran'));
  print('exit:3');
  // A partial stdout line still reaches the output before the end.
  stdout.write('partial line');
  try {
    exit(3);
  } finally {
    print('finally:ran');
  }
}
