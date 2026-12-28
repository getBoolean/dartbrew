import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/host.dart';
import 'package:release_tools/src/host_binary_audit.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

/// Single-section PE32+ import directory with one descriptor and terminator.
Uint8List fixture(String dll) {
  final bytes = Uint8List(1024);
  final fields = ByteData.sublistView(bytes);
  void u32(int at, int value) => fields.setUint32(at, value, Endian.little);
  void u16(int at, int value) => fields.setUint16(at, value, Endian.little);
  u16(0, 0x5a4d);
  u32(0x3c, 64);
  u32(64, 0x4550);
  u16(68, 0x8664);
  u16(70, 1);
  u16(84, 240);
  const header = 88;
  u16(header, 0x20b);
  u32(header + 108, 16);
  u32(header + 120, 4096);
  u32(header + 124, 40);
  const section = header + 240;
  u32(section + 8, 512);
  u32(section + 12, 4096);
  u32(section + 16, 512);
  u32(section + 20, 512);
  u32(512 + 12, 4096 + 48);
  bytes.setAll(512 + 48, ascii.encode(dll));
  return bytes;
}

/// Single-section PE32+ with one normal import and one delay-load import.
Uint8List delayImportFixture(
  String normalDll,
  String delayDll, {
  int delayAttributes = 1,
}) {
  final bytes = Uint8List(1024);
  final fields = ByteData.sublistView(bytes);
  void u32(int at, int value) => fields.setUint32(at, value, Endian.little);
  void u16(int at, int value) => fields.setUint16(at, value, Endian.little);
  u16(0, 0x5a4d);
  u32(0x3c, 64);
  u32(64, 0x4550);
  u16(68, 0x8664);
  u16(70, 1);
  u16(84, 240);
  const header = 88;
  u16(header, 0x20b);
  u32(header + 108, 16);
  // Data directory 1 (normal imports): RVA 4096, size 40 (1 descriptor + null).
  u32(header + 112 + 8 * 1, 4096);
  u32(header + 112 + 8 * 1 + 4, 40);
  // Data directory 13 (delay imports): RVA 4096 + 64, size 64 (1 desc + null).
  u32(header + 112 + 8 * 13, 4096 + 64);
  u32(header + 112 + 8 * 13 + 4, 64);
  const section = header + 240;
  u32(section + 8, 512);
  u32(section + 12, 4096);
  u32(section + 16, 512);
  u32(section + 20, 512);
  // Normal descriptor at file offset 512.
  u32(512 + 12, 4096 + 160);
  bytes.setAll(512 + 160, ascii.encode(normalDll));
  // Delay descriptor at file offset 512 + 64.
  u32(512 + 64, delayAttributes);
  u32(512 + 64 + 4, 4096 + 224);
  bytes.setAll(512 + 224, ascii.encode(delayDll));
  return bytes;
}

Uint8List elfHeader({
  int elfClass = 2,
  int dataEncoding = 1,
  int machine = 62,
}) {
  final bytes = Uint8List(64);
  bytes[0] = 0x7f;
  bytes[1] = 0x45;
  bytes[2] = 0x4c;
  bytes[3] = 0x46;
  bytes[4] = elfClass;
  bytes[5] = dataEncoding;
  ByteData.sublistView(bytes).setUint16(18, machine, Endian.little);
  return bytes;
}

Uint8List machoHeader({int magic = 0xfeedfacf, int cpuType = 0x0100000c}) {
  final bytes = Uint8List(32);
  final fields = ByteData.sublistView(bytes);
  fields.setUint32(0, magic, Endian.little);
  fields.setUint32(4, cpuType, Endian.little);
  return bytes;
}

void main() {
  test(
    'macOS deployment target uses numeric load-command minima and ignores SDK versions',
    () {
      expect(
        macosDeploymentTarget('''
Load command 8
      cmd LC_BUILD_VERSION
 platform 1
    minos 12.0
      sdk 16.1
Load command 9
      cmd LC_VERSION_MIN_MACOSX
  version 12.10
      sdk 14.1
'''),
        '12.10',
      );
      expect(
        () => macosDeploymentTarget(
          'Load command 0\n cmd LC_BUILD_VERSION\n platform IOS\n minos 13.0',
        ),
        throwsFormatException,
      );
    },
  );
  test('PE import closure names the unresolved dependency', () async {
    final root = testFolder('sdk-audit-');
    final app = await File(
      p.join(root.path, 'app.exe'),
    ).writeAsBytes(fixture('missing.dll'));
    await expectLater(
      auditHostBinaries(root, Host.windowsX64, [app]),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('missing.dll'),
        ),
      ),
    );
  });
  test(
    'PE recursively follows packaged companions to their system imports',
    () async {
      final root = testFolder('sdk-audit-');
      final app = await File(
        p.join(root.path, 'app.exe'),
      ).writeAsBytes(fixture('companion.dll'));
      await File(
        p.join(root.path, 'companion.dll'),
      ).writeAsBytes(fixture('KERNEL32.DLL'));
      expect(
        (await auditHostBinaries(root, Host.windowsX64, [app])).keys,
        containsAll(['app.exe', 'companion.dll']),
      );
    },
  );
  test('ELF dependency policy records GLIBC 2.36 and rejects 2.38', () {
    const report = '(NEEDED) Shared library: [libc.so.6]\nName: GLIBC_2.36';
    expect(auditElfReport(report)['glibc_versions'], ['2.36']);
    expect(
      () => auditElfReport(report.replaceAll('2.36', '2.38')),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('2.38'),
        ),
      ),
    );
  });
  group('malformed and truncated binary inputs throw FormatException', () {
    void setU16(Uint8List bytes, int at, int value) =>
        ByteData.sublistView(bytes).setUint16(at, value, Endian.little);
    void setU32(Uint8List bytes, int at, int value) =>
        ByteData.sublistView(bytes).setUint32(at, value, Endian.little);

    test('empty PE image', () {
      expect(() => peImports(Uint8List(0)), throwsFormatException);
    });
    test('4-byte PE image', () {
      expect(
        () => peImports(Uint8List.fromList([0x4d, 0x5a, 0x90, 0x00])),
        throwsFormatException,
      );
    });
    test('truncated DOS header (< 64 bytes)', () {
      final bytes = Uint8List(63);
      setU16(bytes, 0, 0x5a4d);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('out-of-bounds e_lfanew', () {
      final bytes = Uint8List(64);
      setU16(bytes, 0, 0x5a4d);
      setU32(bytes, 0x3c, 0x1000);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('truncated COFF header', () {
      final bytes = Uint8List(64 + 12);
      setU16(bytes, 0, 0x5a4d);
      setU32(bytes, 0x3c, 64);
      setU32(bytes, 64, 0x4550);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('truncated optional header', () {
      final bytes = fixture('KERNEL32.DLL');
      setU16(bytes, 84, 100);
      expect(() => peImports(bytes), throwsFormatException);

      final shortOptional = fixture('KERNEL32.DLL').sublist(0, 88 + 160);
      expect(() => peImports(shortOptional), throwsFormatException);
    });
    test('oversized sectionCount', () {
      final bytes = fixture('KERNEL32.DLL');
      setU16(bytes, 70, 0xffff);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('truncated section table', () {
      final bytes = fixture('KERNEL32.DLL').sublist(0, 88 + 240 + 20);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('import table descriptor pointing past EOF', () {
      final bytes = fixture('KERNEL32.DLL');
      // Section maps RVA 4096..4608 to file offset 512..1024.
      setU32(bytes, 88 + 120, 4096 + 500);
      setU32(bytes, 88 + 124, 20);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('import table section raw data running past EOF', () {
      final bytes = fixture('KERNEL32.DLL').sublist(0, 520);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('delay-import descriptor truncated', () {
      final bytes = fixture('KERNEL32.DLL');
      setU32(bytes, 88 + 112 + 8 * 13, 4096 + 500);
      setU32(bytes, 88 + 112 + 8 * 13 + 4, 32);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('import table with more than 4096 descriptors is rejected', () {
      const count = 4097;
      const stride = 20;
      const sectionRawSize = count * stride + 64;
      final bytes = Uint8List(512 + sectionRawSize);
      setU16(bytes, 0, 0x5a4d);
      setU32(bytes, 0x3c, 64);
      setU32(bytes, 64, 0x4550);
      setU16(bytes, 68, 0x8664);
      setU16(bytes, 70, 1);
      setU16(bytes, 84, 240);
      const header = 88;
      setU16(bytes, header, 0x20b);
      setU32(bytes, header + 108, 16);
      setU32(bytes, header + 120, 4096);
      setU32(bytes, header + 124, count * stride);
      const section = header + 240;
      setU32(bytes, section + 8, sectionRawSize);
      setU32(bytes, section + 12, 4096);
      setU32(bytes, section + 16, sectionRawSize);
      setU32(bytes, section + 20, 512);
      const nameRva = 4096 + count * stride;
      bytes.setAll(512 + count * stride, ascii.encode('KERNEL32.DLL'));
      for (var i = 0; i < count; i++) {
        setU32(bytes, 512 + i * stride + 12, nameRva);
      }
      expect(
        () => peImports(bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('exceeds limit'),
          ),
        ),
      );
    });
    test('DLL name missing NUL before section end throws FormatException', () {
      final base = fixture('KERNEL32.DLL');
      // Extend past section end (offset 1024) with a trailing NUL so only
      // section-end capping catches the unterminated string.
      final bytes = Uint8List(1088)..setAll(0, base);
      setU32(bytes, 512 + 12, 4096 + 500);
      bytes.fillRange(1012, 1024, 0x61);
      bytes[1024] = 0;
      expect(
        () => peImports(bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Unterminated'),
          ),
        ),
      );
    });
    test(
      'DLL name longer than 256 bytes without NUL throws FormatException',
      () {
        final bytes = Uint8List(1536);
        bytes.setAll(0, fixture('KERNEL32.DLL'));
        const section = 88 + 240;
        setU32(bytes, section + 8, 1024);
        setU32(bytes, section + 16, 1024);
        // 257 non-NUL bytes followed by a NUL inside the section.
        bytes.fillRange(512 + 48, 512 + 48 + 257, 0x61);
        bytes[512 + 48 + 257] = 0;
        expect(
          () => peImports(bytes),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Unterminated'),
            ),
          ),
        );
      },
    );
    test('non-regular companion directory is rejected', () async {
      final root = testFolder('sdk-audit-dir-');
      final app = await File(
        p.join(root.path, 'app.exe'),
      ).writeAsBytes(fixture('companion.dll'));
      await Directory(p.join(root.path, 'companion.dll')).create();
      await expectLater(
        auditHostBinaries(root, Host.windowsX64, [app]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('companion.dll'),
          ),
        ),
      );
    });
    test('symlinked companion DLL is rejected', () async {
      final root = testFolder('sdk-audit-link-');
      final outside = testFolder('sdk-audit-outside-');
      final app = await File(
        p.join(root.path, 'app.exe'),
      ).writeAsBytes(fixture('companion.dll'));
      final target = await File(
        p.join(outside.path, 'companion.dll'),
      ).writeAsBytes(fixture('KERNEL32.DLL'));
      final link = Link(p.join(root.path, 'companion.dll'));
      try {
        link.createSync(target.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        markTestSkipped('Host does not permit creating symbolic links.');
        return;
      }
      await expectLater(
        auditHostBinaries(root, Host.windowsX64, [app]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('companion.dll'),
          ),
        ),
      );
    });
    test('PE with more than 256 sections is rejected', () {
      const sectionCount = 257;
      const optionalOffset = 64 + 24;
      const sectionTableOffset = optionalOffset + 240;
      final bytes = Uint8List(sectionTableOffset + sectionCount * 40);
      final fields = ByteData.sublistView(bytes);
      fields.setUint16(0, 0x5a4d, Endian.little);
      fields.setUint32(0x3c, 64, Endian.little);
      fields.setUint32(64, 0x4550, Endian.little);
      fields.setUint16(68, 0x8664, Endian.little);
      fields.setUint16(70, sectionCount, Endian.little);
      fields.setUint16(84, 240, Endian.little);
      fields.setUint16(optionalOffset, 0x20b, Endian.little);
      fields.setUint32(optionalOffset + 108, 16, Endian.little);
      expect(() => peImports(bytes), throwsFormatException);
    });
    test('truncated ELF and Mach-O files in auditHostBinaries', () async {
      final root = testFolder('sdk-audit-short-');
      final linuxBin = await File(
        p.join(root.path, 'dart-linux'),
      ).writeAsBytes(Uint8List.fromList([0x7f, 0x45, 0x4c, 0x46]));
      final macosBin = await File(
        p.join(root.path, 'dart-macos'),
      ).writeAsBytes(Uint8List.fromList([0xcf, 0xfa, 0xed, 0xfe]));
      for (final (host, bin) in [
        (Host.linuxX64, linuxBin),
        (Host.macosArm64, macosBin),
      ]) {
        await expectLater(
          auditHostBinaries(root, host, [bin]),
          throwsFormatException,
        );
      }
    });
    test('wrong-architecture ELF and Mach-O headers are rejected', () async {
      final root = testFolder('sdk-audit-arch-');
      for (final (name, bytes) in [
        ('elf32', elfHeader(elfClass: 1)),
        ('elf-be', elfHeader(dataEncoding: 2)),
        ('elf-arm', elfHeader(machine: 40)),
      ]) {
        final bin = await File(p.join(root.path, name)).writeAsBytes(bytes);
        await expectLater(
          auditHostBinaries(root, Host.linuxX64, [bin]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('does not contain a native linux-x64 binary'),
            ),
          ),
          reason: name,
        );
      }
      for (final (name, bytes) in [
        ('macho-x64', machoHeader(cpuType: 0x01000007)),
        ('macho-32', machoHeader(magic: 0xfeedface)),
      ]) {
        final bin = await File(p.join(root.path, name)).writeAsBytes(bytes);
        await expectLater(
          auditHostBinaries(root, Host.macosArm64, [bin]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('does not contain a native macos-arm64 binary'),
            ),
          ),
          reason: name,
        );
      }
    });
  });

  group('PE delay-load, graph closure, and DLL validation', () {
    test(
      'delay-loaded DLL is accepted when bundled and rejected when missing',
      () async {
        final root = testFolder('sdk-audit-delay-');
        final app = await File(
          p.join(root.path, 'app.exe'),
        ).writeAsBytes(delayImportFixture('KERNEL32.DLL', 'delay_helper.dll'));
        await expectLater(
          auditHostBinaries(root, Host.windowsX64, [app]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('delay_helper.dll'),
            ),
          ),
        );
        await File(
          p.join(root.path, 'delay_helper.dll'),
        ).writeAsBytes(fixture('KERNEL32.DLL'));
        final audited = await auditHostBinaries(root, Host.windowsX64, [app]);
        expect(audited.keys, containsAll(['app.exe', 'delay_helper.dll']));
        expect((audited['app.exe']! as Map<String, Object>)['dependencies'], [
          'delay_helper.dll',
          'kernel32.dll',
        ]);
      },
    );

    test('VA-based delay import is rejected', () {
      expect(
        () => peImports(
          delayImportFixture(
            'KERNEL32.DLL',
            'delay_helper.dll',
            delayAttributes: 0,
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Unsupported VA-based PE delay import'),
          ),
        ),
      );
    });

    test('path-traversal DLL name is rejected', () {
      expect(
        () => peImports(fixture('../evil.dll')),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Invalid imported DLL name'),
          ),
        ),
      );
    });

    test('circular companion DLL graph terminates cleanly', () async {
      final root = testFolder('sdk-audit-cycle-');
      final app = await File(
        p.join(root.path, 'app.exe'),
      ).writeAsBytes(fixture('a.dll'));
      await File(p.join(root.path, 'a.dll')).writeAsBytes(fixture('b.dll'));
      await File(p.join(root.path, 'b.dll')).writeAsBytes(fixture('a.dll'));
      final audited = await auditHostBinaries(root, Host.windowsX64, [app]);
      expect(audited.keys, unorderedEquals(['app.exe', 'a.dll', 'b.dll']));
    });

    test('empty and unterminated PE import tables are rejected', () {
      final empty = fixture('KERNEL32.DLL');
      // Zero the import directory descriptor so only the terminator remains.
      empty.fillRange(512, 512 + 20, 0);
      expect(
        () => peImports(empty),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Empty PE import table'),
          ),
        ),
      );

      final unterminated = fixture('KERNEL32.DLL');
      // Shrink directory size to a single descriptor with no trailing terminator.
      ByteData.sublistView(unterminated).setUint32(88 + 124, 20, Endian.little);
      expect(
        () => peImports(unterminated),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Unterminated PE import table'),
          ),
        ),
      );
    });

    test(
      'api-ms-win-* and ext-ms-win-* DLLs are allowlisted without bundling',
      () async {
        final root = testFolder('sdk-audit-apiset-');
        final app = await File(p.join(root.path, 'app.exe')).writeAsBytes(
          delayImportFixture(
            'api-ms-win-crt-runtime-l1-1-0.dll',
            'ext-ms-win-kernel32-l1-1-0.dll',
          ),
        );
        final audited = await auditHostBinaries(root, Host.windowsX64, [app]);
        expect(audited.keys, ['app.exe']);
      },
    );
  });

  group('ELF readelf policy checks', () {
    test('rejects unbundled shared libraries libstdc++.so.6 and libz.so.1', () {
      for (final lib in ['libstdc++.so.6', 'libz.so.1']) {
        final report =
            '(NEEDED) Shared library: [libc.so.6]\n'
            '(NEEDED) Shared library: [$lib]\n'
            'Name: GLIBC_2.36';
        expect(
          () => auditElfReport(report),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Unbundled host dependency: $lib'),
            ),
          ),
        );
      }
    });

    test('rejects GLIBC_2.36.1 and GLIBC_3.0 while accepting GLIBC_2.36.0', () {
      const base = '(NEEDED) Shared library: [libc.so.6]\nName: ';
      expect(auditElfReport('${base}GLIBC_2.36.0')['glibc_versions'], [
        '2.36.0',
      ]);
      for (final version in ['2.36.1', '3.0']) {
        expect(
          () => auditElfReport('${base}GLIBC_$version'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('GLIBC_$version exceeds the 2.36 baseline'),
            ),
          ),
        );
      }
    });

    test('rejects reports missing NEEDED or GLIBC version records', () {
      for (final report in [
        'Name: GLIBC_2.36',
        '(NEEDED) Shared library: [libc.so.6]',
      ]) {
        expect(
          () => auditElfReport(report),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('ELF is missing its dynamic runtime records'),
            ),
          ),
        );
      }
    });
  });
}
