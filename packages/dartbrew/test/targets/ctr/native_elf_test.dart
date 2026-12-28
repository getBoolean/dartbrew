import 'dart:io';
import 'dart:typed_data';
import 'package:dartbrew/src/targets/ctr/native_elf.dart';
import 'package:test/test.dart';

import '../../support/elf_fixture.dart';

void main() {
  test('rejects data that is not a linked ARM ELF image', () {
    expect(() => encode3dsx(Uint8List(64)), throwsFormatException);
  });

  test('encodes cross-segment addresses and relocation runs', () {
    final bytes = linkedElfFixture();
    final result = ByteData.sublistView(encode3dsx(bytes));
    expect(result.lengthInBytes, 80);
    expect(result.getUint32(0, Endian.little), 0x58534433);
    expect(result.getUint32(40, Endian.little), 1);
    expect(result.getUint32(44, Endian.little), 1);
    expect(result.getUint32(60, Endian.little), 0);
    expect(result.getUint32(64, Endian.little), 0);
    expect(result.getUint16(72, Endian.little), 0);
    expect(result.getUint16(74, Endian.little), 1);
    expect(result.getUint16(76, Endian.little), 1);
    expect(result.getUint16(78, Endian.little), 1);
  });

  group('with SMDH metadata', () {
    final smdh = Uint8List(0x36c0)..setAll(0, 'SMDH'.codeUnits);

    test('declares the extended header and points at the SMDH', () {
      final bytes = encode3dsx(linkedElfFixture(), smdh: smdh);
      final header = ByteData.sublistView(bytes);
      expect(header.getUint32(0, Endian.little), 0x58534433);
      expect(header.getUint16(4, Endian.little), 44);
      expect(header.getUint16(6, Endian.little), 8);
      final offset = header.getUint32(32, Endian.little);
      expect(header.getUint32(36, Endian.little), 0x36c0);
      expect(header.getUint32(40, Endian.little), 0, reason: 'no RomFS');
      expect(offset + 0x36c0, bytes.length);
      expect(String.fromCharCodes(bytes.sublist(offset, offset + 4)), 'SMDH');
    });

    test('keeps every section and relocation byte-identical', () {
      final plain = encode3dsx(linkedElfFixture());
      final extended = encode3dsx(linkedElfFixture(), smdh: smdh);
      expect(extended.sublist(0, 4), plain.sublist(0, 4));
      // The basic header fields after the header size match.
      expect(extended.sublist(6, 32), plain.sublist(6, 32));
      // Relocation headers, sections and relocation tables follow the
      // header unchanged, and the SMDH follows them.
      expect(extended.sublist(44, extended.length - 0x36c0), plain.sublist(32));
    });
  });

  group('with RomFS image', () {
    final smdh = Uint8List(0x36c0)..setAll(0, 'SMDH'.codeUnits);
    final romfs = Uint8List.fromList([0x28, 0, 0, 0, 1, 2, 3, 4]);

    test(
      'appends RomFS immediately after SMDH and writes offset at byte 40',
      () {
        final withoutRomfs = encode3dsx(linkedElfFixture(), smdh: smdh);
        final withRomfs = encode3dsx(
          linkedElfFixture(),
          smdh: smdh,
          romfs: romfs,
        );
        final header = ByteData.sublistView(withRomfs);
        expect(header.getUint16(4, Endian.little), 44);
        final smdhOffset = header.getUint32(32, Endian.little);
        final smdhSize = header.getUint32(36, Endian.little);
        final romfsOffset = header.getUint32(40, Endian.little);
        expect(smdhSize, smdh.length);
        expect(
          romfsOffset,
          smdhOffset + smdhSize,
          reason: 'no padding after SMDH',
        );
        expect(romfsOffset, withoutRomfs.length);
        expect(withRomfs.sublist(romfsOffset), orderedEquals(romfs));
        expect(withRomfs.sublist(0, 40), withoutRomfs.sublist(0, 40));
        expect(withRomfs.sublist(44, romfsOffset), withoutRomfs.sublist(44));
      },
    );

    test('supports RomFS without SMDH using the 44-byte extended header', () {
      final plain = encode3dsx(linkedElfFixture());
      final withRomfs = encode3dsx(linkedElfFixture(), romfs: romfs);
      final header = ByteData.sublistView(withRomfs);
      expect(header.getUint16(4, Endian.little), 44);
      expect(header.getUint32(32, Endian.little), 0);
      expect(header.getUint32(36, Endian.little), 0);
      final romfsOffset = header.getUint32(40, Endian.little);
      expect(romfsOffset, withRomfs.length - romfs.length);
      expect(withRomfs.sublist(romfsOffset), orderedEquals(romfs));
      expect(withRomfs.sublist(44, romfsOffset), plain.sublist(32));
    });
  });

  test(
    'rejects an ELF with more than three PT_LOAD segments before slicing',
    () {
      final elf = Uint8List(52 + 4 * 32);
      final data = ByteData.sublistView(elf)
        ..setUint32(0, 0x464c457f, Endian.little)
        ..setUint8(4, 1)
        ..setUint8(5, 1)
        ..setUint16(16, 2, Endian.little)
        ..setUint16(18, 40, Endian.little)
        ..setUint32(28, 52, Endian.little)
        ..setUint16(42, 32, Endian.little)
        ..setUint16(44, 4, Endian.little);
      for (var i = 0; i < 4; i++) {
        final at = 52 + i * 32;
        data
          ..setUint32(at, 1, Endian.little) // PT_LOAD
          ..setUint32(at + 4, 0, Endian.little)
          ..setUint32(at + 8, 0x100000 + i * 0x1000, Endian.little)
          ..setUint32(at + 16, 4, Endian.little)
          ..setUint32(at + 20, 4, Endian.little)
          ..setUint32(at + 24, 5, Endian.little);
      }
      expect(() => encode3dsx(elf), throwsFormatException);
    },
  );

  test('encodes R_ARM_PREL31 with 31-bit sign extension and subtype 1', () {
    final bytes = linkedElfFixture();
    final e = ByteData.sublistView(bytes);
    void w(int at, int value) => e.setUint32(at, value, Endian.little);
    // Replace second relocation entry (at 0x3058, targeting rodata word 0x101004)
    // with R_ARM_PREL31 (type 42). Place 0x101004 -> target 0x100000:
    // displacement = -0x1004 = 0xffffeffc; masked to 31 bits = 0x7fffeffc.
    w(0x2004, 0x7fffeffc);
    w(0x305c, 42);
    final out = ByteData.sublistView(encode3dsx(bytes));
    // Header (32) + reloc headers (24) + text (4) + rodata word 0 (4) = 64.
    // Rodata word 1 is at byte 64; expected target-base = 0 with subtype bit.
    expect(out.getUint32(64, Endian.little), 0x10000000);
    // Rodata relative relocation table: text abs(4), text rel(0), rodata abs(4), rodata rel(4).
    // Header: reloc count words at 44 (text rel), 52 (rodata rel).
    expect(out.getUint32(44, Endian.little), 1);
  });

  test('deduplicates duplicate R_ARM_PREL31 entries at the same place', () {
    final bytes = linkedElfFixture();
    final base = ByteData.sublistView(bytes);
    // Grow by one 8-byte relocation entry and shift section headers? Easier:
    // write two identical R_ARM_PREL31 entries into the existing 16-byte table.
    // Rodata word 0 (0x101000) -> 0x100000 has displacement -0x1000 (0xfffff000);
    // masked to 31 bits that is 0x7ffff000.
    base
      ..setUint32(0x2000, 0x7ffff000, Endian.little)
      ..setUint32(0x3050, 0x101000, Endian.little)
      ..setUint32(0x3054, 42, Endian.little)
      ..setUint32(0x3058, 0x101000, Endian.little)
      ..setUint32(0x305c, 42, Endian.little);
    final out = ByteData.sublistView(encode3dsx(bytes));
    // Header (32) + reloc headers (24) + text (4) = 60.
    // Rodata word 0: place 0x101000 + (-0x1000) = 0x100000 -> encoded 0 | 0x10000000.
    // If applied twice, second pass would treat 0x10000000 as a huge positive offset.
    expect(out.getUint32(60, Endian.little), 0x10000000);
    expect(out.getUint32(40, Endian.little), 0); // no abs reloc
    expect(out.getUint32(44, Endian.little), 1); // single rel entry
  });

  test('skips intra-segment relative relocations', () {
    final bytes = linkedElfFixture();
    final base = ByteData.sublistView(bytes);
    // Make the relative relocation at rodata+4 (0x101004) point to rodata+0 (0x101000).
    base
      ..setUint32(0x2004, 0xfffffffc, Endian.little) // -4
      ..setUint32(0x305c, 3, Endian.little); // R_ARM_REL32
    final out = ByteData.sublistView(encode3dsx(bytes));
    // Word should remain untouched and no relative relocation emitted.
    expect(out.getUint32(64, Endian.little), 0xfffffffc);
    expect(out.getUint32(44, Endian.little), 0);
  });

  test('emits multi-entry skip words for gaps exceeding 65535 words', () {
    // 3 segments: code (0x100000, 4B), rodata (0x101000, 0x45000B), data (0x146000, 4B).
    // Rodata words 0 and 70000 hold absolute pointers to code (0x100000).
    const roSize = 0x45000;
    const roFileOff = 0x1000;
    const dataFileOff = roFileOff + roSize;
    const relOff = dataFileOff + 0x100;
    const shOff = relOff + 0x100;
    final elf = Uint8List(shOff + 5 * 40);
    final e = ByteData.sublistView(elf);
    void w(int at, int value) => e.setUint32(at, value, Endian.little);
    void h(int at, int value) => e.setUint16(at, value, Endian.little);
    elf.setRange(0, 7, [0x7f, 69, 76, 70, 1, 1, 1]);
    h(16, 2);
    h(18, 40);
    w(24, 0x100000);
    w(28, 52);
    w(32, shOff);
    h(42, 32);
    h(44, 3);
    h(46, 40);
    h(48, 5);
    final segs = [
      (0x100, 0x100000, 4, 4, 5, 6),
      (roFileOff, 0x101000, roSize, roSize, 4, 3),
      (dataFileOff, 0x146000, 4, 4, 6, 3),
    ];
    for (var i = 0; i < 3; i++) {
      final (off, addr, fsz, msz, pflags, sflags) = segs[i];
      final ph = 52 + i * 32;
      w(ph, 1);
      w(ph + 4, off);
      w(ph + 8, addr);
      w(ph + 16, fsz);
      w(ph + 20, msz);
      w(ph + 24, pflags);
      final sh = shOff + (i + 1) * 40;
      w(sh + 4, 1);
      w(sh + 8, sflags);
      w(sh + 12, addr);
      w(sh + 16, off);
      w(sh + 20, fsz);
    }
    final relSh = shOff + 4 * 40;
    w(relSh + 4, 9);
    w(relSh + 16, relOff);
    w(relSh + 20, 16);
    w(relSh + 28, 2); // targets rodata section
    w(relSh + 36, 8);
    w(0x100, 0xe12fff1e);
    w(roFileOff, 0x100000);
    w(roFileOff + 70000 * 4, 0x100000);
    w(relOff, 0x101000);
    w(relOff + 4, 2);
    w(relOff + 8, 0x101000 + 70000 * 4);
    w(relOff + 12, 2);

    final out = ByteData.sublistView(encode3dsx(elf));
    // rodata abs reloc table count is at header offset 40.
    // Entries: (0, 1), (65535, 0), (4464, 1) -> 3 entries.
    expect(out.getUint32(40, Endian.little), 3);
    final tableOff = 32 + 24 + 4 + roSize + 4;
    expect(out.getUint16(tableOff, Endian.little), 0);
    expect(out.getUint16(tableOff + 2, Endian.little), 1);
    expect(out.getUint16(tableOff + 4, Endian.little), 65535);
    expect(out.getUint16(tableOff + 6, Endian.little), 0);
    expect(out.getUint16(tableOff + 8, Endian.little), 70000 - 1 - 65535);
    expect(out.getUint16(tableOff + 10, Endian.little), 1);
  });

  test('validates ELF header, segment layout, and relocation tables', () {
    Uint8List clone() => Uint8List.fromList(linkedElfFixture());
    void expectBad(void Function(Uint8List elf, ByteData e) mutate) {
      final elf = clone();
      mutate(elf, ByteData.sublistView(elf));
      expect(() => encode3dsx(elf), throwsFormatException);
    }

    // Wrong ELF class (ELF64).
    expectBad((elf, _) => elf[4] = 2);
    // Big endian.
    expectBad((elf, _) => elf[5] = 2);
    // Non-EXEC e_type.
    expectBad((_, e) => e.setUint16(16, 3, Endian.little));
    // Non-ARM e_machine.
    expectBad((_, e) => e.setUint16(18, 62, Endian.little));
    // Program header entry size < 32.
    expectBad((_, e) => e.setUint16(42, 16, Endian.little));
    // Segment filesz > memsz.
    expectBad((_, e) => e.setUint32(52 + 16, 16, Endian.little));
    // Wrong segment flags (code not PF_R|PF_X).
    expectBad((_, e) => e.setUint32(52 + 24, 6, Endian.little));
    // Entry point != base.
    expectBad((_, e) => e.setUint32(24, 0x100004, Endian.little));
    // Non-contiguous segment virtual address.
    expectBad((_, e) => e.setUint32(52 + 32 + 8, 0x102000, Endian.little));
    // No section headers.
    expectBad((_, e) => e.setUint16(48, 0, Endian.little));
    // Relocation table stride != 8.
    expectBad((_, e) => e.setUint32(0x3100 + 4 * 40 + 36, 12, Endian.little));
    // Relocation table size not divisible by 8.
    expectBad((_, e) => e.setUint32(0x3100 + 4 * 40 + 20, 10, Endian.little));
    // Relocation target section out of range.
    expectBad((_, e) => e.setUint32(0x3100 + 4 * 40 + 28, 99, Endian.little));
    // Relocation place unaligned.
    expectBad((_, e) => e.setUint32(0x3050, 0x101001, Endian.little));
    // Unsupported ARM relocation type.
    expectBad((_, e) => e.setUint32(0x3054, 99, Endian.little));
    // Truncated relocation table.
    expectBad(
      (_, e) => e.setUint32(0x3100 + 4 * 40 + 16, 0x3500, Endian.little),
    );
  });

  test('matches the qualified converter on the same real ELF', () {
    final directory = Directory(
      Platform.environment['CTR_NATIVE_ELF_FIXTURE']!,
    );
    final elf = File('${directory.path}/application.elf').readAsBytesSync();
    final expected = File(
      '${directory.path}/application.3dsx',
    ).readAsBytesSync();
    final actual = encode3dsx(elf);
    expect(actual, orderedEquals(expected));
  }, skip: !Platform.environment.containsKey('CTR_NATIVE_ELF_FIXTURE'));
}
