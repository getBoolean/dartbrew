import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/build_identity.dart';
import 'package:release_tools/src/compile_plan.dart';
import 'package:release_tools/src/release_check.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

void _createDirectoryLink(String linkPath, String targetPath) {
  if (Platform.isWindows) {
    final result = Process.runSync('cmd', [
      '/c',
      'mklink',
      '/J',
      linkPath.replaceAll('/', Platform.pathSeparator),
      targetPath.replaceAll('/', Platform.pathSeparator),
    ]);
    if (result.exitCode != 0) {
      throw ProcessException('cmd', ['mklink', '/J'], '${result.stderr}');
    }
  } else {
    Link(linkPath).createSync(targetPath);
  }
  addTearDown(() {
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.link) {
      Link(linkPath).deleteSync();
    }
  });
}

void main() {
  test(
    'compiler inputs keep their order and omit host paths and dependency flags',
    () async {
      final root = testFolder('runtime-source-');
      final profile = TargetProfile.load(
        File(p.join(await repositoryRoot(), 'toolchain', 'target-ctr.json')),
      );
      final file = File(p.join(root.path, 'file name.cc'))
        ..writeAsStringSync('int value;');
      final devkit = p.join(root.parent.path, 'devkitpro');
      final closure = SourceClosure({root.path: 'sdk'}, devkit);
      final unit = captureUnit(
        {
          'directory': root.path,
          'output': 'unit.o',
          'file': 'file name.cc',
          'command':
              "${profile.compilerPrefix}g++ -MMD -MF obj.d -I. -Wall -Werror -DVAL=2 -c 'file name.cc' -o unit.o",
        },
        'runtime',
        closure,
        profile,
      );
      expect(unitJson(unit), {
        'compiler': 'g++',
        'source': 'sdk/file name.cc',
        'flags': ['-I@src@/sdk', '-Wall', '-DVAL=2'],
        'group': 'runtime',
      });
      expect(closure.files.values.single.path, file.path);
      expect(closure.collect(p.join(devkit, 'inc.h')), '@devkitpro@/inc.h');
      expect(closure.files, hasLength(1));
      final installedSource = p.join(devkit, 'library.c');
      expect(
        () => captureUnit(
          {
            'directory': root.path,
            'file': installedSource,
            'output': 'unit.o',
            'command':
                "${profile.compilerPrefix}gcc -c '$installedSource' -o unit.o",
          },
          'runtime',
          closure,
          profile,
        ),
        throwsFormatException,
      );
      expect(
        () => closure.collect(p.join(root.parent.path, 'other.h')),
        throwsFormatException,
      );
    },
  );
  test('requires a valid dependency record for every archived object', () {
    const deps = 'obj/x.o: #deps 2, deps mtime 1 (VALID)\n    x.cc\n    a.h\n';
    expect(ninjaDependencies(deps, {'obj/x.o'}), {'x.cc', 'a.h'});
    expect(() => ninjaDependencies(deps, {'missing.o'}), throwsFormatException);
    expect(
      () => ninjaDependencies(deps.replaceFirst('VALID', 'STALE'), {'obj/x.o'}),
      throwsFormatException,
    );
    expect(
      () => ninjaDependencies(deps.replaceFirst('#deps 2', '#deps 3'), {
        'obj/x.o',
      }),
      throwsFormatException,
    );
  });

  test('archive order excludes order-only prerequisites and outputs', () {
    const query =
        'obj/lib.a:\n  input: alink\n    z.o\n    a.o\n'
        '    || phony/stamp\n  outputs:\n    other.o\n';
    expect(archiveObjects(query), ['z.o', 'a.o']);
  });

  test(
    'rejects backticks and truncated option flags with FormatException',
    () async {
      final root = testFolder('runtime-source-sec-');
      final profile = TargetProfile.load(
        File(p.join(await repositoryRoot(), 'toolchain', 'target-ctr.json')),
      );
      File(p.join(root.path, 'unit.cc')).writeAsStringSync('int value;');
      final closure = SourceClosure({
        root.path: 'sdk',
      }, p.join(root.parent.path, 'dkp'));
      for (final command in [
        "${profile.compilerPrefix}g++ -D`id` -c unit.cc -o unit.o",
        "${profile.compilerPrefix}g++ -c",
        "${profile.compilerPrefix}g++ -o",
        "${profile.compilerPrefix}g++ -MF",
        "${profile.compilerPrefix}g++ -I",
      ]) {
        expect(
          () => captureUnit(
            {
              'directory': root.path,
              'output': 'unit.o',
              'file': 'unit.cc',
              'command': command,
            },
            'runtime',
            closure,
            profile,
          ),
          throwsFormatException,
          reason: command,
        );
      }
    },
  );

  group('captureCompilePlan', () {
    late Directory root;
    late Directory sdkDir;
    late Directory buildDir;
    late Directory repoDir;
    late TargetProfile profile;
    late File vmFile;
    late File ioFile;
    late File launcherFile;
    late File layoutCheckFile;
    late File softMathFile;
    late File spacedHeaderFile;

    setUp(() async {
      root = testFolder('compile-plan-');
      sdkDir = Directory(p.join(root.path, 'sdk'))..createSync();
      buildDir = Directory(p.join(root.path, 'build'))..createSync();
      repoDir = Directory(p.join(root.path, 'repo'))..createSync();
      profile = TargetProfile.load(
        File(p.join(await repositoryRoot(), 'toolchain', 'target-ctr.json')),
      );
      vmFile = File(p.join(sdkDir.path, 'runtime/vm/os_thread_ctr.cc'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// vm\n');
      ioFile = File(p.join(sdkDir.path, 'runtime/bin/ctr/io_ctr.cc'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// io\n');
      launcherFile = File(p.join(repoDir.path, 'runtime/ctr/source/main.cc'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// launcher\n');
      layoutCheckFile =
          File(p.join(repoDir.path, 'toolchain/native_layout_check.cc'))
            ..createSync(recursive: true)
            ..writeAsStringSync('// layout\n');
      softMathFile = File(p.join(repoDir.path, 'toolchain/soft_math_bridge.cc'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// soft math\n');
      spacedHeaderFile = File(p.join(repoDir.path, 'toolchain/my header.h'))
        ..writeAsStringSync('// header\n');
    });

    Future<String> fakeRun(
      String exe,
      List<String> args, {
      String? cwd,
      List<String>? queriedArchives,
      bool omitIoCompdb = false,
      String? extraDep,
    }) async {
      if (args.contains('compdb-targets')) {
        queriedArchives?.addAll(
          args.sublist(args.indexOf('compdb-targets') + 1),
        );
        final runtimeInclude = p.join(sdkDir.path, 'runtime');
        return jsonEncode([
          {
            'directory': buildDir.path,
            'output': 'obj/runtime/os_thread_ctr.o',
            'file': vmFile.path,
            'command':
                "${profile.compilerPrefix}g++ -O2 -I'$runtimeInclude' -c '${vmFile.path}' -o obj/runtime/os_thread_ctr.o",
          },
          if (!omitIoCompdb)
            {
              'directory': buildDir.path,
              'output': 'obj/runtime/bin/ctr/io_ctr.o',
              'file': ioFile.path,
              'command':
                  "${profile.compilerPrefix}g++ -O2 -c '${ioFile.path}' -o obj/runtime/bin/ctr/io_ctr.o",
            },
        ]);
      }
      if (args.contains('query')) {
        final target = args.last;
        final obj = target.endsWith('libdart_io.a')
            ? 'obj/runtime/bin/ctr/io_ctr.o'
            : 'obj/runtime/os_thread_ctr.o';
        return '$target:\n  input: alink\n    $obj\n  outputs:\n    $target\n';
      }
      if (args.contains('deps')) {
        return 'obj/runtime/os_thread_ctr.o: #deps 1, deps mtime 1 (VALID)\n'
            '    ${vmFile.path}\n'
            'obj/runtime/bin/ctr/io_ctr.o: #deps 1, deps mtime 1 (VALID)\n'
            '    ${ioFile.path}\n';
      }
      if (args.contains('-MM')) {
        final escapedHeader = spacedHeaderFile.path
            .replaceAll(r'\', '/')
            .replaceAll(' ', r'\ ');
        final source = args.last.replaceAll(r'\', '/');
        final extra = extraDep == null ? '' : ' \\\n  $extraDep';
        return 'unit: $source \\\n  $escapedHeader$extra\n';
      }
      throw StateError('Unexpected command: $exe $args');
    }

    test('selects AOT vs JIT runtime archive, handles -MM continuations and '
        'escaped spaces, and excludes soft_math_bridge.cc from units while '
        'keeping it in closure', () async {
      for (final (mode, expectedArchive) in [
        (BuildMode.aot, 'obj/runtime/libdart_aotruntime.a'),
        (BuildMode.jit, 'obj/runtime/libdart_jit.a'),
      ]) {
        final archives = <String>[];
        final result = await captureCompilePlan(
          sourcePath: sdkDir.path,
          build: buildDir.path,
          repository: repoDir,
          mode: mode,
          profile: profile,
          run: (exe, args, {cwd}) =>
              fakeRun(exe, args, cwd: cwd, queriedArchives: archives),
        );
        expect(archives, [expectedArchive, 'obj/runtime/bin/ctr/libdart_io.a']);
        final sources = result.units.map((u) => u['source']).toList();
        expect(sources, contains('sdk/runtime/vm/os_thread_ctr.cc'));
        expect(sources, contains('sdk/runtime/bin/ctr/io_ctr.cc'));
        expect(sources, contains('launcher/main.cc'));
        final launcherUnit = result.units.singleWhere(
          (u) => u['source'] == 'launcher/main.cc',
        );
        expect(
          launcherUnit['flags'],
          contains('-I@src@/sdk/third_party/boringssl/src/include'),
        );
        expect(sources, contains('toolchain/native_layout_check.cc'));
        expect(sources, isNot(contains('toolchain/soft_math_bridge.cc')));
        expect(
          result.files.keys,
          containsAll([
            'toolchain/soft_math_bridge.cc',
            'toolchain/my header.h',
          ]),
        );
        expect(
          result.files['toolchain/soft_math_bridge.cc']!.path,
          p.normalize(softMathFile.path),
        );
        expect(launcherFile.existsSync(), isTrue);
        expect(layoutCheckFile.existsSync(), isTrue);
      }
    });

    test('rejects missing compdb entry for an archived object', () async {
      await expectLater(
        captureCompilePlan(
          sourcePath: sdkDir.path,
          build: buildDir.path,
          repository: repoDir,
          mode: BuildMode.aot,
          profile: profile,
          run: (exe, args, {cwd}) =>
              fakeRun(exe, args, cwd: cwd, omitIoCompdb: true),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(
              'Missing compiler command for obj/runtime/bin/ctr/io_ctr.o',
            ),
          ),
        ),
      );
    });
  });

  test(
    'SourceClosure.collect rejects directory symlink/junction escape outside root',
    () {
      final root = testFolder('closure-escape-');
      final declared = Directory(p.join(root.path, 'sdk'))..createSync();
      final outside = Directory(p.join(root.path, 'outside'))..createSync();
      final secret = File(p.join(outside.path, 'secret.h'))
        ..writeAsStringSync('// outside\n');
      final linkPath = p.join(declared.path, 'escape_dir');
      _createDirectoryLink(linkPath, outside.path);

      final closure = SourceClosure({
        declared.path: 'sdk',
      }, p.join(root.path, 'devkitpro'));
      expect(
        () => closure.collect(p.join(linkPath, 'secret.h')),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('escapes'),
          ),
        ),
      );
      expect(secret.existsSync(), isTrue);
    },
  );

  test(
    'SourceClosure.mapPath normalizes roots and rejects traversal segments',
    () {
      final root = testFolder('closure-segments-');
      final declared = Directory(p.join(root.path, 'sdk'))..createSync();
      final closure = SourceClosure({
        '${declared.path}/sub/..': 'sdk',
      }, '${root.path}/devkitpro/x/..');
      expect(closure.mapPath(declared.path), '@src@/sdk');
      expect(closure.mapPath(p.join(root.path, 'devkitpro')), '@devkitpro@');
      if (!Platform.isWindows) {
        final tricky = p.join(declared.path, 'sub', r'..\..\..\escaped.txt');
        expect(
          () => closure.mapPath(tricky),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Unsupported path segment'),
            ),
          ),
        );
      }
    },
  );
}
