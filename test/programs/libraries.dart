import 'dart:async';
// ignore: deprecated_member_use, unused_import
import 'dart:cli';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

final class _Token {
  final int id;
  _Token(this.id);
}

// Small frames stress the VM's native memory usage while walking a deep stack.
@pragma('vm:never-inline')
void _recurse() => _recurse();

bool _catchOverflow() {
  try {
    _recurse();
    return false;
  } on StackOverflowError catch (_, trace) {
    return trace.toString().isNotEmpty;
  }
}

bool _heapSnapshot(Directory directory) {
  final file = File('${directory.path}/state.heapsnapshot')
    ..writeAsStringSync('replace this file');
  developer.NativeRuntime.writeHeapSnapshotToFile(file.path);
  final reader = file.openSync();
  try {
    return ascii.decode(reader.readSync(8)) == 'dartheap' &&
        reader.lengthSync() > 8;
  } finally {
    reader.closeSync();
  }
}

Future<void> main() async {
  // 1. dart:core & dart:collection: 32/64-bit integer boundaries, BigInt,
  //    RegExp, Uri, and collection ordering.
  const min64 = -0x8000000000000000;
  const max64 = 0x7fffffffffffffff;
  final intOk =
      (min64 >>> 63) == 1 &&
      (max64 >>> 1) == 0x3fffffffffffffff &&
      (-1).toUnsigned(32) == 0xffffffff &&
      0xffffffff.toSigned(32) == -1 &&
      BigInt.from(2).modPow(BigInt.from(127), BigInt.from(1000000007)) ==
          BigInt.from(639816142) &&
      SplayTreeMap<int, String>.from({3: 'c', 1: 'a', 2: 'b'}).keys.join() ==
          '123' &&
      Uri.parse('https://example.com/a%20b?x=1#f').pathSegments.single ==
          'a b' &&
      RegExp(r'\p{L}+', unicode: true).stringMatch('123こんにちは456') == 'こんにちは';
  print('core-int:$intOk');
  final same = String.fromCharCodes([0x3a9, 0x394]);
  final unicodeOk =
      'straße'.toUpperCase() == 'STRASSE' &&
      'µÿß'.toUpperCase() == 'ΜŸSS' &&
      'Σßﬃ'.toUpperCase() == 'ΣSSFFI' &&
      'ΟΔΟΣ'.toLowerCase() == 'οδος' &&
      'İ'.toLowerCase() == 'i\u0307' &&
      'ﬃ\u0000ß'.toUpperCase() == 'FFI\u0000SS' &&
      '\ud800ab\udc00ß'.toUpperCase() == '\ud800AB\udc00SS' &&
      ('Aß' * 4096).toUpperCase() == 'ASS' * 4096 &&
      identical(same.toUpperCase(), same) &&
      RegExp(r'\p{Emoji}', unicode: true).hasMatch('🍎');
  print('core-unicode:$unicodeOk');

  // 2. DateTime UTC/local round-trip and monotonic Stopwatch.
  final utc = DateTime.utc(2026, 6, 15, 12, 30, 44);
  final local = utc.toLocal();
  final roundTrip = local.toUtc();
  final sw = Stopwatch()..start();
  var prevTicks = sw.elapsedTicks;
  var monotonic = true;
  var acc = 0;
  for (var i = 0; i < 20000; i++) {
    acc = (acc + i) & 0xffff;
    final nowTicks = sw.elapsedTicks;
    if (nowTicks < prevTicks) monotonic = false;
    prevTicks = nowTicks;
  }
  sw.stop();
  final timeOk =
      roundTrip == utc &&
      !local.isUtc &&
      local.timeZoneName == 'UTC' &&
      local.timeZoneOffset == Duration.zero &&
      DateTime(2026, 6, 15, 12, 30, 44) == local &&
      local.millisecondsSinceEpoch == utc.millisecondsSinceEpoch &&
      monotonic &&
      acc >= 0;
  print('core-time:$timeOk');

  // 3. Expando, WeakReference, and Finalizer contracts under GC pressure
  //    (without demanding deterministic collection timing).
  final expando = Expando<String>('ctr-meta');
  final strong = _Token(7);
  expando[strong] = 'attached';
  final weak = WeakReference<_Token>(strong);
  final finalizer = Finalizer<int>((_) {});
  final detachKey = Object();
  finalizer.attach(strong, 7, detach: detachKey);
  finalizer.detach(detachKey);
  var gcSink = 0;
  for (var i = 0; i < 64; i++) {
    gcSink += Uint8List(8192).length;
  }
  final gcOk =
      expando[strong] == 'attached' &&
      identical(weak.target, strong) &&
      gcSink == 64 * 8192;
  print('core-gc:$gcOk');
  print('core-stack:${_catchOverflow() && _catchOverflow()}');

  // 4. dart:convert: large JSON, Unicode/emoji UTF-8, malformed UTF-8, base64.
  final largeList = List<Map<String, Object>>.generate(
    200,
    (i) => {'i': i, 's': 'item-$i-αβγ-🎮'},
  );
  final encodedJson = jsonEncode({'items': largeList});
  final decodedJson = jsonDecode(encodedJson) as Map<String, Object?>;
  final decodedItems = decodedJson['items']! as List<Object?>;
  final utf8Text = 'CTR-日本語-🚀-é';
  final utf8RoundTrip = utf8.decode(utf8.encode(utf8Text)) == utf8Text;
  var malformedThrew = false;
  try {
    utf8.decode(const [0xff, 0xfe, 0x41]);
  } on FormatException {
    malformedThrew = true;
  }
  final malformedReplaced =
      utf8.decode(const [0xff, 0xfe, 0x41], allowMalformed: true) ==
      '\uFFFD\uFFFDA';
  final b64Ok =
      utf8.decode(base64Decode(base64Encode(utf8.encode('dartbrew')))) ==
      'dartbrew';
  final convertOk =
      decodedItems.length == 200 &&
      (decodedItems.last! as Map<String, Object?>)['s'] == 'item-199-αβγ-🎮' &&
      utf8RoundTrip &&
      malformedThrew &&
      malformedReplaced &&
      b64Ok;
  print('convert:$convertOk');

  // 5. dart:typed_data: unaligned + endian-specific ByteData, subviews, SIMD.
  final bd = ByteData(32);
  bd.setUint32(1, 0x12345678, Endian.little);
  bd.setUint32(5, 0x12345678, Endian.big);
  bd.setInt64(9, -0x0102030405060708, Endian.little);
  bd.setFloat64(17, 3.25, Endian.big);
  final view = Uint8List.sublistView(bd, 1, 9);
  final f4 = Float32x4(1.0, 2.0, 3.0, 4.0) + Float32x4(4.0, 3.0, 2.0, 1.0);
  final i4 = Int32x4(1, 2, 3, 4) + Int32x4(10, 20, 30, 40);
  final d2 = Float64x2(1.5, -2.25) + Float64x2(2.5, 6.25);
  final typedOk =
      bd.getUint32(1, Endian.little) == 0x12345678 &&
      bd.getUint32(5, Endian.big) == 0x12345678 &&
      view[0] == 0x78 &&
      view[4] == 0x12 &&
      bd.getInt64(9, Endian.little) == -0x0102030405060708 &&
      bd.getFloat64(17, Endian.big) == 3.25 &&
      f4.x == 5.0 &&
      f4.w == 5.0 &&
      i4.x == 11 &&
      i4.w == 44 &&
      d2.x == 4.0 &&
      d2.y == 4.0;
  print('typed-data:$typedOk');

  // 6. dart:math: deterministic Random, Random.secure(), and special doubles.
  final r1 = Random(42).nextInt(100000);
  final r2 = Random(42).nextInt(100000);
  final secure = Random.secure();
  final secureBytes = List<int>.generate(32, (_) => secure.nextInt(256));
  final distinctSecure = secureBytes.toSet().length > 1;
  final mathOk =
      r1 == r2 &&
      distinctSecure &&
      sqrt(9.0) == 3.0 &&
      sin(0.0) == 0.0 &&
      cos(0.0) == 1.0 &&
      double.nan.isNaN &&
      double.infinity.isInfinite;
  print('math:$mathOk');

  // 7. dart:async: runZonedGuarded, 1 ms Timer.periodic ordering & non-starvation.
  Object? zonedError;
  final zoneDone = Completer<void>();
  runZonedGuarded(
    () {
      scheduleMicrotask(() => throw StateError('zoned-boom'));
    },
    (error, _) {
      zonedError = error;
      if (!zoneDone.isCompleted) zoneDone.complete();
    },
  );
  await zoneDone.future;

  final ticks = <int>[];
  var microtasksRan = 0;
  final periodicDone = Completer<void>();
  Timer.periodic(const Duration(milliseconds: 1), (timer) {
    ticks.add(timer.tick);
    scheduleMicrotask(() => microtasksRan++);
    if (ticks.length >= 10) {
      timer.cancel();
      if (!periodicDone.isCompleted) periodicDone.complete();
    }
  });
  await periodicDone.future;
  await Future<void>.delayed(const Duration(milliseconds: 2));
  var orderedTicks = ticks.length == 10 && ticks.first >= 1;
  for (var i = 1; i < ticks.length; i++) {
    if (ticks[i] <= ticks[i - 1]) orderedTicks = false;
  }
  final asyncOk =
      zonedError is StateError && orderedTicks && microtasksRan == 10;
  print('async:$asyncOk');

  // 8. dart:developer without a VM service.
  developer.log('ctr-probe', name: 'libraries');
  developer.Timeline.startSync('ctr-span');
  developer.Timeline.finishSync();
  developer.postEvent('ctr.test', {'ok': true});
  final inspected = developer.inspect('ok');
  final debugged = developer.debugger(when: false);
  final serviceInfo = await developer.Service.getInfo();
  final devOk = inspected == 'ok' && !debugged && serviceInfo.serverUri == null;
  print('developer:$devOk');

  // 9. dart:io FAT32-safe edge cases: overwrite rename collision, readable
  //    modification timestamp, single-process no-op file lock, and large
  //    positional RandomAccessFile offset.
  final dir = Directory.systemTemp.createTempSync('ctr_lib_audit_');
  try {
    print('developer-heap:${_heapSnapshot(dir)}');
    final src = File('${dir.path}/src.bin')..writeAsStringSync('new-data');
    final dst = File('${dir.path}/dst.bin')..writeAsStringSync('old-data');
    src.renameSync(dst.path);
    final renameOk = !src.existsSync() && dst.readAsStringSync() == 'new-data';

    final modified = dst.lastModifiedSync().toUtc();
    final timeStampOk = modified.millisecondsSinceEpoch >= 0;

    final rafFile = File('${dir.path}/raf.bin');
    final raf = rafFile.openSync(mode: FileMode.write);
    try {
      raf.lockSync();
      raf.setPositionSync(65537);
      raf.writeFromSync(const [0xde, 0xad, 0xbe, 0xef]);
      raf.flushSync();
      raf.setPositionSync(65537);
      final readBack = raf.readSync(4);
      final offsetOk =
          raf.lengthSync() == 65541 &&
          readBack[0] == 0xde &&
          readBack[3] == 0xef;
      raf.truncateSync(1024);
      final truncOk = raf.lengthSync() == 1024;
      raf.unlockSync();
      print('io-fat32:${renameOk && timeStampOk && offsetOk && truncOk}');
    } finally {
      raf.closeSync();
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}
