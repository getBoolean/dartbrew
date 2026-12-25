import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('terminal input keeps line order and completes at EOF', () async {
    final lines = await stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .toList();
    expect(lines, ['café', '雪']);
  });
}
