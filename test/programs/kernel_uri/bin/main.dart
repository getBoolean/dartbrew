import 'dart:io';
import 'dart:isolate';

Future<void> main() async {
  final directory = await Directory.systemTemp.createTemp('uri-');
  final result = ReceivePort();
  final errors = ReceivePort();
  final done = ReceivePort();
  try {
    final child = File('${directory.path}/child with spaces.dill');
    for (final uri in [
      child.uri,
      Uri.parse('https://example.invalid/a.dill'),
    ]) {
      print('kernel-uri:reject-${uri.scheme}');
      try {
        await Isolate.spawnUri(uri, const [], null);
        throw StateError('Unexpectedly loaded $uri');
      } on IsolateSpawnException {
        // Both a missing file and a non-file URL must be rejected.
      } on UnsupportedError {
        if (uri.isScheme('file')) rethrow;
      }
    }
    print('kernel-uri:copy');
    await File('romfs:/data/child.dill').copy(child.path);
    print('kernel-uri:spawn');
    await Isolate.spawnUri(
      child.uri,
      const ['nested'],
      result.sendPort,
      onError: errors.sendPort,
      onExit: done.sendPort,
    );
    final message = await Future.any([result.first, errors.first])
        .timeout(const Duration(seconds: 30));
    if (message != 'nested:42') throw StateError('Unexpected reply: $message');
    await done.first.timeout(const Duration(seconds: 30));
    print('kernel-uri:$message');
  } finally {
    result.close();
    errors.close();
    done.close();
    await directory.delete(recursive: true);
  }
}
