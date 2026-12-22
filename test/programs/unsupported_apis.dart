// Verifies every permanently unsupported CTR API fails cleanly (with a
// catchable Dart exception or documented null/false return) without aborting
// the VM.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

Future<void> _expectCatchable(
  String name,
  FutureOr<void> Function() call,
  bool Function(Object error) matcher,
) async {
  try {
    await Future.sync(call).timeout(const Duration(seconds: 5));
    print('$name:unexpected-success');
  } catch (error) {
    print('$name:${matcher(error) ? 'ok' : 'wrong(${error.runtimeType})'}');
  }
}

Future<void> main() async {
  await _expectCatchable(
    'process_run',
    () => Process.run('echo', ['probe']),
    (e) => e is ProcessException,
  );
  await _expectCatchable(
    'process_start',
    () => Process.start('echo', ['probe']),
    (e) => e is ProcessException,
  );
  print('process_kill_pid:${Process.killPid(1) == false ? 'ok' : 'wrong'}');
  await _expectCatchable(
    'process_signal',
    () => ProcessSignal.sigint.watch().first,
    (e) => e is SignalException || e is UnsupportedError,
  );

  final temp = Directory.systemTemp.createTempSync('ctr_unsup_');
  try {
    await _expectCatchable(
      'link_create',
      () => Link('${temp.path}/lnk').createSync('${temp.path}/target'),
      (e) => e is FileSystemException,
    );
    await _expectCatchable(
      'dir_watch',
      () => temp.watch().first,
      (e) => e is FileSystemException || e is UnsupportedError,
    );

    final mtimeFile = File('${temp.path}/mtime.txt')..writeAsStringSync('x');
    await _expectCatchable(
      'file_set_mtime',
      () => mtimeFile.setLastModifiedSync(DateTime.utc(2026, 6, 15, 12, 0, 0)),
      (e) => e is FileSystemException,
    );

    await _expectCatchable('isolate_spawn_uri', () async {
      final isolate = await Isolate.spawnUri(
        Uri.parse('file:///missing.dart'),
        const [],
        null,
      );
      isolate.kill();
    }, (e) => e is IsolateSpawnException);

    var resolvePkgOk = false;
    try {
      final resolvedPkg = await Isolate.resolvePackageUri(
        Uri.parse('package:nonexistent/foo.dart'),
      );
      resolvePkgOk = resolvedPkg == null;
    } on UnsupportedError {
      resolvePkgOk = true;
    }
    print('isolate_resolve_pkg:${resolvePkgOk ? 'ok' : 'wrong'}');

    await _expectCatchable('socket_ipv6', () async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
      await s.close();
    }, (e) => e is SocketException);

    await _expectCatchable('socket_unix', () async {
      final s = await ServerSocket.bind(
        InternetAddress(
          '${temp.path}/probe.sock',
          type: InternetAddressType.unix,
        ),
        0,
      );
      await s.close();
    }, (e) => e is SocketException);

    await _expectCatchable('socket_ipv6_multicast', () async {
      final dgram = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      try {
        dgram.joinMulticast(InternetAddress('ff02::1'));
      } finally {
        dgram.close();
      }
    }, (e) => e is OSError || e is SocketException);

    await _expectCatchable(
      'ffi_open_missing',
      () => DynamicLibrary.open('libctr_nonexistent_probe.so'),
      (e) => e is ArgumentError,
    );
  } finally {
    temp.deleteSync(recursive: true);
  }
}
