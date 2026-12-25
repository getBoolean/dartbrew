// Run on the host, after regenerating the CTR bindings.
import 'dart:ffi';
import 'dart:io';

import 'package:ffigen_libctru/controls.dart';

Future<void> main() async {
  final root = Platform.environment['DEVKITPRO'];
  if (root == null || root.isEmpty) {
    throw StateError('Set DEVKITPRO to the local devkitPro installation');
  }
  final arm = Platform.environment['DEVKITARM'] ?? '$root/devkitARM';
  Future<void> runTool(String name, List<String> arguments) async {
    final tool =
        '$arm/bin/arm-none-eabi-$name${Platform.isWindows ? '.exe' : ''}';
    final result = await Process.run(tool, arguments);
    if (result.exitCode != 0) {
      throw ProcessException(
        tool,
        arguments,
        '${result.stderr}',
        result.exitCode,
      );
    }
  }

  final input = File.fromUri(Platform.script.resolve('layout.c'));
  final work = await Directory.systemTemp.createTemp('ctr-layout-');
  try {
    final object = '${work.path}/input.o';
    final binary = File('${work.path}/input.bin');
    await runTool('gcc', [
      '-marm',
      '-march=armv6k',
      '-mfpu=vfp',
      '-mfloat-abi=hard',
      '-D__3DS__',
      '-I$root/libctru/include',
      '-c',
      input.path,
      '-o',
      object,
    ]);
    await runTool('objcopy', [
      '-O',
      'binary',
      '--only-section=.ctr_input',
      object,
      binary.path,
    ]);
    final bytes = await binary.readAsBytes();
    final size = sizeOf<CtrInput>();
    if (bytes.length != size) {
      throw StateError(
        'CtrInput size mismatch (C ${bytes.length}, Dart $size)',
      );
    }
    final sample = Struct.create<CtrInput>(bytes);
    if (sample.source != CtrInputSource.CTR_TOUCH ||
        sample.version != 0x7d ||
        sample.keys != 0x12345678 ||
        sample.tick != 0x1122334455667755) {
      throw StateError('Dart read the wrong field values from the ARM object');
    }
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    print('CtrInput $size bytes $hex');
  } finally {
    await work.delete(recursive: true);
  }
}
