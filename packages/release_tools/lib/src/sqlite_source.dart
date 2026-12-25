import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

// SQLite's upstream archive is verified before decompression. The extracted
// source is also pinned so an offline producer can supply the identical file.
const sqliteSourceSha256 =
    'd16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a';
const _archiveSha256 =
    'c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782';
const _archiveName = 'sqlite-amalgamation-3550000';
final _url = Uri.https('www.sqlite.org', '/2026/$_archiveName.zip');

/// Only the Linux runtime producer fetches source. End users can build offline.
Future<Uint8List> sqliteAmalgamation({File? localSource}) async {
  final Uint8List bytes;
  if (localSource != null) {
    bytes = await localSource.readAsBytes();
  } else {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(_url);
      final response = await request.close().timeout(
        const Duration(minutes: 1),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'SQLite download failed (${response.statusCode})',
          uri: _url,
        );
      }
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        if (data.length + chunk.length > 4 * 1024 * 1024) {
          throw const FormatException('SQLite archive exceeds size limit');
        }
        data.add(chunk);
      }
      final zip = data.takeBytes();
      if (sha256.convert(zip).toString() != _archiveSha256) {
        throw const FormatException('SQLite archive SHA-256 mismatch');
      }
      final archive = ZipDecoder().decodeBytes(zip);
      bytes = archive.findFile('$_archiveName/sqlite3.c')!.content;
    } finally {
      client.close(force: true);
    }
  }
  if (sha256.convert(bytes).toString() != sqliteSourceSha256) {
    throw const FormatException('SQLite amalgamation SHA-256 mismatch');
  }
  return bytes;
}
