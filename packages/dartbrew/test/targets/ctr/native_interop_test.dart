import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/ffigen.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/sdk/devkitpro.dart';
import 'package:dartbrew/src/sdk/package_config.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/elf_audit.dart';
import 'package:dartbrew/src/targets/ctr/hook_defaults.dart';
import 'package:dartbrew/src/targets/ctr/hooks.dart';
import 'package:dartbrew/src/targets/ctr/link_template.dart';
import 'package:dartbrew/src/targets/ctr/native_config.dart';
import 'package:dartbrew/src/targets/ctr/native_sources.dart';
import 'package:dartbrew/src/targets/ctr/package.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:dartbrew/src/targets/ctr/symbol_table.dart';
import 'package:dartbrew/src/targets/ctr/toolchain_config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/fake_sdk.dart';
import '../../support/test_folder.dart';

final class _FakeProcess implements Process {
  @override
  Future<int> get exitCode async => 0;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  int get pid => 1;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

void main() {
  group('readCtrNativeConfig', () {
    late Directory temp;
    setUp(() => temp = testFolder('ctr-native-cfg-'));

    test(
      'parses sources, include_dirs, defines, exports, and shared_libraries',
      () {
        File(p.join(temp.path, 'src', 'add.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int add(int a, int b) { return a + b; }\n');
        File(p.join(temp.path, 'src', 'plugin.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int mul(int a, int b) { return a * b; }\n');
        Directory(p.join(temp.path, 'include')).createSync(recursive: true);
        File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    sources:
      - src/add.c
    include_dirs:
      - include
    defines:
      FOO: 1
      BAR: null
    exports:
      - hidScanInput
      - add
    link_mode: dynamic
    shared_libraries:
      libplugin.so:
        sources:
          - src/plugin.c
hooks:
  user_defines:
    sqlite3:
      source: custom
''');

        final config = readCtrNativeConfig(temp.path);
        expect(config.sources, [p.join(temp.path, 'src', 'add.c')]);
        expect(config.includeDirs, [p.join(temp.path, 'include')]);
        expect(config.defines, {'FOO': '1', 'BAR': null});
        expect(config.exports, ['add', 'hidScanInput']);
        expect(config.linkMode, NativeLinkMode.dynamicLink);
        expect(config.sharedLibraries.single.fileName, 'libplugin.so');
        expect(config.hookUserDefines['sqlite3'], {'source': 'custom'});
      },
    );

    test(
      'rejects escaping paths, bad symbol names, and bad shared library names',
      () {
        File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    exports:
      - "foo; .word bar"
''');
        expect(() => readCtrNativeConfig(temp.path), throwsFormatException);

        File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    sources:
      - ../outside.c
''');
        expect(() => readCtrNativeConfig(temp.path), throwsFormatException);

        for (final badName in [
          '../evil.so',
          '.hidden.so',
          '-lfoo.so',
          'liba.so.abc',
          'liba.so.',
          r'a\b.so',
          'lib..a.so',
          'libc.so.6',
          'libm.so.6',
          'libpthread.so.0',
          'lib${'a' * 250}.so',
        ]) {
          File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      "$badName":
        - src/a.c
''');
          expect(
            () => readCtrNativeConfig(temp.path),
            throwsFormatException,
            reason: badName,
          );
        }
      },
    );

    test('parses depends_on and versioned sonames and rejects self-dep, '
        'cycles, invalid depends_on, and case-insensitive duplicates', () {
      File(p.join(temp.path, 'src', 'a.c'))
        ..createSync(recursive: true)
        ..writeAsStringSync('int a(void) { return 1; }\n');
      File(p.join(temp.path, 'src', 'b.c'))
        ..createSync(recursive: true)
        ..writeAsStringSync('int b(void) { return 2; }\n');
      File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      libbase.so.1:
        sources:
          - src/b.c
      libapp.so:
        sources:
          - src/a.c
        depends_on:
          - libbase.so.1
          - libhook.so
          - libbase.so.1
''');
      final cfg = readCtrNativeConfig(temp.path);
      final appSpec = cfg.sharedLibraries.singleWhere(
        (s) => s.fileName == 'libapp.so',
      );
      expect(appSpec.dependsOn, ['libbase.so.1', 'libhook.so']);
      final baseSpec = cfg.sharedLibraries.singleWhere(
        (s) => s.fileName == 'libbase.so.1',
      );
      expect(baseSpec.dependsOn, isEmpty);

      // Self-dependency rejected.
      File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      libself.so:
        sources:
          - src/a.c
        depends_on:
          - libself.so
''');
      expect(() => readCtrNativeConfig(temp.path), throwsFormatException);

      // Intra-project cycle rejected.
      File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      liba.so:
        sources:
          - src/a.c
        depends_on:
          - libb.so
      libb.so:
        sources:
          - src/b.c
        depends_on:
          - liba.so
''');
      expect(
        () => readCtrNativeConfig(temp.path),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('liba.so'),
          ),
        ),
      );

      // Invalid depends_on entry rejected.
      for (final badDep in [
        '../x.so',
        '.hidden.so',
        '-lfoo.so',
        'liba.so.abc',
        'libc.so.6',
        'lib${'a' * 250}.so',
        '',
      ]) {
        File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      liba.so:
        sources:
          - src/a.c
        depends_on:
          - "$badDep"
''');
        expect(
          () => readCtrNativeConfig(temp.path),
          throwsFormatException,
          reason: badDep,
        );
      }

      // Case-conflicting depends_on entries rejected.
      File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      liba.so:
        sources:
          - src/a.c
        depends_on:
          - libB.so
          - libb.so
''');
      expect(() => readCtrNativeConfig(temp.path), throwsFormatException);

      // Case-insensitive duplicate shared library names rejected.
      File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      libDup.so:
        sources:
          - src/a.c
      libdup.so:
        sources:
          - src/b.c
''');
      expect(() => readCtrNativeConfig(temp.path), throwsFormatException);
    });
  });

  group('symbol_table', () {
    test(
      'filters kernel @Native and .so imports while keeping explicit exports',
      () {
        final symbols = computeExportedSymbols(
          projectDefinedSymbols: {'add', 'main', 'helper'},
          explicitExports: ['explicit_sym'],
          kernelNativeSymbols: {'hidScanInput', 'dead_windows_api'},
          sharedLibraryImports: {'__aeabi_idiv', 'intentionally_missing'},
          availableLinkSymbols: {
            'add',
            'helper',
            'hidScanInput',
            '__aeabi_idiv',
            'malloc',
          },
          includeBaseline: true,
        );
        expect(symbols, [
          '__aeabi_idiv',
          'add',
          'explicit_sym',
          'helper',
          'hidScanInput',
          'malloc',
        ]);
        final asm = generateExportTableAssembly(symbols);
        expect(asm, contains('.global ctr_exported_symbols'));
        expect(asm, contains('.word ${symbols.length}'));
        expect(asm, contains('.word .Lctr_exp_name_0, __aeabi_idiv'));
        expect(asm, isNot(contains('dead_windows_api')));
        expect(asm, isNot(contains('intentionally_missing')));
      },
    );

    test(
      'rejects unsafe assembly symbol injection and deduplicates symbols',
      () {
        expect(
          () => generateExportTableAssembly(['good', 'bad\n.word evil']),
          throwsFormatException,
        );
        final asm = generateExportTableAssembly(['b', 'a', 'b']);
        expect(asm, contains('.word 2'));
      },
    );

    test(
      'buildCtrExportTable uses nm -D and subtracts transitive DT_NEEDED '
      'companion symbols while keeping app/CRT and unrelated symbols',
      () async {
        final fake = ctrBuildSdk();
        final devkitPro = await DevkitPro.discover(
          environment: fake.environment,
          start: startBuildStub,
        );
        final sdk = await NativeSdk.load(fake.root.path);
        final work = testFolder('ctr-exp-needed-');
        final libA = File(p.join(work.path, 'liba.so'))..writeAsStringSync('a');
        final libB = File(p.join(work.path, 'libb.so'))..writeAsStringSync('b');
        final libC = File(p.join(work.path, 'libc_dep.so.1'))
          ..writeAsStringSync('c');
        final libUnrelated = File(p.join(work.path, 'libother.so'))
          ..writeAsStringSync('other');

        final nmCalls = <List<String>>[];
        final res = await buildCtrExportTable(
          projectAndHookElfs: const [],
          explicitExports: const [],
          kernelNativeSymbols: const {},
          sharedLibraries: [
            StagedSharedLibrary(fileName: 'liba.so', file: libA, sha256Hex: ''),
            StagedSharedLibrary(fileName: 'libb.so', file: libB, sha256Hex: ''),
            StagedSharedLibrary(
              fileName: 'libc_dep.so.1',
              file: libC,
              sha256Hex: '',
            ),
            StagedSharedLibrary(
              fileName: 'libother.so',
              file: libUnrelated,
              sha256Hex: '',
            ),
          ],
          sharedLibraryDeps: const {
            'liba.so': ['libb.so'],
            'libb.so': ['libc_dep.so.1'],
            'libc_dep.so.1': [],
            'libother.so': [],
          },
          runtimeArchive: '/fake/runtime.a',
          ioArchive: '/fake/io.a',
          devkitPro: devkitPro,
          work: work,
          run: SdkStageRunner(
            sdk,
            work,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  if (args.contains('-o')) {
                    File(args[args.indexOf('-o') + 1]).writeAsStringSync('obj');
                  }
                  return _FakeProcess();
                },
          ),
          runToolOutput: (tool, args) async {
            if (tool == 'nm') nmCalls.add(args);
            final target = args.last;
            if (tool == 'nm' && args.contains('-D') && args.contains('-u')) {
              if (target == libA.path) {
                return '         U sym_from_c@VER_1\n'
                    '         U sym_from_app@@VER_2\n'
                    '         U sym_from_other\n'
                    '         v weak_from_c@VER_1\n'
                    '         v weak_from_app\n';
              }
              return '';
            }
            if (tool == 'nm' &&
                args.contains('-D') &&
                args.contains('--defined-only')) {
              if (target == libB.path) {
                return 'sym_from_b T 00000000 00000004\n';
              }
              if (target == libC.path) {
                return 'sym_from_c@@VER_1 T 00000000 00000004\n'
                    'weak_from_c@VER_1 W 00000000 00000004\n';
              }
              if (target == libUnrelated.path) {
                return 'sym_from_other T 00000000 00000004\n';
              }
              return '';
            }
            if (tool == 'nm' && target == '/fake/runtime.a') {
              return 'sym_from_c T 00000000 00000004\n'
                  'weak_from_c T 00000000 00000004\n'
                  'sym_from_app@@VER_2 T 00000000 00000004\n'
                  'weak_from_app T 00000000 00000004\n'
                  'sym_from_other T 00000000 00000004\n';
            }
            return '';
          },
        );

        expect(res.objectPath, isNotNull);
        expect(
          nmCalls.any(
            (a) => a.contains('-D') && a.contains('-u') && a.last == libA.path,
          ),
          isTrue,
        );
        expect(
          nmCalls.any(
            (a) =>
                a.contains('-D') &&
                a.contains('--defined-only') &&
                a.last == libC.path,
          ),
          isTrue,
        );
        final exportsAsm = File(
          p.join(work.path, 'exports.S'),
        ).readAsStringSync();
        expect(exportsAsm, contains('sym_from_app'));
        expect(exportsAsm, contains('weak_from_app'));
        expect(exportsAsm, contains('sym_from_other'));
        expect(exportsAsm, isNot(contains('sym_from_c')));
        expect(exportsAsm, isNot(contains('weak_from_c')));
      },
    );
  });

  group('elf_audit', () {
    test('parses nm defined/undefined symbols ignoring ARM mapping symbols, '
        'stripping ELF versions, and accepting weak object undefs', () {
      const defined = '''
\$a.0 t 00000000
\$d t 00000004
add T 00000000 00000008
my_var D 00000010 00000004
ver_default@@GLIBC_2.4 T 00000020 00000004
ver_compat@LIB_1 T 00000024 00000004
@only_ver T 00000028 00000004
ext_fn U
''';
      expect(parseDefinedElfSymbols(defined), {
        'add',
        'my_var',
        'ver_default',
        'ver_compat',
      });
      const undef = '''
         U host_log
         U __aeabi_idiv
         w weak_sym
         v weak_obj@VER_1
         U ver_undef@@VER_2
         U @empty_ver
''';
      expect(parseUndefinedElfSymbols(undef), {
        'host_log',
        '__aeabi_idiv',
        'weak_sym',
        'weak_obj',
        'ver_undef',
      });
    });

    test('rejects banned ARMv7 mnemonics and high VFP registers', () {
      expect(
        () => auditCtrDisassembly('   0: e710f110 \tsdiv\tr0, r0, r1\n'),
        throwsFormatException,
      );
      expect(
        () => auditCtrDisassembly('   0: eeb00b40 \tvadd.f64\td16, d0, d1\n'),
        throwsFormatException,
      );
      // Normal ARMv6K VFP arithmetic is allowed for user/hook code.
      expect(
        () => auditCtrDisassembly('   0: ee300b01 \tvadd.f64\td0, d0, d1\n'),
        returnsNormally,
      );
      // Soft-math mode rejects VFP arithmetic.
      expect(
        () => auditCtrDisassembly(
          '   0: ee300b01 \tvadd.f64\td0, d0, d1\n',
          allowVfpArithmetic: false,
        ),
        throwsFormatException,
      );
    });

    test('rejects host/glibc and invalid DT_NEEDED entries while allowing CTR '
        'companion sonames', () async {
      Future<void> runAudit(String dep) => auditCtrElf(
        '/tmp/libbad.so',
        isSharedLibrary: true,
        run: (tool, args) async {
          if (tool == 'readelf' && args.first == '-h') {
            return 'ELF Header:\n  Class: ELF32\n  Data: 2s complement, little endian\n'
                '  Type: DYN (Shared object file)\n  Machine: ARM\n'
                '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
          }
          if (tool == 'readelf' && args.first == '-dW') {
            return ' 0x00000001 (NEEDED) Shared library: [$dep]\n';
          }
          if (tool == 'readelf' && args.first == '-A') {
            return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
          }
          return ' 0: e12fff1e bx lr\n';
        },
      );

      for (final dep in [
        'libc.so.6',
        'libm.so.6',
        'libpthread.so.0',
        'libdl.so.2',
        'libgcc_s.so.1',
        'ld-linux-armhf.so.3',
        'libstdc++.so.6',
        '../evil.so',
        '/usr/lib/libfoo.so',
      ]) {
        await expectLater(
          runAudit(dep),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains(dep),
            ),
          ),
          reason: dep,
        );
      }

      for (final dep in ['libbase.so', 'libz.so.1', 'libbar-2.0.so.1.2']) {
        await expectLater(runAudit(dep), completes, reason: dep);
      }
    });

    test('rejects embedded bracket, empty NEEDED, malformed NEEDED line, and '
        '65 duplicate NEEDED entries while ignoring spoofed DT_SONAME/DT_RUNPATH '
        'in both auditCtrElf and validateSharedLibraryClosure', () async {
      final dir = testFolder('ctr-needed-spoof-');
      final soFile = File(p.join(dir.path, 'libtest.so'))
        ..writeAsStringSync('so');
      final staged = StagedSharedLibrary(
        fileName: 'libtest.so',
        file: soFile,
        sha256Hex: '',
      );

      Future<String> Function(String, List<String>) stubFor(
        String dynamicOutput,
      ) => (tool, args) async {
        if (tool == 'readelf' && args.first == '-h') {
          return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
              '  Type: DYN (Shared object file)\n  Machine: ARM\n'
              '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
        }
        if (tool == 'readelf' && args.first == '-dW') {
          return dynamicOutput;
        }
        if (tool == 'readelf' && args.first == '-A') {
          return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
        }
        return ' 0: e12fff1e bx lr\n';
      };

      final dup65 = List.filled(
        ctrMaxSharedLibraryNeeded + 1,
        ' 0x00000001 (NEEDED) Shared library: [libok.so]',
      ).join('\n');

      for (final badDynamic in [
        ' 0x00000001 (NEEDED) Shared library: [libok.so]../../evil\n',
        ' 0x00000001 (NEEDED) Shared library: []\n',
        ' 0x00000001 (NEEDED) garbage line without brackets\n',
        dup65,
      ]) {
        await expectLater(
          auditCtrElf(
            soFile.path,
            isSharedLibrary: true,
            run: stubFor(badDynamic),
          ),
          throwsFormatException,
          reason: badDynamic,
        );
        await expectLater(
          validateSharedLibraryClosure([staged], run: stubFor(badDynamic)),
          throwsFormatException,
          reason: badDynamic,
        );
      }

      // Spoofed DT_SONAME / DT_RUNPATH lines containing "(NEEDED)" must be
      // ignored rather than parsed as DT_NEEDED entries.
      const spoofed =
          ' 0x0000000e (SONAME) Library soname: [0x01 (NEEDED) Shared library: [libc.so.6]]\n'
          ' 0x0000001d (RUNPATH) Library runpath: [/tmp/(NEEDED) Shared library: [evil.so]]\n';
      expect(parseNeededSharedLibraries(spoofed), isEmpty);
      await expectLater(
        auditCtrElf(soFile.path, isSharedLibrary: true, run: stubFor(spoofed)),
        completes,
      );
      await expectLater(
        validateSharedLibraryClosure([staged], run: stubFor(spoofed)),
        completes,
      );
    });

    test(
      'rejects mixed-member static archives, ARMv7 Tag_CPU_arch, and multi-ELF .so',
      () async {
        // Archive with 1 valid ARMv6K member + 1 x86_64 member.
        await expectLater(
          auditCtrElf(
            '/tmp/libmixed.a',
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return '''
File: /tmp/libmixed.a(good.o)
ELF Header:
  Class: ELF32
  Data: 2's complement, little endian
  Type: REL
  Machine: ARM

File: /tmp/libmixed.a(evil.o)
ELF Header:
  Class: ELF64
  Data: 2's complement, little endian
  Type: REL
  Machine: Advanced Micro Devices X86-64
''';
              }
              return '';
            },
          ),
          throwsFormatException,
        );

        // Archive with 1 hard-float member + 1 soft-float member.
        await expectLater(
          auditCtrElf(
            '/tmp/libmixed_abi.a',
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return '''
File: /tmp/libmixed_abi.a(good.o)
ELF Header:
  Class: ELF32
  Data: 2's complement, little endian
  Machine: ARM

File: /tmp/libmixed_abi.a(soft.o)
ELF Header:
  Class: ELF32
  Data: 2's complement, little endian
  Machine: ARM
''';
              }
              if (tool == 'readelf' && args.first == '-A') {
                return '''
File: /tmp/libmixed_abi.a(good.o)
Attribute Section: aeabi
  Tag_CPU_arch: v6K
  Tag_ABI_VFP_args: VFP registers

File: /tmp/libmixed_abi.a(soft.o)
Attribute Section: aeabi
  Tag_CPU_arch: v6K
''';
              }
              return '';
            },
          ),
          throwsFormatException,
        );

        // ARMv7 .so rejected via Tag_CPU_arch even without banned disassembly.
        await expectLater(
          auditCtrElf(
            '/tmp/libarmv7.so',
            isSharedLibrary: true,
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                    '  Type: DYN\n  Machine: ARM\n'
                    '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
              }
              if (tool == 'readelf' && args.first.startsWith('-d')) return '';
              if (tool == 'readelf' && args.first == '-A') {
                return 'Attribute Section: aeabi\n  Tag_CPU_arch: v7\n'
                    '  Tag_FP_arch: VFPv3-D16\n  Tag_ABI_VFP_args: VFP registers\n';
              }
              return ' 0: e12fff1e bx lr\n';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('v7'),
            ),
          ),
        );

        // Archive passed as shared library rejected.
        await expectLater(
          auditCtrElf(
            '/tmp/fake.so',
            isSharedLibrary: true,
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'File: /tmp/fake.so(a.o)\nELF Header:\n  Class: ELF32\n'
                    '  Data: little endian\n  Type: DYN\n  Machine: ARM\n'
                    '  Flags: hard-float ABI\n';
              }
              return '';
            },
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'rejects NEON, VFPv3-on-ARMv6K, soft-float shared libraries, '
      'archive count mismatch, q registers, and Thumb-2 banned mnemonics',
      () async {
        // 1. NEON Tag_Advanced_SIMD_arch rejected.
        await expectLater(
          auditCtrElf(
            '/tmp/neon.o',
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                    '  Machine: ARM\n';
              }
              if (tool == 'readelf' && args.first == '-A') {
                return 'Tag_CPU_arch: v6K\n'
                    'Tag_Advanced_SIMD_arch: NEONv1\n'
                    'Tag_ABI_VFP_args: VFP registers\n';
              }
              return ' 0: e12fff1e bx lr\n';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('NEON'),
            ),
          ),
        );

        // 2. VFPv3 on ARMv6K rejected via Tag_FP_arch.
        await expectLater(
          auditCtrElf(
            '/tmp/vfpv3.o',
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                    '  Machine: ARM\n';
              }
              if (tool == 'readelf' && args.first == '-A') {
                return 'Tag_CPU_arch: v6K\n'
                    'Tag_FP_arch: VFPv3-D16\n'
                    'Tag_ABI_VFP_args: VFP registers\n';
              }
              return ' 0: e12fff1e bx lr\n';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('VFPv3-D16'),
            ),
          ),
        );

        // 3. Shared library missing hard-float ABI header flag rejected.
        await expectLater(
          auditCtrElf(
            '/tmp/libsoft_hdr.so',
            isSharedLibrary: true,
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                    '  Type: DYN (Shared object file)\n  Machine: ARM\n'
                    '  Flags: 0x5000200, Version5 EABI, soft-float ABI\n';
              }
              return '';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('hard-float EABI header flag'),
            ),
          ),
        );

        // 4. Shared library declaring Tag_ABI_VFP_args: AAPCS rejected.
        await expectLater(
          auditCtrElf(
            '/tmp/libaapcs.so',
            isSharedLibrary: true,
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                    '  Type: DYN (Shared object file)\n  Machine: ARM\n'
                    '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
              }
              if (tool == 'readelf' && args.first.startsWith('-d')) return '';
              if (tool == 'readelf' && args.first == '-A') {
                return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: AAPCS\n';
              }
              return ' 0: e12fff1e bx lr\n';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('AAPCS'),
            ),
          ),
        );

        // 5. Archive member-count mismatch between headers and attributes.
        await expectLater(
          auditCtrElf(
            '/tmp/libmismatch.a',
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return '''
File: /tmp/libmismatch.a(a.o)
ELF Header:
  Class: ELF32
  Data: little endian
  Machine: ARM

File: /tmp/libmismatch.a(b.o)
ELF Header:
  Class: ELF32
  Data: little endian
  Machine: ARM
''';
              }
              if (tool == 'readelf' && args.first == '-A') {
                return '''
File: /tmp/libmismatch.a(a.o)
Attribute Section: aeabi
  Tag_CPU_arch: v6K
  Tag_ABI_VFP_args: VFP registers
''';
              }
              return '';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('member count mismatch'),
            ),
          ),
        );

        // 6. NEON q0-q15 registers rejected.
        for (final reg in ['q0', 'q15']) {
          expect(
            () => auditCtrDisassembly(
              '   0: f2000d00 \tvadd.f32\t$reg, q1, q2\n',
            ),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains(reg),
              ),
            ),
          );
        }

        // 7. 32-bit Thumb-2 banned mnemonics rejected.
        expect(
          () => auditCtrDisassembly('   0: fb90 f0f1 \tsdiv\tr0, r0, r1\n'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('sdiv'),
            ),
          ),
        );
      },
    );

    test(
      'validateSharedLibraryClosure accepts valid diamond and 16-node chain, '
      'and rejects missing dep, cycle, depth > 16, > 64 entries, and total '
      'size > 24 MiB',
      () async {
        final dir = testFolder('ctr-shlib-closure-');
        StagedSharedLibrary makeLib(String name, {int bytes = 16}) {
          final file = File(p.join(dir.path, name));
          final raf = file.openSync(mode: FileMode.write);
          try {
            raf.truncateSync(bytes);
          } finally {
            raf.closeSync();
          }
          return StagedSharedLibrary(fileName: name, file: file, sha256Hex: '');
        }

        Future<String> Function(String, List<String>) fakeReadelf(
          Map<String, List<String>> deps,
        ) => (tool, args) async {
          expect(tool, 'readelf');
          expect(args.first, '-dW');
          final name = p.basename(args.last);
          final entries = deps[name] ?? const [];
          return [
            for (final d in entries)
              ' 0x00000001 (NEEDED) Shared library: [$d]',
          ].join('\n');
        };

        // 1. Valid diamond across merged project + hook bundles.
        final diamond = [
          makeLib('liba.so'),
          makeLib('libb.so'),
          makeLib('libc_dep.so'),
          makeLib('libd.so.1'),
        ];
        final diamondDeps = await validateSharedLibraryClosure(
          diamond,
          run: fakeReadelf({
            'liba.so': ['libb.so', 'libc_dep.so', 'libb.so'],
            'libb.so': ['libd.so.1'],
            'libc_dep.so': ['libd.so.1'],
            'libd.so.1': [],
          }),
        );
        expect(diamondDeps['liba.so'], ['libb.so', 'libc_dep.so']);
        expect(diamondDeps['libd.so.1'], isEmpty);

        // 2. Missing companion .so rejected.
        await expectLater(
          validateSharedLibraryClosure(
            [makeLib('libroot.so')],
            run: fakeReadelf({
              'libroot.so': ['libmissing.so.1'],
            }),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('libmissing.so.1'),
            ),
          ),
        );

        // 3. Static DT_NEEDED cycle rejected.
        await expectLater(
          validateSharedLibraryClosure(
            [makeLib('libx.so'), makeLib('liby.so')],
            run: fakeReadelf({
              'libx.so': ['liby.so'],
              'liby.so': ['libx.so'],
            }),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Cyclic DT_NEEDED'),
            ),
          ),
        );

        // 4. Chain of 16 passes; chain of 17 fails.
        final chain16 = [
          for (var i = 0; i < ctrMaxSharedLibraryDepth; i++)
            makeLib('libn$i.so'),
        ];
        final chain16Deps = {
          for (var i = 0; i < ctrMaxSharedLibraryDepth - 1; i++)
            'libn$i.so': ['libn${i + 1}.so'],
        };
        await expectLater(
          validateSharedLibraryClosure(chain16, run: fakeReadelf(chain16Deps)),
          completes,
        );

        final chain17 = [
          ...chain16,
          makeLib('libn$ctrMaxSharedLibraryDepth.so'),
        ];
        final chain17Deps = {
          ...chain16Deps,
          'libn${ctrMaxSharedLibraryDepth - 1}.so': [
            'libn$ctrMaxSharedLibraryDepth.so',
          ],
        };
        await expectLater(
          validateSharedLibraryClosure(chain17, run: fakeReadelf(chain17Deps)),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('depth'),
            ),
          ),
        );

        // 5. > 64 DT_NEEDED entries rejected.
        final manyLibs = [
          makeLib('libhub.so'),
          for (var i = 0; i <= ctrMaxSharedLibraryNeeded; i++)
            makeLib('libdep$i.so'),
        ];
        await expectLater(
          validateSharedLibraryClosure(
            manyLibs,
            run: fakeReadelf({
              'libhub.so': [
                for (var i = 0; i <= ctrMaxSharedLibraryNeeded; i++)
                  'libdep$i.so',
              ],
            }),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('$ctrMaxSharedLibraryNeeded'),
            ),
          ),
        );

        // 6. Total size > 24 MiB rejected.
        final halfPlus = (ctrMaxTotalSharedObjectBytes ~/ 2) + 1;
        await expectLater(
          validateSharedLibraryClosure([
            makeLib('libbig1.so', bytes: halfPlus),
            makeLib('libbig2.so', bytes: halfPlus),
          ], run: fakeReadelf(const {})),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('$ctrMaxTotalSharedObjectBytes'),
            ),
          ),
        );

        // 7. Per-file size > 16 MiB rejected.
        await expectLater(
          validateSharedLibraryClosure([
            makeLib('libsinglebig.so', bytes: ctrMaxSharedObjectBytes + 1),
          ], run: fakeReadelf(const {})),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('$ctrMaxSharedObjectBytes'),
            ),
          ),
        );

        // 8. Case-colliding duplicate fileNames rejected.
        await expectLater(
          validateSharedLibraryClosure([
            makeLib('libCase.so'),
            StagedSharedLibrary(
              fileName: 'libcase.so',
              file: File(p.join(dir.path, 'libCase.so')),
              sha256Hex: '',
            ),
          ], run: fakeReadelf(const {})),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Duplicate shared library'),
            ),
          ),
        );

        // 9. Symlinked .so rejected (skip only if host forbids file symlinks).
        final symTarget = makeLib('libreal.so');
        final symPath = p.join(dir.path, 'libsym.so');
        var symCreated = false;
        try {
          Link(symPath).createSync(symTarget.file.path);
          symCreated = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        }
        if (symCreated) {
          await expectLater(
            validateSharedLibraryClosure([
              StagedSharedLibrary(
                fileName: 'libsym.so',
                file: File(symPath),
                sha256Hex: '',
              ),
            ], run: fakeReadelf(const {})),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains('not a regular file'),
              ),
            ),
          );
        }
      },
    );

    test('CtrToolchainConfig.resolve verifies sealed runtime headers and '
        'propagates compile-plan integrity errors', () async {
      final devkit = ctrBuildSdk();
      final devkitPro = await DevkitPro.discover(
        environment: devkit.environment,
        start: startBuildStub,
      );

      // Valid sealed dart_api_dl.h and compile-plan.json resolve cleanly.
      final validFixture = fakeSdk(
        assets: {
          'compile-plan.json': jsonEncode({
            'cflags': ['-marm', '-march=armv6k', '-mfloat-abi=hard'],
          }),
          'native-src/sdk/runtime/include/dart_api_dl.h': '// dl header\n',
          'native-src/sdk/runtime/include/dart_api.h': '// api header\n',
        },
      );
      final validSdk = await NativeSdk.load(validFixture.root.path);
      final resolved = CtrToolchainConfig.resolve(
        devkitPro: devkitPro,
        sdk: validSdk,
      );
      expect(resolved.cflags, ['-marm', '-march=armv6k', '-mfloat-abi=hard']);
      expect(
        resolved.sdkRuntimeIncludeDir,
        p.join(
          validFixture.root.path,
          'native-src',
          'sdk',
          'runtime',
          'include',
        ),
      );

      // Tampering with a sealed runtime header fails resolution on a fresh load.
      File(
        p.join(
          validFixture.root.path,
          'native-src',
          'sdk',
          'runtime',
          'include',
          'dart_api.h',
        ),
      ).writeAsStringSync('// tampered\n');
      final tamperedHeaderSdk = await NativeSdk.load(validFixture.root.path);
      expect(
        () => CtrToolchainConfig.resolve(
          devkitPro: devkitPro,
          sdk: tamperedHeaderSdk,
        ),
        throwsA(isA<FormatException>()),
      );

      // Tampering with compile-plan.json propagates FormatException instead
      // of silently falling back to defaultCtrCflags.
      final planFixture = fakeSdk(
        assets: {
          'compile-plan.json': jsonEncode({
            'cflags': ['-marm', '-march=armv6k'],
          }),
        },
      );
      final planSdk = await NativeSdk.load(planFixture.root.path);
      File(
        p.join(planFixture.root.path, 'compile-plan.json'),
      ).writeAsStringSync('{"cflags":["-tampered"]}');
      expect(
        () => CtrToolchainConfig.resolve(devkitPro: devkitPro, sdk: planSdk),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('ctrLinkArguments nativeInputs', () {
    test(
      'inserts nativeInputs right after payload without mutating ctrLinkTemplate',
      () async {
        final args = await ctrLinkArguments(
          ctrLinkTemplate,
          launcher: const ['launcher.o'],
          nativeInputs: const [
            'exports.o',
            'add.o',
            '--start-group',
            'libfoo.a',
            '--end-group',
          ],
          outputs: const {
            'map': 'app.map',
            'elf': 'app.elf',
            'program': 'program.o',
            'payload': 'payload.o',
            'soft_math': 'soft-math.o',
            'io': 'io.a',
            'runtime': 'runtime.a',
          },
          targetFile: (name) async => '/dkp/$name',
        );
        final payloadIndex = args.indexOf('payload.o');
        final softMathIndex = args.indexOf('soft-math.o');
        expect(args.sublist(payloadIndex + 1, softMathIndex), [
          'exports.o',
          'add.o',
          '--start-group',
          'libfoo.a',
          '--end-group',
        ]);
      },
    );
  });

  group('hooks & hook_defaults', () {
    test('project overrides take precedence over CTR hook defaults', () async {
      final fake = fakeSdk();
      final sdk = await NativeSdk.load(fake.root.path);

      expect(
        resolveHookUserDefines(
          packageName: 'sqlite3',
          sdk: sdk,
          projectOverrides: const {},
        ),
        {'source': 'source'},
      );
      expect(
        resolveHookUserDefines(
          packageName: 'sqlite3',
          sdk: sdk,
          projectOverrides: const {
            'sqlite3': {'source': 'system'},
          },
        ),
        {'source': 'system'},
      );
    });

    test(
      'ctrBundledSqlite3SourceAsset populates sqlite3 source defines when sealed',
      () async {
        final fake = fakeSdk(
          assets: {ctrBundledSqlite3SourceAsset: '/* sqlite3 amalgamation */'},
        );
        final sdk = await NativeSdk.load(fake.root.path);
        final resolved = resolveHookUserDefines(
          packageName: 'sqlite3',
          sdk: sdk,
          projectOverrides: const {},
        );
        expect(resolved['source'], 'source');
        expect(resolved['path'], sdk.asset(ctrBundledSqlite3SourceAsset));
        expect(resolved['additional_flags'], ['-Os', '-Wl,-z,undefs']);
        final defines = resolved['defines']! as Map<String, Object?>;
        expect(defines['default_options'], isFalse);
        expect(
          (defines['defines']! as Map<String, Object?>)['SQLITE_WASI'],
          '1',
        );
      },
    );

    test('encodes native_assets.yaml for ctr_arm and buildHookInputJson', () {
      final yaml = encodeNativeAssetsYaml({
        'package:foo/foo.dart': ['process'],
        'package:bar/bar.dart': ['relative', 'lib/libbar.so'],
      });
      final decoded = jsonDecode(yaml) as Map<String, Object?>;
      expect(decoded['format-version'], [1, 0, 0]);
      final nativeAssets = decoded['native-assets']! as Map<String, Object?>;
      expect(nativeAssets.keys, ['ctr_arm']);

      final input = buildHookInputJson(
        packageName: 'demo',
        packageRoot: Directory('/pkg'),
        projectRoot: Directory('app with spaces'),
        outDirShared: Directory('/work/shared'),
        outFile: File('/work/out.json'),
        linkMode: NativeLinkMode.staticLink,
        cc: File('/work/ctr-gcc'),
        ld: File('/work/ctr-ld'),
        ar: File('/work/ctr-gcc-ar'),
        userDefines: const {'source': 'source', 'path': 'native/demo.c'},
      );
      expect(input['user_defines'], {
        'workspace_pubspec': {
          'base_path': Directory('app with spaces').absolute.uri.toFilePath(),
          'defines': {'source': 'source', 'path': 'native/demo.c'},
        },
      });
      final config = input['config']! as Map<String, Object?>;
      final code =
          (config['extensions']! as Map<String, Object?>)['code_assets']!
              as Map<String, Object?>;
      expect(code['target_os'], 'linux');
      expect(code['target_architecture'], 'arm');
      expect(code['link_mode_preference'], 'static');
    });
  });

  group('ffigen config merge & PackageConfig', () {
    for (final config in [null, 'config/bindings.yaml']) {
      test(
        'ffigen resolves paths next to ${config ?? 'pubspec.yaml'}',
        () async {
          final fake = ctrBuildSdk();
          final project = testFolder('ctr-ffigen-');
          final source = File(p.join(project.path, config ?? 'pubspec.yaml'))
            ..createSync(recursive: true);
          const base = {
            'output': 'lib/controls.dart',
            'headers': {
              'entry-points': ['native/controls.h'],
            },
          };
          final original = jsonEncode(
            config == null ? {'name': 'controls', 'ffigen': base} : base,
          );
          source.writeAsStringSync(original);
          late File temporary;
          final runner = CommandRunner<int>('dartbrew', 'test')
            ..addCommand(
              ffigenCommand(
                environment: fake.environment,
                start:
                    (
                      executable,
                      arguments, {
                      workingDirectory,
                      environment,
                      mode = ProcessStartMode.normal,
                    }) async {
                      if (arguments.firstOrNull != 'run') {
                        return startBuildStub(executable, arguments);
                      }
                      expect(workingDirectory, project.path);
                      expect(arguments.take(3), ['run', 'ffigen', '--config']);
                      temporary = File(arguments[3]);
                      expect(temporary.parent.path, source.parent.path);
                      expect(temporary.path, isNot(source.path));
                      final merged =
                          jsonDecode(temporary.readAsStringSync()) as Map;
                      expect(merged['headers'], base['headers']);
                      expect(merged['output'], base['output']);
                      expect(
                        merged['compiler-opts'],
                        containsAll([
                          '--target=armv6k-none-eabihf',
                          '-fshort-enums',
                        ]),
                      );
                      return _FakeProcess();
                    },
              ),
            );
          final llvmDir = testFolder('ctr-ffigen-llvm-');
          expect(
            await runner.run([
              'ffigen',
              '--sdk',
              fake.root.path,
              '--project-directory',
              project.path,
              '--llvm-path',
              llvmDir.path,
              if (config != null) ...['--config', config],
            ]),
            0,
          );
          expect(source.readAsStringSync(), original);
          expect(temporary.existsSync(), isFalse);
        },
      );
    }

    test('quotes generated include paths for the FFIgen tokenizer', () {
      final merged = mergeFfigenConfig(
        baseConfig: {'compiler-opts': '-Iinclude -DCUSTOM=1'},
        ctrCompilerOpts: const [
          r'-IC:\installed sdk\include',
          r'-IC:\trailing sdk\',
          '-isystem',
          '/sys root/include',
        ],
      );
      expect(merged['compiler-opts'], [
        r'"-IC:\installed sdk\include"',
        r'"-IC:\trailing sdk\\"',
        '-isystem',
        '"/sys root/include"',
        '-Iinclude -DCUSTOM=1',
      ]);
    });

    test(
      'prepends CTR compiler-opts without overwriting user opts or llvm-path',
      () {
        final merged = mergeFfigenConfig(
          baseConfig: {
            'name': 'Bindings',
            'compiler-opts': ['-Iinclude', '-DCUSTOM=1'],
          },
          ctrCompilerOpts: const ['--target=armv6k-none-eabihf', '-D__3DS__'],
          llvmPath: '/opt/llvm',
        );
        expect(merged['compiler-opts'], [
          '--target=armv6k-none-eabihf',
          '-D__3DS__',
          '-Iinclude',
          '-DCUSTOM=1',
        ]);
        expect(merged['llvm-path'], ['/opt/llvm']);

        // Explicit user llvm-path is preserved.
        final withCustomLlvm = mergeFfigenConfig(
          baseConfig: {
            'llvm-path': ['/custom/llvm'],
          },
          ctrCompilerOpts: const ['-D__3DS__'],
          llvmPath: '/opt/llvm',
        );
        expect(withCustomLlvm['llvm-path'], ['/custom/llvm']);
      },
    );

    test(
      'PackageConfig rejects unsafe file URIs, bad names, and duplicates',
      () {
        final temp = testFolder('ctr-pkgcfg-');
        final bad = File(p.join(temp.path, 'package_config.json'))
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {'name': 'evil', 'rootUri': 'http://example.com/pkg'},
              ],
            }),
          );
        expect(() => PackageConfig.read(bad), throwsFormatException);

        // Path-traversal package name rejected.
        bad.writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {'name': '../../../escape', 'rootUri': '../pkg'},
            ],
          }),
        );
        expect(() => PackageConfig.read(bad), throwsFormatException);

        // Duplicate package names rejected.
        bad.writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {'name': 'dup', 'rootUri': '../a'},
              {'name': 'dup', 'rootUri': '../b'},
            ],
          }),
        );
        expect(() => PackageConfig.read(bad), throwsFormatException);
      },
    );

    test('runCtrBuildHooks isolates package named "wrappers", rejects escaping '
        'assets, oversized output.json, and toolchain.cfg newlines', () async {
      final fake = ctrBuildSdk();
      final sdk = await NativeSdk.load(fake.root.path);
      final devkitPro = await DevkitPro.discover(
        environment: fake.environment,
        start: startBuildStub,
      );
      final temp = testFolder('ctr-hooks-sec-');
      final wrapperBin = File(p.join(temp.path, 'ctr-cc-wrapper'))
        ..writeAsStringSync('stub');
      final pkgDir = Directory(p.join(temp.path, 'pkg_wrappers'))
        ..createSync(recursive: true);
      File(p.join(pkgDir.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// stub\n');
      final pkgCfg =
          File(p.join(temp.path, '.dart_tool', 'package_config.json'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              jsonEncode({
                'configVersion': 2,
                'packages': [
                  {'name': 'wrappers', 'rootUri': pkgDir.uri.toString()},
                ],
              }),
            );
      final toolchain = CtrToolchainConfig(
        devkitPro: devkitPro,
        cflags: const ['-marm', '-march=armv6k'],
        libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
      );

      Future<String> fakeToolOutput(String tool, List<String> args) async {
        if (tool == 'readelf' && args.first == '-h') {
          return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
              '  Machine: ARM\n';
        }
        if (tool == 'readelf' && args.first == '-A') {
          return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
        }
        return ' 0: e12fff1e bx lr\n';
      }

      SdkStageRunner fakeRunner(
        Directory work,
        void Function(File outFile) writeOutput,
      ) => SdkStageRunner(
        sdk,
        work,
        start:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              expect(arguments.first, startsWith('--packages='));
              expect(arguments[1], '-Ddartbrew.target=ctr');
              final cfgArg = arguments.firstWhere(
                (a) => a.startsWith('--config='),
              );
              final input =
                  jsonDecode(
                        File(
                          cfgArg.substring('--config='.length),
                        ).readAsStringSync(),
                      )
                      as Map<String, Object?>;
              writeOutput(File(input['out_file']! as String));
              return _FakeProcess();
            },
      );

      // 1. Package named "wrappers" gets isolated under hooks/packages/wrappers.
      final work1 = Directory(p.join(temp.path, 'work1'))
        ..createSync(recursive: true);
      final res = await runCtrBuildHooks(
        projectRoot: temp,
        sdk: sdk,
        toolchain: toolchain,
        packageConfig: pkgCfg,
        nativeConfig: const CtrNativeConfig(),
        work: work1,
        compilerWrapperExecutable: wrapperBin,
        runToolOutput: fakeToolOutput,
        run: fakeRunner(
          work1,
          (outFile) => outFile.writeAsStringSync(
            jsonEncode({'assets': const <Object>[]}),
          ),
        ),
      );
      expect(res.isEmpty, isTrue);
      expect(
        File(
          p.join(work1.path, 'hooks', 'wrappers', 'toolchain.cfg'),
        ).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(work1.path, 'hooks', 'packages', 'wrappers', 'input.json'),
        ).existsSync(),
        isTrue,
      );

      // 2. Hook returning an asset outside pkgWork/pkgRoot is rejected.
      final outsideFile = File(p.join(temp.path, 'outside.a'))
        ..writeAsStringSync('outside');
      final work2 = Directory(p.join(temp.path, 'work2'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          projectRoot: temp,
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          nativeConfig: const CtrNativeConfig(),
          work: work2,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: fakeToolOutput,
          run: fakeRunner(
            work2,
            (outFile) => outFile.writeAsStringSync(
              jsonEncode({
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:wrappers/x.dart',
                      'file': outsideFile.path,
                      'link_mode': {'type': 'static'},
                    },
                  },
                ],
              }),
            ),
          ),
        ),
        throwsFormatException,
      );

      // 3. Oversized output.json (> maxConfigBytes) is rejected.
      final work3 = Directory(p.join(temp.path, 'work3'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          projectRoot: temp,
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          nativeConfig: const CtrNativeConfig(),
          work: work3,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: fakeToolOutput,
          run: fakeRunner(
            work3,
            (outFile) => outFile.writeAsStringSync(' ' * (maxConfigBytes + 1)),
          ),
        ),
        throwsFormatException,
      );

      // 4. Embedded newline in toolchain.cfg flag is rejected.
      final badToolchain = CtrToolchainConfig(
        devkitPro: devkitPro,
        cflags: const ['-marm', '-DFOO=1\ngcc=/bin/evil'],
        libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
      );
      final work4 = Directory(p.join(temp.path, 'work4'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          projectRoot: temp,
          sdk: sdk,
          toolchain: badToolchain,
          packageConfig: pkgCfg,
          nativeConfig: const CtrNativeConfig(),
          work: work4,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: fakeToolOutput,
          run: fakeRunner(work4, (_) {}),
        ),
        throwsFormatException,
      );
    });
  });

  group('native interop vertical slices', () {
    Future<Process> startNativeStub(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
      ProcessStartMode mode = ProcessStartMode.normal,
      bool emitNativeDepfile = true,
      void Function(String tool, List<String> args)? onCall,
      void Function(String outFile, String pkgRoot)? onHook,
      int? sharedLibSizeBytes,
      List<int>? debugSoBytes,
    }) async {
      final tool = p
          .basenameWithoutExtension(executable)
          .replaceFirst('arm-none-eabi-', '');
      onCall?.call(tool, arguments);
      if (tool == 'readelf' &&
          arguments.first == '-h' &&
          RegExp(r'\.so(?:\.[0-9]+)*$').hasMatch(arguments.last)) {
        return _QueryResultProcess(
          'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
          '  Type: DYN (Shared object file)\n  Machine: ARM\n'
          '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n',
        );
      }
      if (tool == 'readelf' &&
          arguments.first.startsWith('-d') &&
          RegExp(r'\.so(?:\.[0-9]+)*$').hasMatch(arguments.last)) {
        return _QueryResultProcess('');
      }
      if (tool == 'gcc' &&
          !arguments.contains('-c') &&
          arguments.contains('-o') &&
          !arguments.last.startsWith('-print-file-name=')) {
        final outPath = arguments[arguments.indexOf('-o') + 1];
        if (sharedLibSizeBytes != null) {
          final raf = File(outPath).openSync(mode: FileMode.write);
          try {
            raf.truncateSync(sharedLibSizeBytes);
          } finally {
            raf.closeSync();
          }
        } else {
          File(outPath).writeAsStringSync('fake shared object');
        }
        return _FakeProcess();
      }
      if (tool == 'snapshot' &&
          debugSoBytes != null &&
          arguments.any((a) => a.startsWith('--save-debugging-info='))) {
        final debugPath = arguments
            .firstWhere((a) => a.startsWith('--save-debugging-info='))
            .substring('--save-debugging-info='.length);
        final proc = await startDepfileBuildStub(
          executable,
          arguments,
          workingDirectory: workingDirectory,
          environment: environment,
          mode: mode,
          emitNativeDepfile: emitNativeDepfile,
          onHook: onHook,
        );
        final code = await proc.exitCode;
        File(debugPath).writeAsBytesSync(debugSoBytes);
        return _StaticExitProcess(code);
      }
      return startDepfileBuildStub(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
        mode: mode,
        emitNativeDepfile: emitNativeDepfile,
        onHook: onHook,
      );
    }

    test(
      'compiles C++ sources with include_packages, links -fPIC .so, embeds '
      'RomFS lib/, and packages SDROOT/3ds/<app>/lib and <out>/lib',
      () async {
        final fake = ctrBuildSdk();
        final sdk = await NativeSdk.load(fake.root.path);
        final owner = testFolder('ctr-native-cpp-');
        final project = Directory(p.join(owner.path, 'project'))..createSync();
        final incPkg = Directory(p.join(owner.path, 'inc_pkg'))..createSync();
        Directory(p.join(incPkg.path, 'native')).createSync();
        File(p.join(project.path, 'native', 'widget.cpp'))
          ..createSync(recursive: true)
          ..writeAsStringSync('extern "C" int w() { return 1; }\n');
        File(p.join(project.path, 'native', 'plug.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int plug() { return 2; }\n');
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: cpp_demo
dartbrew:
  native:
    sources:
      - native/widget.cpp
    include_packages:
      - inc_pkg
    shared_libraries:
      libplug.so:
        sources:
          - native/plug.c
''');
        writeFreshPackageManifests(
          project.path,
          packageName: 'cpp_demo',
          extraPackages: {'inc_pkg': incPkg.path},
        );
        final entry = File(p.join(project.path, 'main.dart'))
          ..writeAsStringSync('void main() {}');
        final work = Directory(p.join(owner.path, 'work'))..createSync();
        final seen = <(String, List<String>)>[];

        final build = await buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.jit,
            fixture: 'cpp_demo',
            work: work,
            application: File(p.join(owner.path, 'cpp_demo.3dsx')),
            environment: fake.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) => startNativeStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                  onCall: (tool, a) => seen.add((tool, a)),
                ),
          ),
        );
        expect(
          seen.any(
            (c) =>
                c.$1 == 'g++' &&
                c.$2.contains('-I${p.join(incPkg.path, 'native')}'),
          ),
          isTrue,
        );
        expect(
          seen.any((c) => c.$1 == 'gcc' && c.$2.contains('-fPIC')),
          isTrue,
        );
        expect(build.sharedLibraries.single.fileName, 'libplug.so');
        expect(build.romfsSha256, isNotNull);

        final packageDir = Directory(p.join(owner.path, 'pkg'))..createSync();
        packageCtrApplication(sdk, build, packageDir);
        expect(
          File(p.join(packageDir.path, 'lib', 'libplug.so')).existsSync(),
          isTrue,
        );
        final sd3ds = Directory(
          p.join(packageDir.path, 'SDROOT', '3ds'),
        ).listSync().whereType<Directory>().single;
        expect(
          File(p.join(sd3ds.path, 'lib', 'libplug.so')).existsSync(),
          isTrue,
        );

        // resolvePackageIncludeDirs rejects missing package & missing native/.
        final pkgCfg = File(
          p.join(project.path, '.dart_tool', 'package_config.json'),
        );
        expect(
          () => resolvePackageIncludeDirs(['no_such_pkg'], pkgCfg),
          throwsFormatException,
        );
        Directory(p.join(incPkg.path, 'native')).deleteSync();
        expect(
          () => resolvePackageIncludeDirs(['inc_pkg'], pkgCfg),
          throwsFormatException,
        );
      },
    );

    test(
      'compileProjectNativeSources topologically links depends_on chains with '
      'soname, --allow-shlib-undefined, --no-as-needed, and rejects missing '
      'deps',
      () async {
        final fake = ctrBuildSdk();
        final sdk = await NativeSdk.load(fake.root.path);
        final devkitPro = await DevkitPro.discover(
          environment: fake.environment,
          start: startBuildStub,
        );
        final toolchain = CtrToolchainConfig(
          devkitPro: devkitPro,
          cflags: const ['-marm', '-march=armv6k'],
          libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
        );
        final work = testFolder('ctr-native-topo-');
        final srcA = File(p.join(work.path, 'a.c'))
          ..writeAsStringSync('int a(void) { return 1; }\n');
        final srcB = File(p.join(work.path, 'b.c'))
          ..writeAsStringSync('int b(void) { return 2; }\n');
        final srcBase = File(p.join(work.path, 'base.c'))
          ..writeAsStringSync('int base(void) { return 3; }\n');
        final hookSo = File(p.join(work.path, 'libhook.so.1'))
          ..writeAsStringSync('hook');

        final linkCalls = <List<String>>[];
        final run = SdkStageRunner(
          sdk,
          work,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                if (args.contains('-c')) {
                  if (args.contains('-MF')) {
                    final mf = args[args.indexOf('-MF') + 1];
                    final obj = args[args.indexOf('-o') + 1];
                    final src = args[args.indexOf('-c') + 1];
                    File(mf).writeAsStringSync('$obj: $src\n');
                  }
                  File(args[args.indexOf('-o') + 1]).writeAsStringSync('obj');
                } else if (args.contains('-o')) {
                  linkCalls.add(args);
                  File(args[args.indexOf('-o') + 1]).writeAsStringSync('so');
                }
                return _FakeProcess();
              },
        );

        Future<String> okTool(String tool, List<String> args) async {
          if (tool == 'readelf' && args.first == '-h') {
            return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                '  Type: DYN\n  Machine: ARM\n'
                '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
          }
          if (tool == 'readelf' && args.first == '-dW') return '';
          if (tool == 'readelf' && args.first == '-A') {
            return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
          }
          return ' 0: e12fff1e bx lr\n';
        }

        // Declared in reverse dependency order: liba -> libb -> libbase.so.1.
        final compiled = await compileProjectNativeSources(
          config: CtrNativeConfig(
            sharedLibraries: [
              SharedLibrarySpec(
                fileName: 'liba.so',
                sources: [srcA.path],
                dependsOn: const ['libb.so', 'libhook.so.1'],
              ),
              SharedLibrarySpec(
                fileName: 'libb.so',
                sources: [srcB.path],
                dependsOn: const ['libbase.so.1'],
              ),
              SharedLibrarySpec(
                fileName: 'libbase.so.1',
                sources: [srcBase.path],
              ),
            ],
          ),
          toolchain: toolchain,
          work: work,
          run: run,
          runToolOutput: okTool,
          extraSharedLibraries: [
            StagedSharedLibrary(
              fileName: 'libhook.so.1',
              file: hookSo,
              sha256Hex: '',
            ),
          ],
        );

        expect(compiled.sharedLibraries.map((s) => s.fileName).toList(), [
          'libbase.so.1',
          'libb.so',
          'liba.so',
        ]);
        expect(linkCalls, hasLength(3));

        expect(linkCalls[0], contains('-Wl,-soname,libbase.so.1'));
        expect(linkCalls[0], isNot(contains('-Wl,--no-as-needed')));

        final outDirPath = p.join(work.path, 'project-native');
        final depsDirPath = p.join(outDirPath, 'deps');
        expect(File(p.join(depsDirPath, 'libhook.so.1')).existsSync(), isTrue);

        expect(linkCalls[1], contains('-Wl,-soname,libb.so'));
        expect(
          linkCalls[1],
          containsAllInOrder([
            '-L$outDirPath',
            '-Xlinker',
            '-rpath-link',
            '-Xlinker',
            outDirPath,
            '-L$depsDirPath',
            '-Xlinker',
            '-rpath-link',
            '-Xlinker',
            depsDirPath,
            '-Wl,--allow-shlib-undefined',
            '-Wl,--no-as-needed',
            '-l:libbase.so.1',
          ]),
        );
        expect(
          linkCalls[1].any((a) => a.endsWith('.so.1') && !a.startsWith('-l:')),
          isFalse,
        );

        expect(linkCalls[2], contains('-Wl,-soname,liba.so'));
        expect(
          linkCalls[2],
          containsAllInOrder([
            '-L$outDirPath',
            '-Xlinker',
            '-rpath-link',
            '-Xlinker',
            outDirPath,
            '-L$depsDirPath',
            '-Xlinker',
            '-rpath-link',
            '-Xlinker',
            depsDirPath,
            '-Wl,--allow-shlib-undefined',
            '-Wl,--no-as-needed',
            '-l:libb.so',
            '-l:libhook.so.1',
          ]),
        );
        expect(linkCalls[2], isNot(contains(hookSo.path)));

        // Banned host name in extraSharedLibraries fails loudly.
        final bannedSo = File(p.join(work.path, 'libc.so.6'))
          ..writeAsStringSync('bad');
        await expectLater(
          compileProjectNativeSources(
            config: CtrNativeConfig(
              sharedLibraries: [
                SharedLibrarySpec(fileName: 'liba.so', sources: [srcA.path]),
              ],
            ),
            toolchain: toolchain,
            work: testFolder('ctr-native-banned-extra-'),
            run: run,
            runToolOutput: okTool,
            extraSharedLibraries: [
              StagedSharedLibrary(
                fileName: 'libc.so.6',
                file: bannedSo,
                sha256Hex: '',
              ),
            ],
          ),
          throwsFormatException,
        );

        // Symlinked extraSharedLibrary rejected (skip if OS forbids symlinks).
        final symExtraPath = p.join(work.path, 'libsymextra.so');
        var extraSymCreated = false;
        try {
          Link(symExtraPath).createSync(hookSo.path);
          extraSymCreated = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        }
        if (extraSymCreated) {
          await expectLater(
            compileProjectNativeSources(
              config: CtrNativeConfig(
                sharedLibraries: [
                  SharedLibrarySpec(fileName: 'liba.so', sources: [srcA.path]),
                ],
              ),
              toolchain: toolchain,
              work: testFolder('ctr-native-sym-extra-'),
              run: run,
              runToolOutput: okTool,
              extraSharedLibraries: [
                StagedSharedLibrary(
                  fileName: 'libsymextra.so',
                  file: File(symExtraPath),
                  sha256Hex: '',
                ),
              ],
            ),
            throwsFormatException,
          );
        }

        // Missing depends_on fails loudly.
        await expectLater(
          compileProjectNativeSources(
            config: CtrNativeConfig(
              sharedLibraries: [
                SharedLibrarySpec(
                  fileName: 'liba.so',
                  sources: [srcA.path],
                  dependsOn: const ['libmissing.so'],
                ),
              ],
            ),
            toolchain: toolchain,
            work: testFolder('ctr-native-missing-dep-'),
            run: run,
            runToolOutput: okTool,
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('libmissing.so'),
            ),
          ),
        );
      },
    );

    test(
      'missing native depfile fails closed and oversized .so is rejected',
      () async {
        final fake = ctrBuildSdk();
        final sdk = await NativeSdk.load(fake.root.path);
        final owner = testFolder('ctr-native-failclosed-');
        final project = Directory(p.join(owner.path, 'project'))..createSync();
        File(p.join(project.path, 'native', 'a.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int a() { return 1; }\n');
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: nodep_demo
dartbrew:
  native:
    sources:
      - native/a.c
''');
        writeFreshPackageManifests(project.path, packageName: 'nodep_demo');
        final entry = File(p.join(project.path, 'main.dart'))
          ..writeAsStringSync('void main() {}');
        final work = Directory(p.join(owner.path, 'work'))..createSync();

        final built = await buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.jit,
            fixture: 'nodep_demo',
            work: work,
            application: File(p.join(owner.path, 'nodep_demo.3dsx')),
            environment: fake.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) => startNativeStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                  emitNativeDepfile: false,
                ),
          ),
        );
        expect(built.trackedInputs, isNull);

        // Oversized project shared library is rejected.
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: nodep_demo
dartbrew:
  native:
    shared_libraries:
      libhuge.so:
        sources:
          - native/a.c
''');
        final work2 = Directory(p.join(owner.path, 'work2'))..createSync();
        await expectLater(
          buildCtrApplication(
            CtrBuildRequest(
              sdk: sdk,
              project: project.path,
              entry: entry.path,
              mode: BuildMode.jit,
              fixture: 'nodep_demo',
              work: work2,
              application: File(p.join(owner.path, 'huge.3dsx')),
              environment: fake.environment,
              start:
                  (
                    exe,
                    args, {
                    workingDirectory,
                    environment,
                    mode = ProcessStartMode.normal,
                  }) => startNativeStub(
                    exe,
                    args,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    mode: mode,
                    sharedLibSizeBytes: ctrMaxSharedObjectBytes + 1,
                  ),
            ),
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'buildCtrApplication runs all 5 hook linkModeType branches, emits '
      'native_assets.yaml, passes --native-assets and --start-group/--end-group',
      () async {
        final fake = ctrBuildSdk(includeCcWrapper: true);
        final sdk = await NativeSdk.load(fake.root.path);
        final owner = testFolder('ctr-hooks-all-modes-');
        final project = Directory(p.join(owner.path, 'project'))..createSync();
        final pkgDir = Directory(p.join(owner.path, 'all_modes_pkg'))
          ..createSync();
        File(p.join(pkgDir.path, 'hook', 'build.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('// stub hook\n');
        File(
          p.join(project.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: hooks_all\n');
        writeFreshPackageManifests(
          project.path,
          packageName: 'hooks_all',
          extraPackages: {'all_modes_pkg': pkgDir.path},
        );
        final entry = File(p.join(project.path, 'main.dart'))
          ..writeAsStringSync('void main() {}');
        final work = Directory(p.join(owner.path, 'work'))..createSync();
        List<String>? ldArgs;

        final build = await buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.jit,
            fixture: 'hooks_all',
            work: work,
            application: File(p.join(owner.path, 'hooks_all.3dsx')),
            environment: fake.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) => startNativeStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                  onCall: (tool, a) {
                    if (tool == 'ld') ldArgs = a;
                  },
                  onHook: (outFile, _) {
                    final outDir = p.dirname(outFile);
                    final staticLib = File(p.join(outDir, 'libstatic.a'))
                      ..writeAsStringSync('static archive');
                    final dynLib = File(p.join(outDir, 'libbundle.so'))
                      ..writeAsStringSync('shared object');
                    File(outFile).writeAsStringSync(
                      jsonEncode({
                        'assets': [
                          {
                            'type': 'code_assets/code',
                            'encoding': {
                              'id': 'package:all_modes_pkg/s.dart',
                              'file': staticLib.path,
                              'link_mode': {'type': 'static'},
                            },
                          },
                          {
                            'type': 'code_assets/code',
                            'encoding': {
                              'id': 'package:all_modes_pkg/b.dart',
                              'file': dynLib.path,
                              'link_mode': {'type': 'dynamic_loading_bundle'},
                            },
                          },
                          {
                            'type': 'code_assets/code',
                            'encoding': {
                              'id': 'package:all_modes_pkg/p.dart',
                              'link_mode': {'type': 'dynamic_loading_process'},
                            },
                          },
                          {
                            'type': 'code_assets/code',
                            'encoding': {
                              'id': 'package:all_modes_pkg/e.dart',
                              'link_mode': {
                                'type': 'dynamic_loading_executable',
                              },
                            },
                          },
                          {
                            'type': 'code_assets/code',
                            'encoding': {
                              'id': 'package:all_modes_pkg/sys.dart',
                              'link_mode': {
                                'type': 'dynamic_loading_system',
                                'uri': 'libsystem.so',
                              },
                            },
                          },
                        ],
                      }),
                    );
                  },
                ),
          ),
        );
        expect(build.sharedLibraries.single.fileName, 'libbundle.so');
        final nativeAssetsFile = File(
          p.join(work.path, 'hooks', 'native_assets.yaml'),
        );
        expect(nativeAssetsFile.existsSync(), isTrue);
        final kernelArgs = fake.calls('kernel').single;
        expect(
          kernelArgs,
          contains('--native-assets=${nativeAssetsFile.path}'),
        );
        final decoded =
            jsonDecode(nativeAssetsFile.readAsStringSync())
                as Map<String, Object?>;
        final ctrArm =
            (decoded['native-assets']! as Map<String, Object?>)['ctr_arm']!
                as Map<String, Object?>;
        expect(ctrArm['package:all_modes_pkg/s.dart'], ['process']);
        expect(ctrArm['package:all_modes_pkg/b.dart'], [
          'relative',
          'libbundle.so',
        ]);
        expect(ctrArm['package:all_modes_pkg/p.dart'], ['process']);
        expect(ctrArm['package:all_modes_pkg/e.dart'], ['executable']);
        expect(ctrArm['package:all_modes_pkg/sys.dart'], [
          'system',
          'libsystem.so',
        ]);
        expect(ldArgs, isNotNull);
        final startGroup = ldArgs!.indexOf('--start-group');
        final endGroup = ldArgs!.indexOf('--end-group');
        expect(startGroup, greaterThan(-1));
        expect(endGroup, greaterThan(startGroup));
        expect(
          ldArgs!.sublist(startGroup + 1, endGroup).single,
          endsWith('libstatic.a'),
        );
      },
    );

    test('buildCtrApplication validates merged project + hook DT_NEEDED '
        'closures, subtracts companion symbols, and rejects missing deps and '
        'cross-boundary cycles', () async {
      final fake = ctrBuildSdk(includeCcWrapper: true);
      final sdk = await NativeSdk.load(fake.root.path);

      Future<CtrBuild> runMergedCase({
        required Map<String, List<String>> readelfNeeded,
        required Map<String, String> nmDynamicDefined,
        required Map<String, String> nmDynamicUndefined,
        String runtimeDefined = '',
        List<String> projectDependsOn = const ['libhook.so'],
      }) async {
        final owner = testFolder('ctr-merged-closure-');
        final project = Directory(p.join(owner.path, 'project'))..createSync();
        final pkgDir = Directory(p.join(owner.path, 'hook_pkg'))..createSync();
        File(p.join(pkgDir.path, 'hook', 'build.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('// stub hook\n');
        File(p.join(project.path, 'native', 'proj.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int proj(void) { return 1; }\n');
        final depLines = projectDependsOn.isEmpty
            ? ''
            : '        depends_on:\n${projectDependsOn.map((d) => '          - $d').join('\n')}\n';
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: merged_demo
dartbrew:
  native:
    shared_libraries:
      libproj.so:
        sources:
          - native/proj.c
$depLines''');
        writeFreshPackageManifests(
          project.path,
          packageName: 'merged_demo',
          extraPackages: {'hook_pkg': pkgDir.path},
        );
        final entry = File(p.join(project.path, 'main.dart'))
          ..writeAsStringSync('void main() {}');
        final work = Directory(p.join(owner.path, 'work'))..createSync();
        return buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.jit,
            fixture: 'merged_demo',
            work: work,
            application: File(p.join(owner.path, 'merged_demo.3dsx')),
            environment: fake.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  final tool = p
                      .basenameWithoutExtension(exe)
                      .replaceFirst('arm-none-eabi-', '');
                  if (tool == 'readelf' && args.first == '-dW') {
                    final base = p.basename(args.last);
                    final entries = readelfNeeded[base] ?? const [];
                    final out = [
                      for (final d in entries)
                        ' 0x00000001 (NEEDED) Shared library: [$d]',
                    ].join('\n');
                    return _QueryResultProcess(out);
                  }
                  if (tool == 'nm' && args.contains('-D')) {
                    final base = p.basename(args.last);
                    if (args.contains('-u')) {
                      return _QueryResultProcess(
                        nmDynamicUndefined[base] ?? '',
                      );
                    }
                    if (args.contains('--defined-only')) {
                      return _QueryResultProcess(nmDynamicDefined[base] ?? '');
                    }
                  }
                  if (tool == 'nm' &&
                      args.contains('--defined-only') &&
                      args.last.endsWith('runtime.a')) {
                    return _QueryResultProcess(runtimeDefined);
                  }
                  return startNativeStub(
                    exe,
                    args,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    mode: mode,
                    onHook: (outFile, _) {
                      final outDir = p.dirname(outFile);
                      final hookSo = File(p.join(outDir, 'libhook.so'))
                        ..writeAsStringSync('hook so');
                      File(outFile).writeAsStringSync(
                        jsonEncode({
                          'assets': [
                            {
                              'type': 'code_assets/code',
                              'encoding': {
                                'id': 'package:hook_pkg/h.dart',
                                'file': hookSo.path,
                                'link_mode': {'type': 'dynamic_loading_bundle'},
                              },
                            },
                          ],
                        }),
                      );
                    },
                  );
                },
          ),
        );
      }

      // (a) Merged project + hook chain succeeds and subtracts companion symbols.
      final built = await runMergedCase(
        readelfNeeded: const {
          'libproj.so': ['libhook.so'],
          'libhook.so': [],
        },
        nmDynamicDefined: const {
          'libhook.so': 'hook_helper@@VER_1 T 00000000 00000004\n',
        },
        nmDynamicUndefined: const {
          'libproj.so':
              '         U hook_helper@VER_1\n'
              '         U app_crt_sym\n',
        },
        runtimeDefined:
            'hook_helper T 00000000 00000004\n'
            'app_crt_sym T 00000000 00000004\n',
      );
      expect(built.sharedLibraries.map((s) => s.fileName).toList(), [
        'libhook.so',
        'libproj.so',
      ]);
      final exportsAsm = File(
        p.join(built.application.parent.path, 'work', 'exports.S'),
      ).readAsStringSync();
      expect(exportsAsm, contains('app_crt_sym'));
      expect(exportsAsm, isNot(contains('hook_helper')));

      // (b) Missing companion DT_NEEDED fails buildCtrApplication.
      await expectLater(
        runMergedCase(
          readelfNeeded: const {
            'libproj.so': ['libhook.so', 'libgone.so'],
            'libhook.so': [],
          },
          nmDynamicDefined: const {},
          nmDynamicUndefined: const {},
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('libgone.so'),
          ),
        ),
      );

      // (c) Cross-boundary project <-> hook cycle fails buildCtrApplication.
      await expectLater(
        runMergedCase(
          readelfNeeded: const {
            'libproj.so': ['libhook.so'],
            'libhook.so': ['libproj.so'],
          },
          nmDynamicDefined: const {},
          nmDynamicUndefined: const {},
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Cyclic DT_NEEDED'),
          ),
        ),
      );
    });

    test(
      'hooks reject duplicate/oversized .so, missing ctr-cc-wrapper (exit 78), '
      'wrap sourceBuildHint, and refuse symlinked hook/ and hook/build.dart',
      () async {
        final noWrapperFake = ctrBuildSdk(includeCcWrapper: false);
        final noWrapperSdk = await NativeSdk.load(noWrapperFake.root.path);
        final devkitPro = await DevkitPro.discover(
          environment: noWrapperFake.environment,
          start: startBuildStub,
        );
        final toolchain = CtrToolchainConfig(
          devkitPro: devkitPro,
          cflags: const ['-marm', '-march=armv6k'],
          libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
        );
        final temp = testFolder('ctr-hooks-errors-');
        final pkgDir = Directory(p.join(temp.path, 'sqlite3'))..createSync();
        File(p.join(pkgDir.path, 'hook', 'build.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('// hook\n');
        final pkgCfg =
            File(p.join(temp.path, '.dart_tool', 'package_config.json'))
              ..createSync(recursive: true)
              ..writeAsStringSync(
                jsonEncode({
                  'configVersion': 2,
                  'packages': [
                    {'name': 'sqlite3', 'rootUri': pkgDir.uri.toString()},
                  ],
                }),
              );

        // Missing ctr-cc-wrapper throws exit 78.
        final workNoWrap = Directory(p.join(temp.path, 'w-nowrap'))
          ..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workNoWrap,
            run: SdkStageRunner(
              noWrapperSdk,
              workNoWrap,
              start: startBuildStub,
            ),
            runToolOutput: (_, _) async => '',
          ),
          throwsA(
            isA<DartbrewException>().having((e) => e.exitCode, 'exit', 78),
          ),
        );

        final wrapperBin = File(p.join(temp.path, 'ctr-cc-wrapper'))
          ..writeAsStringSync('stub');
        Future<String> okReadelf(String tool, List<String> args) async {
          if (tool == 'readelf' && args.first == '-h') {
            return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n  Type: DYN\n  Machine: ARM\n  Flags: hard-float ABI\n';
          }
          if (tool == 'readelf' && args.first == '-A') {
            return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
          }
          return ' 0: e12fff1e bx lr\n';
        }

        SdkStageRunner hookRunner(
          Directory work,
          void Function(File outFile) writeOut,
        ) => SdkStageRunner(
          noWrapperSdk,
          work,
          start:
              (
                _,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                final cfg = args
                    .firstWhere((a) => a.startsWith('--config='))
                    .substring('--config='.length);
                final outFile = File(
                  (jsonDecode(File(cfg).readAsStringSync())
                          as Map<String, Object?>)['out_file']!
                      as String,
                );
                writeOut(outFile);
                return _FakeProcess();
              },
        );

        // Duplicate .so across hook assets.
        final workDup = Directory(p.join(temp.path, 'w-dup'))..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workDup,
            compilerWrapperExecutable: wrapperBin,
            run: hookRunner(workDup, (outFile) {
              final so = File(p.join(outFile.parent.path, 'libdup.so'))
                ..writeAsStringSync('so');
              final entry = {
                'type': 'code_assets/code',
                'encoding': {
                  'id': 'package:sqlite3/a.dart',
                  'file': so.path,
                  'link_mode': {'type': 'dynamic_loading_bundle'},
                },
              };
              outFile.writeAsStringSync(
                jsonEncode({
                  'assets': [entry, entry],
                }),
              );
            }),
            runToolOutput: okReadelf,
          ),
          throwsFormatException,
        );

        // Banned host .so filename rejected by hooks.
        final workBanned = Directory(p.join(temp.path, 'w-banned'))
          ..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workBanned,
            compilerWrapperExecutable: wrapperBin,
            run: hookRunner(workBanned, (outFile) {
              final so = File(p.join(outFile.parent.path, 'libc.so.6'))
                ..writeAsStringSync('bad');
              outFile.writeAsStringSync(
                jsonEncode({
                  'assets': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:sqlite3/banned.dart',
                        'file': so.path,
                        'link_mode': {'type': 'dynamic_loading_bundle'},
                      },
                    },
                  ],
                }),
              );
            }),
            runToolOutput: okReadelf,
          ),
          throwsFormatException,
        );

        // Oversized hook .so (> ctrMaxSharedObjectBytes).
        final workBig = Directory(p.join(temp.path, 'w-big'))..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workBig,
            compilerWrapperExecutable: wrapperBin,
            run: hookRunner(workBig, (outFile) {
              final so = File(p.join(outFile.parent.path, 'libbig.so'));
              final raf = so.openSync(mode: FileMode.write);
              try {
                raf.truncateSync(ctrMaxSharedObjectBytes + 1);
              } finally {
                raf.closeSync();
              }
              outFile.writeAsStringSync(
                jsonEncode({
                  'assets': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:sqlite3/big.dart',
                        'file': so.path,
                        'link_mode': {'type': 'dynamic_loading_bundle'},
                      },
                    },
                  ],
                }),
              );
            }),
            runToolOutput: okReadelf,
          ),
          throwsFormatException,
        );

        // _auditHookBinary wraps sqlite3 sourceBuildHint.
        final workHint = Directory(p.join(temp.path, 'w-hint'))..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workHint,
            compilerWrapperExecutable: wrapperBin,
            run: hookRunner(workHint, (outFile) {
              final lib = File(p.join(outFile.parent.path, 'libsqlite3.a'))
                ..writeAsStringSync('bad');
              outFile.writeAsStringSync(
                jsonEncode({
                  'assets': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:sqlite3/sqlite3.dart',
                        'file': lib.path,
                        'link_mode': {'type': 'static'},
                      },
                    },
                  ],
                }),
              );
            }),
            runToolOutput: (tool, args) async =>
                'ELF Header:\n  Class: ELF64\n  Data: little endian\n  Machine: Advanced Micro Devices X86-64\n',
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('hooks.user_defines.sqlite3.source: source'),
            ),
          ),
        );

        // Symlinked/junctioned hook/ and symlinked hook/build.dart refusal.
        final symTargetDir = Directory(p.join(temp.path, 'sym-hook-target'))
          ..createSync();
        final symTargetFile = File(p.join(symTargetDir.path, 'build.dart'))
          ..writeAsStringSync('// sym\n');
        final symPkg = Directory(p.join(temp.path, 'sym_pkg'))..createSync();
        final symHookPath = p.join(symPkg.path, 'hook');
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            symHookPath,
            symTargetDir.path,
          ]);
          expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
        } else {
          Link(symHookPath).createSync(symTargetDir.path);
        }
        addTearDown(() {
          if (FileSystemEntity.typeSync(symHookPath, followLinks: false) ==
              FileSystemEntityType.link) {
            Link(symHookPath).deleteSync();
          }
        });
        final symCfg =
            File(p.join(temp.path, '.dart_tool', 'sym_package_config.json'))
              ..writeAsStringSync(
                jsonEncode({
                  'configVersion': 2,
                  'packages': [
                    {'name': 'sym_pkg', 'rootUri': symPkg.uri.toString()},
                  ],
                }),
              );
        final workSymDir = Directory(p.join(temp.path, 'w-symdir'))
          ..createSync();
        await expectLater(
          runCtrBuildHooks(
            sdk: noWrapperSdk,
            toolchain: toolchain,
            packageConfig: symCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: workSymDir,
            compilerWrapperExecutable: wrapperBin,
            run: hookRunner(workSymDir, (_) {}),
            runToolOutput: okReadelf,
          ),
          throwsFormatException,
        );

        Link(symHookPath).deleteSync();
        Directory(symHookPath).createSync();
        final symBuildFile = p.join(symHookPath, 'build.dart');
        var fileLinkCreated = false;
        try {
          Link(symBuildFile).createSync(symTargetFile.path);
          fileLinkCreated = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
          // File symlinks may require elevation on Windows.
        }
        if (fileLinkCreated) {
          final workSymFile = Directory(p.join(temp.path, 'w-symfile'))
            ..createSync();
          await expectLater(
            runCtrBuildHooks(
              sdk: noWrapperSdk,
              toolchain: toolchain,
              packageConfig: symCfg,
              projectRoot: temp,
              nativeConfig: const CtrNativeConfig(),
              work: workSymFile,
              compilerWrapperExecutable: wrapperBin,
              run: hookRunner(workSymFile, (_) {}),
              runToolOutput: okReadelf,
            ),
            throwsFormatException,
          );
        }
      },
    );

    test('buildCtrApplication rejects RomFS lib/<name>.so collision, debug.so '
        'collision, and empty debug.so', () async {
      final fake = ctrBuildSdk();
      final sdk = await NativeSdk.load(fake.root.path);
      final owner = testFolder('ctr-romfs-collisions-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(p.join(project.path, 'native', 'p.c'))
        ..createSync(recursive: true)
        ..writeAsStringSync('int p() { return 1; }\n');
      File(p.join(project.path, 'lib', 'libclash.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('user asset');
      File(p.join(project.path, 'debug.so')).writeAsStringSync('user debug');
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');

      // 1. lib/libclash.so collision with declared asset.
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: clash_demo
dartbrew:
  assets:
    - lib/
  native:
    shared_libraries:
      libclash.so:
        sources:
          - native/p.c
''');
      await expectLater(
        buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.jit,
            fixture: 'clash_demo',
            work: Directory(p.join(owner.path, 'w1'))..createSync(),
            application: File(p.join(owner.path, 'clash1.3dsx')),
            environment: fake.environment,
            start: startNativeStub,
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('lib/libclash.so'),
          ),
        ),
      );

      // 2. debug.so collision with declared asset.
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: clash_demo
dartbrew:
  assets:
    - debug.so
''');
      await expectLater(
        buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.aot,
            fixture: 'clash_demo',
            work: Directory(p.join(owner.path, 'w2'))..createSync(),
            application: File(p.join(owner.path, 'clash2.3dsx')),
            buildOptions: const BuildOptions(vmOptions: [ctrDebugInfoOption]),
            environment: fake.environment,
            start: startNativeStub,
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('debug.so collides'),
          ),
        ),
      );

      // 3. Empty debug.so rejected.
      File(
        p.join(project.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: clash_demo\n');
      await expectLater(
        buildCtrApplication(
          CtrBuildRequest(
            sdk: sdk,
            project: project.path,
            entry: entry.path,
            mode: BuildMode.aot,
            fixture: 'clash_demo',
            work: Directory(p.join(owner.path, 'w3'))..createSync(),
            application: File(p.join(owner.path, 'clash3.3dsx')),
            buildOptions: const BuildOptions(vmOptions: [ctrDebugInfoOption]),
            environment: fake.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) => startNativeStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                  debugSoBytes: const [],
                ),
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('no debugging information'),
          ),
        ),
      );
    });
  });
}

final class _StaticExitProcess implements Process {
  @override
  final Future<int> exitCode;
  _StaticExitProcess(int code) : exitCode = Future.value(code);
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  int get pid => 1;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

final class _QueryResultProcess implements Process {
  final String output;
  _QueryResultProcess(this.output);
  @override
  Future<int> get exitCode async => 0;
  @override
  Stream<List<int>> get stdout =>
      output.isEmpty ? const Stream.empty() : Stream.value(utf8.encode(output));
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  int get pid => 1;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}
