// Bundled RomFS assets read through romfs:/ (U8). Every line is deterministic.
import 'dart:io';

String _type(FileSystemEntity entity) => switch (entity) {
  Directory() => 'dir',
  File() => 'file',
  _ => 'other',
};

void main() {
  final hello = File('romfs:/data/hello.txt');
  final absolute = hello.absolute;
  print('hello:${hello.readAsStringSync().trim()}');
  print('absolute:${absolute.path}:${absolute.readAsStringSync().trim()}');

  final zero = File('romfs:/data/zero.bin');
  print('zero:${zero.existsSync()}:${zero.readAsBytesSync().length}');

  final binary = File('romfs:/data/nested/binary.bin').readAsBytesSync();
  final hex = binary.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
  print('binary:${binary.length}:$hex');

  final listed = [
    for (final entity in Directory('romfs:/data').listSync(recursive: true))
      '${_type(entity)}:${entity.path}',
  ]..sort();
  for (final entry in listed) {
    print('list:$entry');
  }

  print('missing:${File('romfs:/data/missing.txt').existsSync()}');

  try {
    File('romfs:/data/new.txt').writeAsStringSync('blocked');
    print('write:ok');
  } on FileSystemException catch (error) {
    print('write:error:${error.osError?.errorCode}');
  }

  // A cross-device rename fails. It must preserve an existing destination.
  final temp = Directory.systemTemp.createTempSync('ctr_rename_');
  try {
    final dest = File('${temp.path}/saved.txt')..writeAsStringSync('original');
    try {
      hello.renameSync(dest.path);
      print('cross-device:renamed');
    } on FileSystemException {
      print('cross-device:${dest.readAsStringSync()}:${hello.existsSync()}');
    }
  } finally {
    temp.deleteSync(recursive: true);
  }
}
