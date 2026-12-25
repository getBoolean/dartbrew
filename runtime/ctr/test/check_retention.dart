import 'dart:io';

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart';

import '../../../toolchain/native_kernel.dart' show verifyRetainedHooks;

void main(List<String> args) {
  final component = Component();
  BinaryBuilder(File(args.single).readAsBytesSync()).readComponent(component);
  verifyRetainedHooks(component);
  print('Private hooks retained in CTR kernel');
}
