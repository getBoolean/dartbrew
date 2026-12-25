import 'dart:ffi';

import '../../limits.dart' show exerciseLimits;

@Native<Int64 Function()>(symbol: 'probe_thread_count')
external int _threads();

@Native<Int64 Function()>(symbol: 'probe_thread_limit')
external int _limit();

Future<void> main() async {
  final initial = _threads();
  final limit = _limit();
  var peak = initial;
  if (initial < 1 || limit < initial) throw StateError('Thread lookup failed');
  await exerciseLimits(
    measure: true,
    sampleThreads: () {
      final count = _threads();
      if (count < 1 || count > limit) throw StateError('Invalid count: $count');
      if (count > peak) peak = count;
    },
  );
  print('threads:initial=$initial peak=$peak quota=$limit');
}
