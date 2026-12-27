import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Default byte limit for conformance metadata and test source reads (4 MiB).
const int defaultMaxTextFileBytes = 4 * 1024 * 1024;

/// Maximum byte size for pinned upstream SDK test sources hashed during
/// conformance discovery and verification (32 MiB).
const int maxUpstreamSourceFileBytes = 32 * 1024 * 1024;

/// Maximum compressed chunk fed into gzip decoding per step (4 KiB).
const int _gzipInputSliceBytes = 4096;

/// Read buffer size when streaming regular files for SHA-256 hashing (64 KiB).
const int _hashReadChunkBytes = 65536;

/// Returns the SHA-256 digest of [text] with CRLF normalized to LF.
String normalizedTextDigest(String text) =>
    sha256.convert(utf8.encode(text.replaceAll('\r\n', '\n'))).toString();

/// Compress checked-in evidence without changing the bytes covered by its digest.
Future<void> writeConformanceReport(
  File file,
  Map<String, Object?> data,
) async {
  final bytes = utf8.encode(jsonEncode(data));
  await file.parent.create(recursive: true);
  await file.writeAsBytes(
    file.path.endsWith('.gz') ? gzip.encode(bytes) : bytes,
  );
}

/// Returns true when [candidate] lies inside (or equals) [root].
bool isWithinDirectory(String root, String candidate) {
  final relative = p.relative(candidate, from: root);
  return relative == '.' ||
      (!p.isAbsolute(relative) &&
          relative != '..' &&
          !relative.startsWith('..${p.separator}'));
}

/// Reads a regular file up to [maxBytes] bytes.
///
/// Rejects non-regular files (FIFOs, devices, sockets, directories) before
/// opening so special files cannot hang or exhaust host memory.
Future<Uint8List> readBoundedBytes(
  File file, {
  int maxBytes = defaultMaxTextFileBytes,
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
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in file.openRead()) {
    if (bytes.length + chunk.length > maxBytes) {
      throw FormatException(
        'File exceeds $maxBytes-byte limit while reading: ${file.path}',
      );
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

/// Synchronously reads a regular file up to [maxBytes] bytes.
Uint8List readBoundedBytesSync(
  File file, {
  int maxBytes = defaultMaxTextFileBytes,
}) {
  final stat = file.statSync();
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
  final raf = file.openSync(mode: FileMode.read);
  try {
    final bytes = BytesBuilder(copy: false);
    final buffer = Uint8List(_gzipInputSliceBytes);
    while (true) {
      final count = raf.readIntoSync(buffer);
      if (count == 0) break;
      if (bytes.length + count > maxBytes) {
        throw FormatException(
          'File exceeds $maxBytes-byte limit while reading: ${file.path}',
        );
      }
      bytes.add(Uint8List.fromList(Uint8List.sublistView(buffer, 0, count)));
    }
    return bytes.takeBytes();
  } finally {
    raf.closeSync();
  }
}

/// Synchronously computes the SHA-256 hex digest of a regular [file] by
/// streaming chunks up to [maxBytes] without buffering the file in memory.
///
/// Rejects symlinks and non-regular files; callers that permit symlinked
/// roots must resolve them before calling.
String sha256RegularFileSync(
  File file, {
  int maxBytes = maxUpstreamSourceFileBytes,
}) {
  RangeError.checkNotNegative(maxBytes, 'maxBytes');
  final entityType = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (entityType != FileSystemEntityType.file) {
    throw FileSystemException(
      'Expected a regular file (found $entityType)',
      file.path,
    );
  }
  final stat = file.statSync();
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
  final raf = file.openSync(mode: FileMode.read);
  try {
    late final Digest digest;
    final hasher = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback((chunks) {
        digest = chunks.single;
      }),
    );
    final buffer = Uint8List(_hashReadChunkBytes);
    var total = 0;
    while (true) {
      final count = raf.readIntoSync(buffer);
      if (count == 0) break;
      total += count;
      if (total > maxBytes) {
        throw FormatException(
          'File exceeds $maxBytes-byte limit while reading: ${file.path}',
        );
      }
      hasher.addSlice(buffer, 0, count, false);
    }
    hasher.close();
    return digest.toString();
  } finally {
    raf.closeSync();
  }
}

/// Reads a regular file up to [maxBytes] bytes as UTF-8.
///
/// Rejects non-regular files (FIFOs, devices, sockets, directories) before
/// opening so special files cannot hang or exhaust host memory.
Future<String> readBoundedTextFile(
  File file, {
  int maxBytes = defaultMaxTextFileBytes,
  bool allowMalformedUtf8 = false,
  bool compressed = false,
}) async {
  if (!compressed) {
    final data = await readBoundedBytes(file, maxBytes: maxBytes);
    return utf8.decode(data, allowMalformed: allowMalformedUtf8);
  }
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
  final sink = _BoundedByteSink(maxBytes, file.path);
  final decoder = gzip.decoder.startChunkedConversion(sink);
  var closed = false;
  var compressedBytesRead = 0;
  try {
    await for (final chunk in file.openRead()) {
      compressedBytesRead += chunk.length;
      if (compressedBytesRead > maxBytes) {
        throw FormatException(
          'File exceeds $maxBytes-byte limit while reading: ${file.path}',
        );
      }
      for (var offset = 0; offset < chunk.length;) {
        final end = offset + _gzipInputSliceBytes < chunk.length
            ? offset + _gzipInputSliceBytes
            : chunk.length;
        decoder.addSlice(chunk, offset, end, false);
        offset = end;
      }
    }
    closed = true;
    decoder.close();
  } finally {
    if (!closed) {
      try {
        decoder.close();
      } on Object {
        // Preserve the original bound/format exception.
      }
    }
  }
  return utf8.decode(sink.takeBytes(), allowMalformed: allowMalformedUtf8);
}

final class _BoundedByteSink extends ByteConversionSinkBase {
  _BoundedByteSink(this.maxBytes, this.path);

  final int maxBytes;
  final String path;
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) => addSlice(chunk, 0, chunk.length, false);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    final count = end - start;
    if (count > 0) {
      if (_bytes.length + count > maxBytes) {
        throw FormatException(
          'File exceeds $maxBytes-byte limit while reading: $path',
        );
      }
      if (chunk is Uint8List && start == 0 && end == chunk.length) {
        _bytes.add(chunk);
      } else {
        _bytes.add(chunk.sublist(start, end));
      }
    }
  }

  @override
  void close() {}

  Uint8List takeBytes() => _bytes.takeBytes();
}
