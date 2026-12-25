import 'dart:ffi';

import 'package:ffigen_libctru/controls.dart';

void main(List<String> arguments) {
  if (sizeOf<CtrInput>() != ctrInputSize()) {
    throw StateError('C and Dart disagree on the input layout');
  }
  hidScanInput();
  final keys = hidKeysDown();
  final sample = ctrSampleInput(keys);
  if (sample.source != CtrInputSource.CTR_PHYSICAL_KEYS ||
      sample.version != 1 ||
      sample.keys != keys ||
      sample.tick <= 0) {
    throw StateError('Native input sample did not round-trip');
  }
  print('hid:sampled layout:${sizeOf<CtrInput>()}');
  if (arguments.contains('--show-keys')) {
    print('keys:0x${keys.toRadixString(16).padLeft(8, '0')}');
  }
}
