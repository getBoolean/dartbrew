import 'dart:io';

import 'package:release_tools/src/sqlite_source.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

void main() {
  test('rejects substituted or truncated offline SQLite source', () async {
    final temp = testFolder('sqlite-source-');
    final source = File.fromUri(temp.uri.resolve('sqlite3.c'));
    await source.writeAsString('/* truncated */');
    await expectLater(
      sqliteAmalgamation(localSource: source),
      throwsFormatException,
    );
  });
  final source = Platform.environment['DARTBREW_SQLITE3_SOURCE'];
  test('accepts the pinned offline SQLite source', () async {
    expect(await sqliteAmalgamation(localSource: File(source!)), isNotEmpty);
  }, skip: source == null ? 'Set DARTBREW_SQLITE3_SOURCE.' : false);
}
