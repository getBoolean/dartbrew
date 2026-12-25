import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('pure logic passes', () {
    expect([1, 2, 3].fold<int>(0, (a, b) => a + b), 6);
  });

  test('reading a file names file I/O', () {
    File('sdmc:/ctr-runtime-run.cfg').readAsStringSync();
  });
}
