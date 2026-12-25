import 'dart:io';

import 'package:test/test.dart';

import 'io_test.dart' as original;

// The paired loader passes its configuration in argv. The historical test
// reads the SD file that the emulator launcher normally supplies.
void main() {
  final input = File('sdmc:/ctr-runtime-run.cfg');
  const marker = '# dartbrew snake file-read fixture\n';
  var created = false;

  setUpAll(() {
    if (input.existsSync()) return;
    input.createSync(exclusive: true);
    created = true;
    input.writeAsStringSync(marker, flush: true);
  });
  tearDownAll(() {
    if (created && input.readAsStringSync() == marker) input.deleteSync();
  });

  original.main();
}
