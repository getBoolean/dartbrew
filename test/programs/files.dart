// dart:io files and directories on the SD card (U6). Every line is
// deterministic: paths are relative to the app folder or fixed SD card paths.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

String _type(FileSystemEntity entity) => switch (entity) {
  Directory() => 'dir',
  File() => 'file',
  _ => 'other',
};

Future<void> main() async {
  // Directory.systemTemp is cleared at every start; a previous run leaves a
  // file in it below.
  final temp = Directory.systemTemp;
  print('temp:${temp.path}:${temp.existsSync()}:${temp.listSync().isEmpty}');
  print('cwd:${Directory.current.isAbsolute}');

  final cwd = Directory.current;
  final sandbox = temp.createTempSync('ctr_files_');
  try {
    Directory.current = sandbox;
    await _exerciseFiles(temp);
  } finally {
    Directory.current = cwd;
    sandbox.deleteSync(recursive: true);
  }
  File('${temp.path}/left_by_files_fixture.txt').writeAsStringSync('x');
}

Future<void> _exerciseFiles(Directory temp) async {
  final root = Directory('files_fixture');
  root.createSync();

  // Write, read back, append and truncate.
  final file = File('files_fixture/data.txt');
  file.writeAsStringSync('hello');
  print('write:${file.readAsStringSync()}:${file.lengthSync()}');
  file.writeAsStringSync(' world', mode: FileMode.append);
  print('append:${file.readAsStringSync()}:${file.lengthSync()}');
  final truncating = file.openSync(mode: FileMode.append);
  truncating.truncateSync(5);
  truncating.closeSync();
  print('truncate:${file.readAsStringSync()}:${file.lengthSync()}');

  await _shortReads(file);

  // A recursive listing reports every entry with its type.
  Directory('files_fixture/tree/a/b').createSync(recursive: true);
  File('files_fixture/tree/a/one.txt').writeAsStringSync('1');
  File('files_fixture/tree/a/b/two.txt').writeAsStringSync('2');
  final listed = [
    for (final entity in Directory(
      'files_fixture/tree',
    ).listSync(recursive: true))
      '${_type(entity)}:${entity.path}',
  ]..sort();
  for (final entry in listed) {
    print('list:$entry');
  }

  // Rename across folders, then a recursive delete leaves nothing behind.
  final moved = File('files_fixture/tree/a/one.txt')
      .renameSync('files_fixture/tree/a/b/moved.txt');
  print(
    'rename:${moved.readAsStringSync()}:'
    '${File('files_fixture/tree/a/one.txt').existsSync()}',
  );
  Directory('files_fixture/tree').deleteSync(recursive: true);
  print('delete:${Directory('files_fixture/tree').existsSync()}');

  // Missing paths.
  print('stat:${FileStat.statSync('files_fixture/missing').type}');
  try {
    File('/dartbrew_missing_file.txt').readAsStringSync();
    print('missing:read');
  } on PathNotFoundException {
    print('missing:PathNotFoundException');
  }

  await _accessModes(root);
  await _pathFailures(temp);
  await _pipeChecks();

  // Links and watching are unsupported and say so.
  try {
    Link('files_fixture/link').createSync('files_fixture/data.txt');
    print('link:created');
  } on FileSystemException catch (error) {
    print('link:${error.osError?.message}');
  }
  try {
    final subscription = root.watch().listen((_) {});
    await subscription.cancel();
    print('watch:listened');
  } on FileSystemException catch (error) {
    print('watch:${error.message}');
  }

  // RandomAccessFile reads and writes at offset 0, mid-file and the end.
  final bytes = File('files_fixture/random.txt')
    ..writeAsStringSync('0123456789');
  final random = bytes.openSync(mode: FileMode.append);
  for (final (position, text) in [(0, 'A'), (5, 'M'), (10, 'Z')]) {
    random.setPositionSync(position);
    random.writeStringSync(text);
  }
  final read = [
    for (final position in [0, 5, 10])
      String.fromCharCodes((random..setPositionSync(position)).readSync(1)),
  ];
  print('random:${read.join()}:${random.lengthSync()}');
  random.lockSync(FileLock.exclusive);
  random.unlockSync();
  // A seek alone must preserve every bit of the cursor, without actually
  // allocating a multi-gigabyte file. Exercise both native return paths.
  const wide = 0x80000001;
  random.setPositionSync(wide);
  final syncPosition = random.positionSync();
  await random.setPosition(0xffffffff);
  print('wide-offset:$syncPosition:${await random.position()}');
  random.setPositionSync(1);
  const tooLarge = 0x100000002;
  var rejected = 0;
  try {
    random.setPositionSync(tooLarge);
  } on FileSystemException {
    rejected++;
  }
  if (rejected != 1 || random.positionSync() != 1) {
    throw StateError('Oversized seek did not preserve the cursor');
  }
  try {
    await random.truncate(tooLarge);
  } on FileSystemException {
    rejected++;
  }
  if (random.lengthSync() != 11) {
    throw StateError('Oversized truncate changed the file');
  }
  print(
    'large-offset:$rejected:${random.positionSync()}:${random.lengthSync()}',
  );
  random.closeSync();
  print('random:${bytes.readAsStringSync()}');

  final alias = File('files_fixture/RANDOM.TXT');
  final identical = FileSystemEntity.identicalSync(bytes.path, alias.path);
  bytes.copySync(alias.path);
  bytes.renameSync(alias.path);
  print('case-alias:$identical:${alias.readAsStringSync()}');
  final dest = File('files_fixture/old.txt')..writeAsStringSync('old');
  await alias.rename(dest.path);
  print('replace:${alias.existsSync()}:${dest.readAsStringSync()}');
  final stat = dest.statSync();
  print(
    'timestamp:${stat.modified == dest.lastModifiedSync()}:'
    '${stat.accessed == dest.lastAccessedSync()}',
  );

  // "sdmc:/3ds/..." and "/3ds/..." are the same file.
  Directory('/3ds').createSync(recursive: true);
  const sdmc = 'sdmc:/3ds/dartbrew_files_fixture.txt';
  File(sdmc)
    ..createSync(exclusive: true)
    ..writeAsStringSync('same');
  final slash = File('/3ds/dartbrew_files_fixture.txt');
  print(
    'sdmc:${slash.readAsStringSync()}:'
    '${FileSystemEntity.identicalSync(sdmc, slash.path)}:'
    '${File(sdmc).absolute.path}',
  );
  slash.deleteSync();

  // Uri.base follows Directory.current, as on other platforms.
  print(
    'uri-base:${Uri.base.resolve('x').toFilePath() == File('x').absolute.path}',
  );

  // 40 concurrent asynchronous reads all complete.
  final shared = File('files_fixture/shared.txt')
    ..writeAsStringSync('x' * 1000);
  final reads = await Future.wait([
    for (var i = 0; i < 40; i++) shared.readAsString(),
  ]);
  print('concurrent:${reads.length}:${reads.every((r) => r.length == 1000)}');

  // Directory.createTemp creates unique directories with hardware entropy.
  final tempA = temp.createTempSync('ctr_fix_');
  final tempB = await temp.createTemp('ctr_fix_');
  final tempOk =
      tempA.existsSync() &&
      tempB.existsSync() &&
      tempA.path != tempB.path &&
      tempA.parent.path == temp.path &&
      tempB.parent.path == temp.path;
  tempA.deleteSync();
  tempB.deleteSync();
  print('create-temp:$tempOk');

  // GZipCodec and ZLibCodec round-trip cleanly via linked third_party/zlib.
  final sample = List<int>.generate(256, (i) => i);
  final gzipOk = _bytesEqual(gzip.decode(gzip.encode(sample)), sample);
  final zlibOk = _bytesEqual(zlib.decode(zlib.encode(sample)), sample);
  print('compression:$gzipOk:$zlibOk');

  root.deleteSync(recursive: true);
  print('cleanup:${root.existsSync()}');
}

Future<void> _shortReads(File file) async {
  const request = 1024 * 1024;
  final reader = await file.open();
  try {
    reader.setPositionSync(2);
    final tail = reader.readSync(request);
    if (tail.buffer.lengthInBytes >= request) {
      throw StateError('A short read retained the entire requested buffer');
    }
    final eof = await reader.read(request);
    await reader.setPosition(1);
    final data = await reader.read(request);
    reader.setPositionSync(3);
    final target = Uint8List(request);
    final count = await reader.readInto(target, 1);
    print(
      'short-reads:${String.fromCharCodes(tail)}:${eof.length}:'
      '${String.fromCharCodes(data)}:$count:'
      '${String.fromCharCodes(target, 1, 1 + count)}:${reader.positionSync()}',
    );

    // A second handle can append even if the first still reports the old size.
    file.writeAsStringSync(' world', mode: FileMode.append);
    final appended = await reader.read(request);
    print('after-append:${String.fromCharCodes(appended)}');

    // The native allocation size on CTR is signed and 32-bit.
    reader.setPositionSync(0);
    try {
      reader.readSync(1 << 32);
      throw StateError('Oversized read returned normally');
    } on FileSystemException {
      if (reader.positionSync() != 0) {
        throw StateError('Oversized read changed the cursor');
      }
    }
  } finally {
    await reader.close();
  }
}

Future<void> _accessModes(Directory root) async {
  final file = File('${root.path}/protected.bin')..writeAsBytesSync([1, 2, 3]);
  Future<void> denied(FutureOr<void> Function() operation) async {
    try {
      await operation();
      throw StateError('The open mode allowed an invalid operation');
    } on FileSystemException catch (error) {
      if (error.osError == null) rethrow;
    }
  }

  final readOnly = await file.open();
  try {
    await denied(() => readOnly.truncateSync(0));
    await denied(() => readOnly.truncate(1));
    await denied(() => readOnly.writeByteSync(4));
    await denied(() => readOnly.writeByte(5));
  } finally {
    await readOnly.close();
  }
  final writeOnly = file.openSync(mode: FileMode.writeOnlyAppend);
  try {
    writeOnly.setPositionSync(0);
    await denied(() => writeOnly.readSync(1));
    await denied(() => writeOnly.read(1));
  } finally {
    writeOnly.closeSync();
  }
  if (!_bytesEqual(file.readAsBytesSync(), [1, 2, 3])) {
    throw StateError('A denied operation changed the file');
  }
  print('access:read-only:write-only:unchanged');
}

Future<void> _pathFailures(Directory temp) async {
  for (final sync in [true, false]) {
    try {
      final file = File('');
      final opened = sync ? file.openSync() : await file.open();
      await opened.close();
      throw StateError('An empty filename was opened');
    } on PathNotFoundException {
      // An empty path must not open or identify the working directory.
    }
  }
  final saved = Directory.current;
  final removed = temp.createTempSync('deleted_cwd_');
  try {
    Directory.current = removed;
    removed.deleteSync();
    try {
      final stale = Directory.current;
      throw StateError('Deleted directory still reported as $stale');
    } on FileSystemException {
      // The absolute saved path must remain usable for recovery.
    }
  } finally {
    Directory.current = saved;
  }
  if (Directory.current.path != saved.path) {
    throw StateError('Could not restore working directory');
  }
  print('paths:empty-not-found:deleted-cwd:restored');
}

Future<void> _pipeChecks() async {
  for (final pipe in [Pipe.createSync(), await Pipe.create()]) {
    final buffer = [0, 128, 255];
    pipe.write.add(buffer);
    await pipe.write.flush();
    buffer[0] = 42;
    await pipe.write.addStream(Stream.value([65]));
    await pipe.write.close();
    final result = await pipe.read.expand((bytes) => bytes).toList();
    if (!_bytesEqual(result, [0, 128, 255, 65])) {
      throw StateError('Incorrect pipe bytes $result');
    }
    for (final makeHandle in [
      () => ResourceHandle.fromReadPipe(pipe.read),
      () => ResourceHandle.fromWritePipe(pipe.write),
    ]) {
      try {
        makeHandle();
        throw StateError('A local pipe exported a file descriptor');
      } on UnsupportedError catch (error) {
        if (!error.toString().contains('Pipe')) rethrow;
      }
    }
  }
  final paused = Pipe.createSync();
  final bytes = <int>[];
  final reader = paused.read.listen(bytes.addAll);
  reader.pause();
  paused.write.add([1, 2, 3]);
  final flushed = paused.write.flush();
  await Future<void>.delayed(Duration.zero);
  if (bytes.isNotEmpty) throw StateError('Read while paused');
  reader.resume();
  await flushed;
  final done = reader.asFuture<void>();
  await paused.write.close();
  await done;
  if (!_bytesEqual(bytes, [1, 2, 3])) throw StateError('Lost pipe bytes');
  final stopped = Pipe.createSync();
  await stopped.read.listen((_) {}).cancel();
  try {
    await stopped.write.addStream(Stream.value([4]));
    throw StateError('Wrote to a cancelled reader');
  } on FileSystemException {
    await stopped.write.close();
  }
  print('pipe:sync:async:bytes:eof:pause:cancel');
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
