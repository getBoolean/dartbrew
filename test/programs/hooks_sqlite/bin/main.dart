import 'dart:ffi';

import 'package:sqlite3/sqlite3.dart';

void main() {
  final library = DynamicLibrary.open('libsqlite3.so');
  try {
    final version = library.lookupFunction<Int32 Function(), int Function()>(
      'sqlite3_libversion_number',
    );
    if (version() != 3055000) throw StateError('Unexpected SQLite version');
    print('sqlite:version=${version()}');
    final db = sqlite3.openInMemory();
    try {
      db.execute('CREATE TABLE numbers(value INTEGER)');
      db.execute('INSERT INTO numbers VALUES (?), (?)', [17, 25]);
      final sum = db
          .select('SELECT sum(value) AS total FROM numbers')
          .single['total'];
      if (sum != 42) throw StateError('Unexpected sum $sum');
      print('sqlite:sum=$sum');
    } finally {
      db.close();
    }
  } finally {
    library.close();
  }
}
