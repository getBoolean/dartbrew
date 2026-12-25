import 'dart:io';

import 'package:release_tools/src/sqlite_source.dart';
import 'package:test/test.dart';

void main() {
  test('rejects substituted or truncated offline SQLite source', () async {
    final temp = await Directory.systemTemp.createTemp('sqlite-source-');
    addTearDown(() => temp.delete(recursive: true));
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
