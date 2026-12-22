import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Default byte limit for conformance metadata and test source reads (4 MiB).
const int defaultMaxTextFileBytes = 4 * 1024 * 1024;

/// Returns true when [candidate] lies inside (or equals) [root].
bool isWithinDirectory(String root, String candidate) {
  final relative = p.relative(candidate, from: root);
  return relative == '.' ||
      (!p.isAbsolute(relative) &&
          relative != '..' &&
          !relative.startsWith('..${p.separator}'));
}

/// Reads a regular file up to [maxBytes] bytes as UTF-8.
///
/// Rejects non-regular files (FIFOs, devices, sockets, directories) before
/// opening so special files cannot hang or exhaust host memory.
Future<String> readBoundedTextFile(
  File file, {
  int maxBytes = defaultMaxTextFileBytes,
  bool allowMalformedUtf8 = false,
}) async {
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException(
      'Expected a regular file (found ${stat.type})',
      file.path,
    );
  }
  if (stat.size > maxBytes) {
    throw FormatException(
      'File exceeds $maxBytes-byte limit (${stat.size} bytes): ${file.path}',
    );
  }
  final bytes = <int>[];
  await for (final chunk in file.openRead()) {
    if (bytes.length + chunk.length > maxBytes) {
      throw FormatException(
        'File exceeds $maxBytes-byte limit while reading: ${file.path}',
      );
    }
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes, allowMalformed: allowMalformedUtf8);
}
