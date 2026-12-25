import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/cache/cache.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> args) async {
  final cache = NativeCache(Directory(args[0]));
  final label = args[1];
  final wait = args.contains('hold');
  var building = false;
  var checks = 0;
  final entry = await cache.getOrBuild(
    'sample',
    (stage) async {
      building = true;
      File(p.join(stage.path, 'artifact')).writeAsStringSync(label);
      stdout.writeln('building');
      if (wait) await stdin.transform(utf8.decoder).first;
    },
    checkCancelled: () {
      // An uncontended miss checks at entry, before locking and after
      // acquiring the lock. A fourth check before building proves a retry.
      // VM startup alone can take longer than the old 250 ms timer.
      if (!building && ++checks == 4) stdout.writeln('contended');
    },
  );
  stdout.writeln(
    'read:${File(p.join(entry.path, 'artifact')).readAsStringSync()}',
  );
}
