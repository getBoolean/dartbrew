import 'dart:io';

import 'package:dartbrew/src/targets/ctr/soft_math.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/test_folder.dart';

const _cflags = [
  '-marm',
  '-march=armv6k',
  '-mtune=mpcore',
  '-mfpu=vfp',
  '-mfloat-abi=hard',
  '-mtp=soft',
];

const _expectedExports = <String>[
  'CtrLibmPow',
  'CtrLibmAtan2',
  'CtrLibmSin',
  'CtrLibmCos',
  'CtrLibmTan',
  'CtrLibmAsin',
  'CtrLibmAcos',
  'CtrLibmAtan',
  'CtrLibmExp',
  'CtrLibmLog',
  'CtrLibmFloor',
  'CtrLibmCeil',
  'CtrLibmTrunc',
  'CtrLibmRound',
];

const _validLibmSymbols =
    '__ieee754_pow T 00000000\n'
    'sin T 00000010\n'
    '__ieee754_log T 00000020\n';

const _validElfHeader =
    'ELF Header:\n'
    '  Class: ELF32\n'
    '  Data: 2s complement, little endian\n'
    '  Machine: ARM\n';

const _validElfAttrs =
    'Attribute Section: aeabi\n'
    '  Tag_CPU_arch: v6K\n'
    '  Tag_FP_arch: VFPv2\n'
    '  Tag_ABI_VFP_args: VFP registers\n';

const _validDisassembly =
    '   0: e12fff1e \tbx\tlr\n'
    '   4: ee100a10 \tvmov\tr0, s0\n';

String _posixDefined(Iterable<String> names) =>
    names.map((n) => '$n T 00000000').join('\n');

void main() {
  late Directory work;
  late File source;

  setUp(() {
    work = testFolder('dartbrew soft math ');
    source = File(p.join(work.path, 'bridge.cc'))..createSync();
  });

  File createLibm([String contents = 'fake libm archive']) =>
      File(p.join(work.path, 'libm.a'))..writeAsStringSync(contents);

  Future<String> stubRun(
    String exe,
    List<String> args, {
    required File libm,
    String libmSymbols = _validLibmSymbols,
    String exports = '',
    String imports = '         U __errno\n',
    String header = _validElfHeader,
    String attrs = _validElfAttrs,
    String disassembly = _validDisassembly,
    void Function(String exe, List<String> args)? onCall,
  }) async {
    onCall?.call(exe, args);
    if (exe == 'g++' && args.contains('-print-file-name=libm.a')) {
      return '${libm.path}\n';
    }
    if (exe == 'nm' && args.contains('--defined-only')) {
      return args.last == libm.path ? libmSymbols : exports;
    }
    if (exe == 'nm' && args.contains('-u')) {
      return imports;
    }
    if (exe == 'objcopy' && args.contains('-D')) {
      File(args.last).writeAsStringSync('private archive');
      return '';
    }
    if (exe == 'g++' && args.contains('-c')) {
      File(args[args.indexOf('-o') + 1]).writeAsStringSync('bridge object');
      return '';
    }
    if (exe == 'ld' && args.contains('-r')) {
      File(args[args.indexOf('-o') + 1]).writeAsStringSync('combined object');
      return '';
    }
    if (exe == 'objcopy' &&
        args.any((a) => a.startsWith('--localize-symbols='))) {
      File(args.last).writeAsStringSync('component object');
      return '';
    }
    if (exe == 'readelf' && args.first == '-h') return header;
    if (exe == 'readelf' && args.first == '-A') return attrs;
    if (exe == 'objdump' && args.first == '-d') return disassembly;
    throw StateError('Unexpected tool invocation: $exe $args');
  }

  test(
    'names the missing soft-float library and leaves no build output',
    () async {
      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (_, _) async => 'libm.a\n',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('libm.a'),
          ),
        ),
      );
      expect(work.listSync().map((f) => p.basename(f.path)), ['bridge.cc']);
    },
  );

  test(
    'validates hard-float cflags before invoking any toolchain binary',
    () async {
      for (final badFlags in [
        ['-marm', '-march=armv6k', '-mfloat-abi=soft'],
        ['-marm', '-march=armv7-a', '-mfloat-abi=hard'],
        ['-mthumb', '-march=armv6k', '-mfloat-abi=hard'],
      ]) {
        await expectLater(
          buildSoftMath(
            tool: (name) => name,
            cflags: badFlags,
            source: source,
            output: work,
            run: (exe, _) async => fail('Should not invoke $exe'),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('hard-float profile'),
            ),
          ),
        );
      }
      expect(work.listSync().map((f) => p.basename(f.path)), ['bridge.cc']);
    },
  );

  test('publishes soft-math.o when all audits and digests pass', () async {
    final libm = createLibm();
    final built = await buildSoftMath(
      tool: (name) => name,
      cflags: _cflags,
      source: source,
      output: work,
      run: (exe, args) => stubRun(
        exe,
        args,
        libm: libm,
        exports: _posixDefined(_expectedExports),
      ),
    );
    expect(p.basename(built.path), 'soft-math.o');
    expect(built.existsSync(), isTrue);
    expect(
      work.listSync().map((f) => p.basename(f.path)),
      unorderedEquals(['bridge.cc', 'libm.a', 'soft-math.o']),
    );
  });

  test(
    'rejects libm.a missing required math symbols and leaves no output',
    () async {
      final libm = createLibm();
      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            libmSymbols: '__ieee754_pow T 00000000\nsin T 00000010\n',
            exports: _posixDefined(_expectedExports),
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Missing math symbols'),
          ),
        ),
      );
      expect(
        work.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['bridge.cc', 'libm.a']),
      );
    },
  );

  test(
    'rejects missing and unexpected exports and unexpected imports',
    () async {
      final libm = createLibm();
      final allExports = _posixDefined(_expectedExports);

      // Missing required export.
      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            exports: _posixDefined(_expectedExports.skip(1)),
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('missing'), contains('CtrLibmPow')),
          ),
        ),
      );

      // Unexpected extra export.
      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            exports: '$allExports\nRogueExport T 00001000\n',
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('unexpected'), contains('RogueExport')),
          ),
        ),
      );

      // Unexpected import.
      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            exports: allExports,
            imports: '         U __errno\n         U rogue_import\n',
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('imports'), contains('rogue_import')),
          ),
        ),
      );

      expect(
        work.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['bridge.cc', 'libm.a']),
      );
    },
  );

  test(
    'rejects VFP arithmetic and empty disassembly in soft-math audit',
    () async {
      final libm = createLibm();
      final allExports = _posixDefined(_expectedExports);

      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            exports: allExports,
            disassembly: '   0: ee300b01 \tvadd.f64\td0, d0, d1\n',
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('vadd.f64'),
          ),
        ),
      );

      await expectLater(
        buildSoftMath(
          tool: (name) => name,
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) => stubRun(
            exe,
            args,
            libm: libm,
            exports: allExports,
            disassembly: 'Disassembly of section .text:\n',
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('No instructions'),
          ),
        ),
      );

      expect(
        work.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['bridge.cc', 'libm.a']),
      );
    },
  );

  test('rejects mid-build modification to libm.a or bridge.cc', () async {
    final libm = createLibm('libm-v1');
    final allExports = _posixDefined(_expectedExports);

    // Mutate libm.a right as objdump runs (before final TOCTOU digest check).
    await expectLater(
      buildSoftMath(
        tool: (name) => name,
        cflags: _cflags,
        source: source,
        output: work,
        run: (exe, args) => stubRun(
          exe,
          args,
          libm: libm,
          exports: allExports,
          onCall: (tool, toolArgs) {
            if (tool == 'objdump' && toolArgs.first == '-d') {
              libm.writeAsStringSync('libm-tampered');
            }
          },
        ),
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('input changed'),
        ),
      ),
    );
    expect(File(p.join(work.path, 'soft-math.o')).existsSync(), isFalse);

    // Mutate bridge.cc mid-build.
    await expectLater(
      buildSoftMath(
        tool: (name) => name,
        cflags: _cflags,
        source: source,
        output: work,
        run: (exe, args) => stubRun(
          exe,
          args,
          libm: libm,
          exports: allExports,
          onCall: (tool, toolArgs) {
            if (tool == 'objdump' && toolArgs.first == '-d') {
              source.writeAsStringSync('// tampered mid-build\n');
            }
          },
        ),
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('input changed'),
        ),
      ),
    );
    expect(File(p.join(work.path, 'soft-math.o')).existsSync(), isFalse);
  });

  final integration = Platform.environment['CTR_SOFT_MATH_INTEGRATION'] == '1';
  group(
    'installed devkitARM',
    () {
      Future<File> build() {
        final bin = p.join(Platform.environment['DEVKITARM']!, 'bin');
        return buildSoftMath(
          tool: (name) => p.join(
            bin,
            'arm-none-eabi-$name${Platform.isWindows ? '.exe' : ''}',
          ),
          cflags: _cflags,
          source: source,
          output: work,
          run: (exe, args) async {
            final result = await Process.run(exe, args);
            if (result.exitCode != 0) {
              throw ProcessException(
                exe,
                args,
                result.stderr.toString(),
                result.exitCode,
              );
            }
            return result.stdout.toString();
          },
        );
      }

      setUp(() {
        File('../../toolchain/soft_math_bridge.cc').copySync(source.path);
      });

      test(
        'derives and audits a hard-float ARM object from local libm',
        () async {
          final object = await build();
          expect(await object.openRead(0, 4).first, [0x7f, 0x45, 0x4c, 0x46]);
          expect(
            work.listSync().map((f) => p.basename(f.path)),
            unorderedEquals(['bridge.cc', 'soft-math.o']),
          );
        },
      );

      for (final (caseName, code, rejected) in [
        (
          'unexpected export',
          'extern "C" void UnqualifiedExport() {}',
          'UnqualifiedExport',
        ),
        (
          'unexpected import',
          'extern "C" void UnqualifiedImport();\n'
              'static void __attribute__((used)) extra() { UnqualifiedImport(); }',
          'UnqualifiedImport',
        ),
        (
          'unsupported instruction',
          'static void __attribute__((used)) extra() { asm volatile("vadd.f64 d0,d0,d0"); }',
          'vadd.f64',
        ),
      ]) {
        test('rejects and names an $caseName', () async {
          await source.writeAsString('$code\n', mode: FileMode.append);
          await expectLater(
            build(),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains(rejected),
              ),
            ),
          );
          expect(work.listSync().map((f) => p.basename(f.path)), ['bridge.cc']);
        });
      }
    },
    skip: integration
        ? false
        : 'Set CTR_SOFT_MATH_INTEGRATION=1 and DEVKITARM for native compilation.',
  );
}
