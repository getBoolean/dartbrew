import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('the program is running on CTR', () {
    expect(Platform.operatingSystem, 'ctr');
    expect(2 + 2, 4);
  });

  test('a timer delivers a value to the test runner', () async {
    final value = await Future<int>.delayed(
      const Duration(milliseconds: 20),
      () => 42,
    );
    expect(value, 42);
  });
}
