import 'dart:collection';
import 'dart:typed_data';

int _page(int size) => (size + 4095) & ~4095;

final class _Segment {
  final int address, memorySize;
  final Uint8List bytes;
  final relocations = [SplayTreeSet<int>(), SplayTreeSet<int>()];
  _Segment(this.address, this.memorySize, this.bytes);
  bool contains(int value) => value >= address && value < address + memorySize;
}

final class _ElfReader {
  final Uint8List bytes;
  final ByteData view;

  _ElfReader(this.bytes) : view = ByteData.sublistView(bytes);

  void range(int offset, int size) {
    if (offset < 0 || size < 0 || offset + size > bytes.length) {
      throw const FormatException(
        'ELF field or data extends outside the file.',
      );
    }
  }

  int u16(int at) {
    range(at, 2);
    return view.getUint16(at, Endian.little);
  }

  int u32(int at) {
    range(at, 4);
    return view.getUint32(at, Endian.little);
  }

  ({List<_Segment> segments, int base, int end}) readLoadSegments() {
    range(0, 52);
    if (u32(0) != 0x464c457f ||
        bytes[4] != 1 ||
        bytes[5] != 1 ||
        u16(16) != 2 ||
        u16(18) != 40) {
      throw const FormatException(
        'Expected a linked little-endian ARM ELF32 image.',
      );
    }
    final segments = <_Segment>[];
    final programOffset = u32(28), programSize = u16(42);
    if (programSize < 32) {
      throw const FormatException('Invalid ELF program headers.');
    }
    final loadFlags = <int>[];
    var totalMemory = 0;
    for (var i = 0; i < u16(44); i++) {
      final at = programOffset + i * programSize;
      range(at, 32);
      if (u32(at) != 1) continue;
      if (segments.length >= 3) {
        throw const FormatException(
          'Expected code, read-only and writable load segments.',
        );
      }
      final offset = u32(at + 4), size = u32(at + 16), memory = u32(at + 20);
      range(offset, size);
      if (size > memory) {
        throw const FormatException('ELF file data exceeds segment memory.');
      }
      totalMemory += _page(memory);
      if (memory >= 0x10000000 || totalMemory >= 0x10000000) {
        throw const FormatException(
          'ELF entry or size is not representable by this 3DSX layout.',
        );
      }
      segments.add(
        _Segment(u32(at + 8), memory, bytes.sublist(offset, offset + size)),
      );
      loadFlags.add(u32(at + 24));
    }
    if (segments.length != 3 ||
        loadFlags[0] != 5 ||
        loadFlags[1] != 4 ||
        loadFlags[2] != 6) {
      throw const FormatException(
        'Expected code, read-only and writable load segments.',
      );
    }
    final base = segments.first.address;
    var end = base;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      if (segment.address != end ||
          (i != 2 && segment.bytes.length != segment.memorySize)) {
        throw const FormatException(
          'ELF segments do not match the SDK page layout.',
        );
      }
      end += _page(segment.memorySize);
    }
    if (u32(24) != base || end - base >= 0x10000000) {
      throw const FormatException(
        'ELF entry or size is not representable by this 3DSX layout.',
      );
    }
    return (segments: segments, base: base, end: end);
  }

  void applyRelocations(List<_Segment> segments, int base, int end) {
    final sectionOffset = u32(32),
        sectionSize = u16(46),
        sectionCount = u16(48);
    if (sectionSize < 40 || sectionCount == 0) {
      throw const FormatException('ELF relocation sections are required.');
    }
    range(sectionOffset, sectionSize * sectionCount);
    final relTables = <({int offset, int size})>[];
    final seenTargets = <int>{};
    for (var i = 0; i < sectionCount; i++) {
      final section = sectionOffset + i * sectionSize;
      if (u32(section + 4) != 9) continue;
      final targetSection = u32(section + 28);
      if (targetSection >= sectionCount) {
        throw const FormatException('Invalid ELF relocation section.');
      }
      if (u32(sectionOffset + targetSection * sectionSize + 8) & 2 == 0) {
        continue;
      }
      if (!seenTargets.add(targetSection)) {
        throw const FormatException('Duplicate ELF relocation section.');
      }
      final offset = u32(section + 16),
          size = u32(section + 20),
          stride = u32(section + 36);
      if (stride != 8 || size % stride != 0) {
        throw const FormatException('Invalid ARM REL table.');
      }
      range(offset, size);
      if (size > 0) relTables.add((offset: offset, size: size));
    }
    relTables.sort((a, b) => a.offset.compareTo(b.offset));
    for (var i = 1; i < relTables.length; i++) {
      if (relTables[i].offset <
          relTables[i - 1].offset + relTables[i - 1].size) {
        throw const FormatException('Overlapping ELF relocation tables.');
      }
    }
    final relocatedPlaces = <int>{};
    for (final table in relTables) {
      for (
        var entry = table.offset;
        entry < table.offset + table.size;
        entry += 8
      ) {
        _applyRelocationEntry(segments, base, end, entry, relocatedPlaces);
      }
    }
  }

  void _applyRelocationEntry(
    List<_Segment> segments,
    int base,
    int end,
    int entry,
    Set<int> relocatedPlaces,
  ) {
    final place = u32(entry), type = u32(entry + 4) & 255;
    if (const {0, 1, 10, 27, 28, 29, 30, 40, 108}.contains(type)) return;
    final source = segments
        .where((segment) => segment.contains(place))
        .firstOrNull;
    // --emit-relocs can retain unwind records for discarded input sections.
    if (source == null) return;
    if (place % 4 != 0 || place + 4 > source.address + source.bytes.length) {
      throw const FormatException(
        'ARM relocation is outside initialized aligned image data.',
      );
    }
    final word = place - source.address;
    final data = ByteData.sublistView(source.bytes);
    final value = data.getUint32(word, Endian.little);
    final absolute = type == 2 || type == 38;
    final relative = const {3, 25, 42, 107}.contains(type);
    if (!absolute && !relative) {
      throw FormatException('Unsupported ARM relocation: $type');
    }
    // GNU ld with --emit-relocs and --gc-sections can emit duplicate
    // R_ARM_PREL31 entries for merged .ARM.exidx records; skip once applied so
    // the already-rewritten word is never mutated twice.
    if (!relocatedPlaces.add(place)) return;
    var target = value;
    if (relative) {
      var displacement = value;
      if (type == 42) displacement = value.toSigned(31);
      target = (place + displacement) & 0xffffffff;
    }
    if (target < base || target > end) return;
    if (relative && source.contains(target)) return;
    var encoded = target - base;
    if (type == 42) encoded |= 0x10000000;
    data.setUint32(word, encoded, Endian.little);
    source.relocations[absolute ? 0 : 1].add(word ~/ 4);
  }
}

Uint8List _encodeRelocationTable(SplayTreeSet<int> positions) {
  final output = BytesBuilder(copy: false);
  final words = positions.toList();
  var cursor = 0, index = 0;
  void emit(int skip, int count) {
    final entry = ByteData(4)
      ..setUint16(0, skip, Endian.little)
      ..setUint16(2, count, Endian.little);
    output.add(entry.buffer.asUint8List());
  }

  while (index < words.length) {
    final start = words[index];
    while (start - cursor > 65535) {
      emit(65535, 0);
      cursor += 65535;
    }
    var count = 1;
    while (index + count < words.length &&
        count < 65535 &&
        words[index + count] == start + count) {
      count++;
    }
    emit(start - cursor, count);
    cursor = start + count;
    index += count;
  }
  return output.takeBytes();
}

Uint8List _assemble3dsx(
  List<_Segment> segments,
  List<Uint8List> tables, {
  Uint8List? smdh,
  Uint8List? romfs,
}) {
  final headerSize = smdh == null && romfs == null ? 32 : 44;
  final header = ByteData(headerSize + 24)
    ..setUint32(0, 0x58534433, Endian.little)
    ..setUint16(4, headerSize, Endian.little)
    ..setUint16(6, 8, Endian.little)
    ..setUint32(16, segments[0].memorySize, Endian.little)
    ..setUint32(20, segments[1].memorySize, Endian.little)
    ..setUint32(24, segments[2].memorySize, Endian.little)
    ..setUint32(
      28,
      segments[2].memorySize - segments[2].bytes.length,
      Endian.little,
    );
  for (var i = 0; i < tables.length; i++) {
    header.setUint32(headerSize + i * 4, tables[i].length ~/ 4, Endian.little);
  }
  if (headerSize == 44) {
    var tailOffset = [
      header.lengthInBytes,
      for (final segment in segments) segment.bytes.length,
      for (final table in tables) table.length,
    ].reduce((a, b) => a + b);
    if (smdh != null) {
      header
        ..setUint32(32, tailOffset, Endian.little)
        ..setUint32(36, smdh.length, Endian.little);
      tailOffset += smdh.length;
    }
    if (romfs != null) {
      if (tailOffset > 0xffffffff) {
        throw const FormatException(
          '3DSX RomFS offset exceeds the 32-bit header field.',
        );
      }
      header.setUint32(40, tailOffset, Endian.little);
    }
  }
  final output = BytesBuilder(copy: false)
    ..add(header.buffer.asUint8List())
    ..add(segments[0].bytes)
    ..add(segments[1].bytes)
    ..add(segments[2].bytes);
  for (final table in tables) {
    output.add(table);
  }
  if (smdh != null) output.add(smdh);
  if (romfs != null) output.add(romfs);
  return output.takeBytes();
}

/// Convert this SDK's statically linked ARM ELF layout into a 3DSX image.
/// Addresses use the 3DSX logical page layout; relative subtype 1 denotes PREL31.
///
/// Without [smdh] or [romfs] the image has the basic 32-byte header. With
/// either, the header is extended to 44 bytes with the SMDH offset/size and
/// RomFS offset, and [smdh] followed immediately by [romfs] (with no padding)
/// are appended after the relocation tables; the sections and relocations are
/// unchanged.
Uint8List encode3dsx(Uint8List elf, {Uint8List? smdh, Uint8List? romfs}) {
  final reader = _ElfReader(elf);
  final (:segments, :base, :end) = reader.readLoadSegments();
  reader.applyRelocations(segments, base, end);
  final tables = [
    for (final segment in segments)
      for (final positions in segment.relocations)
        _encodeRelocationTable(positions),
  ];
  return _assemble3dsx(segments, tables, smdh: smdh, romfs: romfs);
}
