import 'dart:ffi';
import 'dart:io';

import 'package:package_entry/platform_branch.dart';
import 'package:test/test.dart';

void main() {
  test('the target sees the same imports, defines and assets as the app', () {
    expect(Platform.operatingSystem, 'ctr');
    expect(Abi.current(), Abi.ctrArm);
    expect(branch, 'io');
    expect(const String.fromEnvironment('LABEL'), 'ctr');
    expect(const String.fromEnvironment('EMPTY', defaultValue: 'unset'), '');
    expect(const String.fromEnvironment('EQUALS'), 'x=y');
    expect(
      File('romfs:/data/banner.txt').readAsStringSync().trim(),
      'romfs-ok',
    );
  });

  test('file contents survive a close and reopen on the SD card', () async {
    final temp = await Directory.systemTemp.createTemp('entry-');
    addTearDown(() => temp.delete(recursive: true));
    final file = File('${temp.path}/saved state.txt');
    await file.writeAsString('score=42\n', flush: true);
    expect(File(file.path).readAsStringSync(), 'score=42\n');
    expect(await file.readAsLines(), ['score=42']);
  });
}
