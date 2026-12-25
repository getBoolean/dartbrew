import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/ffigen.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/sdk/devkitpro.dart';
import 'package:dartbrew/src/sdk/package_config.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/elf_audit.dart';
import 'package:dartbrew/src/targets/ctr/hook_defaults.dart';
import 'package:dartbrew/src/targets/ctr/hooks.dart';
import 'package:dartbrew/src/targets/ctr/link_template.dart';
import 'package:dartbrew/src/targets/ctr/native_config.dart';
import 'package:dartbrew/src/targets/ctr/symbol_table.dart';
import 'package:dartbrew/src/targets/ctr/toolchain_config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/fake_sdk.dart';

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
    setUp(() => temp = Directory.systemTemp.createTempSync('ctr-native-cfg-'));
    tearDown(() => temp.deleteSync(recursive: true));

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

        File(p.join(temp.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
dartbrew:
  native:
    shared_libraries:
      "../evil.so":
        - src/a.c
''');
        expect(() => readCtrNativeConfig(temp.path), throwsFormatException);
      },
    );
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
  });

  group('elf_audit', () {
    test(
      'parses nm defined/undefined symbols ignoring ARM mapping symbols',
      () {
        const defined = '''
\$a.0 t 00000000
\$d t 00000004
add T 00000000 00000008
my_var D 00000010 00000004
ext_fn U
''';
        expect(parseDefinedElfSymbols(defined), {'add', 'my_var'});
        const undef = '''
         U host_log
         U __aeabi_idiv
         w weak_sym
''';
        expect(parseUndefinedElfSymbols(undef), {
          'host_log',
          '__aeabi_idiv',
          'weak_sym',
        });
      },
    );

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

    test('rejects any DT_NEEDED shared library dependency', () async {
      for (final dep in ['libc.so.6', 'libz.so.1']) {
        await expectLater(
          auditCtrElf(
            '/tmp/libbad.so',
            isSharedLibrary: true,
            run: (tool, args) async {
              if (tool == 'readelf' && args.first == '-h') {
                return 'ELF Header:\n  Class: ELF32\n  Data: 2s complement, little endian\n'
                    '  Type: DYN (Shared object file)\n  Machine: ARM\n'
                    '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n';
              }
              if (tool == 'readelf' && args.first == '-d') {
                return ' 0x00000001 (NEEDED) Shared library: [$dep]\n';
              }
              return '';
            },
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains(dep),
            ),
          ),
        );
      }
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
              if (tool == 'readelf' && args.first == '-d') return '';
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
          final project = Directory.systemTemp.createTempSync('ctr-ffigen-');
          addTearDown(() => project.deleteSync(recursive: true));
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
          expect(
            await runner.run([
              'ffigen',
              '--sdk',
              fake.root.path,
              '--project-directory',
              project.path,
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
        final temp = Directory.systemTemp.createTempSync('ctr-pkgcfg-');
        addTearDown(() => temp.deleteSync(recursive: true));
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
      final temp = Directory.systemTemp.createTempSync('ctr-hooks-sec-');
      addTearDown(() => temp.deleteSync(recursive: true));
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
}
