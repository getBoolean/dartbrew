import 'dart:convert';
import 'dart:io';

// The same reads use the software keyboard on an unconnected console.
void main() {
  var lines = 0;
  while (true) {
    final line = stdin.readLineSync(encoding: utf8);
    if (line == null) break;
    print('${++lines}:$line');
  }
  print('eof:$lines');
}
