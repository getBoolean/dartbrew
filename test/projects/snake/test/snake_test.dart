import 'package:test/test.dart';
import 'package:snake/snake.dart';

void main() {
  test('add sums its arguments', () {
    expect(add(2, 40), 42);
  });

  test('add handles negative numbers', () {
    expect(add(-1, 1), 0);
  });
}
