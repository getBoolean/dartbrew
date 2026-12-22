import 'dart:async';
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

@Native<Int32 Function(Pointer<CtrAbiProbe>)>(symbol: 'ctr_abi_probe_check')
external int ctrAbiProbeCheck(Pointer<CtrAbiProbe> p);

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
  final abiOk = Abi.current() == Abi.ctrArm;
  final sizeMatch = sizeOf<CtrAbiProbe>() == ctrAbiProbeSizeof();
  final probePtr = nativeAlloc(sizeOf<CtrAbiProbe>()).cast<CtrAbiProbe>();
  int structCheck;
  try {
    probePtr.ref
      ..tag = 0x5a
      ..count = -123456
      ..wide = 0x1122334455667788
      ..ratio = 3.5;
    structCheck = ctrAbiProbeCheck(probePtr);
  } finally {
    nativeFree(probePtr.cast<Void>());
  }
  final mixed = ctrAbiMixedCall(10, 1.5, 1000000000000, 2.25);
  final mixedOk = (mixed - 1000000000013.75).abs() < 1e-6;
  print('abi-oracle:$abiOk:$sizeMatch:${structCheck == 0}:$mixedOk');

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
  print('dart-api-dl:$listOk');

  // 4. dartbrew_channels: MethodChannel + PlatformException + MissingPlugin + native->Dart
  final messenger = FfiBinaryMessenger();
  try {
    final regOk = ctrRegisterChannelHandlers() == 1;
    final mathChannel = MethodChannel('ctr/math', messenger: messenger);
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

  // 5. NativeCallable & DynamicLibrary.open: catchable Luma3DS error on Azahar
  //    or real execution on Luma3DS hardware.
  var callbackStatus = 'unexpected';
  try {
    final cb = NativeCallable<Int32 Function(Int32)>.isolateLocal(
      (int x) => x + 1,
      exceptionalReturn: -1,
    );
    cb.close();
    callbackStatus = 'supported';
  } on UnsupportedError catch (e) {
    callbackStatus = e.toString().contains('Luma3DS')
        ? 'luma-required'
        : 'unsupported-other';
  }

  var dlOpenStatus = 'unexpected';
  try {
    final lib = DynamicLibrary.open('libsample.so');
    final mul = lib.lookupFunction<Int32 Function(Int32, Int32),
        int Function(int, int)>('sample_mul');
    dlOpenStatus = mul(6, 7) == 42 ? 'supported' : 'wrong-value';
    lib.close();
  } on ArgumentError catch (e) {
    dlOpenStatus = e.toString().contains('Luma3DS')
        ? 'luma-required'
        : 'arg-error';
  }
  print('exec-features:$callbackStatus:$dlOpenStatus');
}
