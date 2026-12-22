import 'dart:convert';
import 'dart:io';

import 'package:package_entry/platform_branch.dart';

const _label = String.fromEnvironment('LABEL', defaultValue: 'default');
const _empty = String.fromEnvironment('EMPTY', defaultValue: 'unset');
const _equals = String.fromEnvironment('EQUALS', defaultValue: 'unset');

void main(List<String> arguments) {
  final asset = File('romfs:/data/banner.txt').readAsStringSync().trim();
  print('branch:$branch');
  print('define:$_label|$_empty|$_equals');
  print('asset:$asset');
  print('args:${jsonEncode(arguments)}');
}
