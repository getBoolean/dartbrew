import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartbrew_channels/dartbrew_channels.dart';

final class CtrAbiProbe extends Struct {
  @Uint8()
  external int tag;

  @Int32()
  external int count;

  @Int64()
  external int wide;

  @Double()
  external double ratio;
}

@Native<Int32 Function(Int32, Int32)>(symbol: 'ctr_ffi_add')
external int ctrFfiAdd(int a, int b);

@Native<Int32 Function(Int32)>(symbol: 'ctr_cpp_vector_sum')
external int ctrCppVectorSum(int n);

@Native<Int32 Function()>(symbol: 'ctr_abi_probe_sizeof')
external int ctrAbiProbeSizeof();

@Native<Int32 Function(Char)>(symbol: 'ctr_abi_char')
external int ctrAbiChar(int value);

@Native<Uint32 Function(WChar)>(symbol: 'ctr_abi_wchar')
external int ctrAbiWChar(int value);

@Native<UintPtr Function(UintPtr)>(symbol: 'ctr_abi_uintptr')
external int ctrAbiUintPtr(int value);

bool _checkIntegerAbi() {
  final storage = nativeAlloc(sizeOf<UintPtr>());
  try {
    storage.cast<Int8>().value = -42;
    final char = storage.cast<Char>().value;
    storage.cast<Int32>().value = -42;
    final wideChar = storage.cast<WChar>().value;
    storage.cast<IntPtr>().value = 0x80000000;
    final highBit = storage.cast<UintPtr>().value;
    return char == 214 &&
        ctrAbiChar(-42) == char &&
        wideChar == 0xffffffd6 &&
        ctrAbiWChar(-42) == wideChar &&
        highBit == 0x80000000 &&
        ctrAbiUintPtr(highBit) == highBit;
  } finally {
    nativeFree(storage);
  }
}

@Native<Int32 Function(Pointer<CtrAbiProbe>)>(symbol: 'ctr_abi_probe_check')
external int ctrAbiProbeCheck(Pointer<CtrAbiProbe> p);

@Native<Int32 Function(Int8, Uint8)>(symbol: 'ctr_abi_layout')
external int ctrAbiLayout(int negative, int positive);

@Native<CtrAbiProbe Function(CtrAbiProbe, Int64)>(symbol: 'ctr_abi_roundtrip')
external CtrAbiProbe ctrAbiRoundtrip(CtrAbiProbe value, int delta);

typedef _Callback = Int32 Function(Int32);

@Native<Int32 Function(Pointer<NativeFunction<_Callback>>, Int32)>(
  symbol: 'ctr_invoke_callback',
)
external int ctrInvokeCallback(
  Pointer<NativeFunction<_Callback>> fn,
  int value,
);

@Native<Void Function(Pointer<Void>)>(symbol: 'ctr_release_buffer')
external void releaseBuffer(Pointer<Void> buffer);

@Native<Uint32 Function()>(symbol: 'ctr_released_buffers')
external int releasedBuffers();

@Native<Int32 Function(Pointer<Uint8>, Int32)>(symbol: 'ctr_read_ends')
external int readEnds(Pointer<Uint8> buffer, int length);

final class _Buffer implements Finalizable {
  static final _finalizer = NativeFinalizer(
    DynamicLibrary.process().lookup('ctr_release_buffer'),
  );
  static const length = 65536;
  final pointer = nativeAlloc(length).cast<Uint8>();

  _Buffer() {
    if (pointer == nullptr) throw StateError('Allocation failed');
    _finalizer.attach(this, pointer.cast(), detach: this, externalSize: length);
  }

  void close() {
    _finalizer.detach(this);
    releaseBuffer(pointer.cast());
  }
}

// Keep the owner reachable while exercising native memory across allocations.
// Explicit detach and close are observable without assuming prompt GC.
bool _externalMemory() {
  final before = releasedBuffers();
  final buffer = _Buffer();
  final bytes = buffer.pointer.asTypedList(_Buffer.length);
  try {
    bytes.first = 17;
    for (var i = 0; i < 96; i++) {
      final scratch = Uint8List(65536)..last = i;
      bytes.last = scratch.last;
    }
    if (readEnds(buffer.pointer, bytes.length) != 112 ||
        releasedBuffers() != before)
      return false;
  } finally {
    buffer.close();
  }
  return releasedBuffers() == before + 1;
}

@Native<Double Function(Int32, Double, Int64, Double)>(
  symbol: 'ctr_abi_mixed_call',
)
external double ctrAbiMixedCall(int i1, double d1, int i2, double d2);

@Native<Int32 Function(Pointer<Void>, Int64)>(
  symbol: 'ctr_post_array_from_thread',
)
external int ctrPostArrayFromThread(Pointer<Void> apiData, int portId);

@Native<Int32 Function()>(symbol: 'ctr_register_channel_handlers')
external int ctrRegisterChannelHandlers();

@Native<Pointer<Void> Function(IntPtr)>(symbol: 'dartbrew_channel_alloc')
external Pointer<Void> nativeAlloc(int size);

@Native<Void Function(Pointer<Void>)>(symbol: 'dartbrew_channel_free')
external void nativeFree(Pointer<Void> ptr);

// Capture the actual request and native reply so Flutter's own codec can
// verify both directions independently of the CTR codec.
final class _MathTrace implements BinaryMessenger {
  _MathTrace(this.delegate);

  final BinaryMessenger delegate;

  @override
  Future<Uint8List?> send(String channel, Uint8List? message) async {
    final reply = await delegate.send(channel, message);
    if (message != null && reply != null) {
      print(
        'flutter-wire:$channel:${base64Encode(message)}:${base64Encode(reply)}',
      );
    }
    return reply;
  }

  @override
  void setMessageHandler(String channel, BinaryMessageHandler? handler) {
    delegate.setMessageHandler(channel, handler);
  }
}

Future<void> main() async {
  // 1. Static @Native + DynamicLibrary.process() + executable() + C++ std::vector
  final addDirect = ctrFfiAdd(2, 3);
  final addProc = DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'ctr_ffi_add',
      )(10, 32);
  final cppSum = DynamicLibrary.executable()
      .lookupFunction<Int32 Function(Int32), int Function(int)>(
        'ctr_cpp_vector_sum',
      )(5);
  var missingRejected = false;
  try {
    DynamicLibrary.process().lookup<Void>('definitely_not_exported');
  } on ArgumentError {
    missingRejected = true;
  }
  print('static-ffi:$addDirect:$addProc:$cppSum:$missingRejected');

  // 2. C ABI oracle (Abi.ctrArm, struct layout, mixed int64 + double args)
  final abiOk = Abi.current() == Abi.ctrArm && _checkIntegerAbi();
  final sizeMatch = sizeOf<CtrAbiProbe>() == ctrAbiProbeSizeof();
  final probePtr = nativeAlloc(sizeOf<CtrAbiProbe>()).cast<CtrAbiProbe>();
  int structCheck;
  bool byValue;
  try {
    probePtr.ref
      ..tag = 0x5a
      ..count = -123456
      ..wide = 0x1122334455667788
      ..ratio = 3.5;
    structCheck = ctrAbiProbeCheck(probePtr);
    final copy = ctrAbiRoundtrip(probePtr.ref, 0x100000001);
    byValue =
        copy.tag == 0xa5 &&
        copy.count == -123455 &&
        copy.wide == 0x1122334555667789 &&
        copy.ratio == 7.0 &&
        ctrAbiProbeCheck(probePtr) == 0;
  } finally {
    nativeFree(probePtr.cast<Void>());
  }
  final mixed = ctrAbiMixedCall(10, 1.5, 1000000000000, 2.25);
  final mixedOk = (mixed - 1000000000013.75).abs() < 1e-6;
  print('abi-oracle:$abiOk:$sizeMatch:${structCheck == 0}:$mixedOk');
  print(
    'abi-layout:${ctrAbiLayout(-1, 255) == 1}:$byValue:${_externalMemory()}',
  );

  // 3. dart_api_dl: native thread posts Int32List via Dart_PostCObject_DL
  final receivePort = ReceivePort();
  final posted = ctrPostArrayFromThread(
    NativeApi.initializeApiDLData,
    receivePort.sendPort.nativePort,
  );
  final received = await receivePort.first.timeout(const Duration(seconds: 5));
  receivePort.close();
  final listOk =
      posted == 1 &&
      received is Int32List &&
      received.length == 4 &&
      received[0] == 10 &&
      received[3] == 40;
  final integerPort = ReceivePort();
  try {
    final process = DynamicLibrary.process();
    final executable = DynamicLibrary.executable();
    const name = 'Dart_PostInteger';
    final postInteger = executable
        .lookupFunction<Bool Function(Int64, Int64), bool Function(int, int)>(
          name,
        );
    const payload = 0x123456789abc;
    final apiOk =
        process.providesSymbol(name) &&
        process.providesSymbol('printf') &&
        process.lookup<Void>('Dart_Invoke').address != 0 &&
        process.lookup<Void>('Dart_Invoke') ==
            executable.lookup<Void>('Dart_Invoke') &&
        !process.providesSymbol('Dart_NonexistentApi') &&
        postInteger(integerPort.sendPort.nativePort, payload) &&
        await integerPort.first.timeout(const Duration(seconds: 5)) == payload;
    print('dart-api-dl:${listOk && apiOk}');
  } finally {
    integerPort.close();
  }

  // 4. dartbrew_channels: MethodChannel + PlatformException + MissingPlugin + native->Dart
  final messenger = FfiBinaryMessenger();
  try {
    final regOk = ctrRegisterChannelHandlers() == 1;
    final mathChannel = MethodChannel(
      'ctr/math',
      messenger: _MathTrace(messenger),
    );
    final sum = await mathChannel.invokeMethod<int>('add', <int>[2, 3]);
    var platformErrOk = false;
    try {
      await mathChannel.invokeMethod<void>('fail');
    } on PlatformException catch (e) {
      platformErrOk = e.code == 'E_DEMO' && e.message == 'bad';
    }
    var missingPluginOk = false;
    try {
      await mathChannel.invokeMethod<void>('unknown');
    } on MissingPluginException {
      missingPluginOk = true;
    }

    final eventCompleter = Completer<String>();
    final ackCompleter = Completer<String>();
    final eventsChannel = BasicMessageChannel<Object?>(
      'ctr/events',
      const StandardMessageCodec(),
      messenger: messenger,
    );
    final ackChannel = BasicMessageChannel<Object?>(
      'ctr/event_ack',
      const StandardMessageCodec(),
      messenger: messenger,
    );
    eventsChannel.setMessageHandler((msg) async {
      if (!eventCompleter.isCompleted) eventCompleter.complete(msg.toString());
      return 'pong-from-dart';
    });
    ackChannel.setMessageHandler((msg) async {
      if (!ackCompleter.isCompleted) ackCompleter.complete(msg.toString());
      return null;
    });
    final triggerChannel = MethodChannel('ctr/trigger', messenger: messenger);
    await triggerChannel.invokeMethod<bool>('go');
    final ev = await eventCompleter.future.timeout(const Duration(seconds: 5));
    final ack = await ackCompleter.future.timeout(const Duration(seconds: 5));
    print('channels:$regOk:$sum:$platformErrOk:$missingPluginOk:$ev:$ack');
  } finally {
    messenger.close();
  }

  // Reuse local request 1 across two messengers. The native handler tries
  // replying to the previous request before it replies to the current one.
  const lifetime = 'ctr/lifetime';
  const wait = Duration(seconds: 5);
  final old = FfiBinaryMessenger();
  final pending = old
      .send(lifetime, Uint8List.fromList([1]))
      .then<bool>((_) => false, onError: (Object error) => error is StateError);
  old.close();
  final cancelled = await pending.timeout(wait);
  final current = FfiBinaryMessenger();
  try {
    var blocked = false;
    try {
      FfiBinaryMessenger().close();
    } on StateError {
      blocked = true;
    }
    final first = await current
        .send(lifetime, Uint8List.fromList([2]))
        .timeout(wait);
    final empty = await current.send(lifetime, Uint8List(0)).timeout(wait);
    final absent = await current.send(lifetime, null).timeout(wait);
    print(
      'channel-lifetime:$blocked:$cancelled:${first?.single == 2}:'
      '${empty != null && empty.isEmpty}:${absent == null}',
    );
    final delayed = current.send(lifetime, Uint8List.fromList([1]));
    final immediate = current.send(lifetime, Uint8List.fromList([3]));
    final replies = await Future.wait([delayed, immediate]).timeout(wait);
    print('channel-reordering:${replies[0]?.single}:${replies[1]?.single}');
  } finally {
    current.close();
  }

  // 5. NativeCallable & DynamicLibrary.open: catchable Luma3DS error on Azahar
  //    or real execution on Luma3DS hardware.
  var callbackStatus = 'unexpected';
  try {
    final cb = NativeCallable<Int32 Function(Int32)>.isolateLocal(
      (int x) => x + 1,
      exceptionalReturn: -1,
    );
    try {
      final result = ctrInvokeCallback(cb.nativeFunction, 41);
      callbackStatus = result == 42 ? 'supported' : 'wrong-value';
    } finally {
      // C invokes synchronously and retains no function pointer.
      cb.close();
    }
  } on UnsupportedError catch (e) {
    callbackStatus = e.toString().contains('Luma3DS')
        ? 'luma-required'
        : 'unsupported-other';
  }

  var dlOpenStatus = 'unexpected';
  try {
    final lib = DynamicLibrary.open('libsample.so');
    final mul = lib
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'sample_mul',
        );
    dlOpenStatus = mul(6, 7) == 42 ? 'supported' : 'wrong-value';
    lib.close();
  } on ArgumentError catch (e) {
    dlOpenStatus = e.toString().contains('Luma3DS')
        ? 'luma-required'
        : 'arg-error';
  }
  print('exec-features:$callbackStatus:$dlOpenStatus');
}
