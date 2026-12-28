import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/cache/cache.dart';
import 'package:dartbrew/src/device/device_choice.dart';
import 'package:dartbrew/src/device/device_runner.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/targets/ctr/build_cache.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/test_folder.dart';

Directory _tempDir(String prefix) => testFolder(prefix);

void _writeFreshPackageProject(
  Directory project, {
  String pubspecExtra = '',
  String entrySource = 'void main() {}',
  String? extraImportFile,
  bool includeManifests = true,
  String? lockExtra,
}) {
  final pkgDir = Directory(p.join(project.path, 'dep_pkg'))
    ..createSync(recursive: true);
  File(
    p.join(pkgDir.path, 'pubspec.yaml'),
  ).writeAsStringSync('name: dep_pkg\nversion: 1.0.0\n');
  File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
    'name: cache_demo\n'
    'environment:\n'
    '  sdk: ">=3.11.0 <4.0.0"\n'
    'dependencies:\n'
    '  dep_pkg:\n'
    '    path: dep_pkg\n'
    '$pubspecExtra',
  );
  final binDir = Directory(p.join(project.path, 'bin'))
    ..createSync(recursive: true);
  File(p.join(binDir.path, 'main.dart')).writeAsStringSync(entrySource);
  if (extraImportFile != null) {
    File(p.join(binDir.path, extraImportFile))
      ..createSync(recursive: true)
      ..writeAsStringSync('int value() => 1;\n');
  }
  if (includeManifests) {
    writeFreshPackageManifests(
      project.path,
      packageName: 'cache_demo',
      extraPackages: {'dep_pkg': pkgDir.path},
      lockContents: lockExtra,
    );
  }
}

void _touchLater(File file) {
  final future = DateTime.now().add(const Duration(seconds: 5));
  file.setLastModifiedSync(future);
}

final class _StubSplitLink implements SplitKernelTransport {
  @override
  String discoveryPrompt(Duration wait) => '';
  @override
  String notFoundMessage(Duration wait) => '';
  @override
  Stream<InternetAddress> discover(Duration wait) => const Stream.empty();
  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {}
  @override
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {}
  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {}
}

List<int> _makePng(int r, int g, int b) {
  final image = img.Image(width: 8, height: 8);
  img.fill(image, color: img.ColorRgb8(r, g, b));
  return img.encodePng(image);
}

String _sha256Bytes(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  group('parseDepfile', () {
    test('parses POSIX spaces, escaped Windows Dart paths, GCC -MMD '
        'continuations, and rejects multi-rule or malformed depfiles', () {
      final dir = _tempDir('depfile-');
      final posix = File(p.join(dir.path, 'posix.d'))
        ..writeAsStringSync('/tmp/out.dill: /tmp/a\\ b.dart /tmp/c.dart\n');
      expect(parseDepfile(posix), ['/tmp/a b.dart', '/tmp/c.dart']);

      final winDart = File(p.join(dir.path, 'win-dart.d'))
        ..writeAsStringSync(
          r'C:\\out\\app.dill: C:\\my\ proj\\main.dart C:\\other.dart'
          '\n',
        );
      expect(parseDepfile(winDart), [
        r'C:\my proj\main.dart',
        r'C:\other.dart',
      ]);

      final gccMmd = File(p.join(dir.path, 'gcc.d'))
        ..writeAsStringSync(
          'C:\\build\\foo.o: \\\r\n  C:\\src\\foo.c \\\r\n  C:\\src\\bar.h\r\n',
        );
      expect(parseDepfile(gccMmd), [r'C:\src\foo.c', r'C:\src\bar.h']);

      final multiRule = File(p.join(dir.path, 'multi.d'))
        ..writeAsStringSync('/tmp/out.o: /tmp/a.c /tmp/b.h\n/tmp/b.h:\n');
      expect(parseDepfile(multiRule), isNull);

      final nulByte = File(p.join(dir.path, 'nul.d'))
        ..writeAsStringSync('/tmp/out.dill: /tmp/a\x00.dart\n');
      expect(parseDepfile(nulByte), isNull);

      final uncPath = File(p.join(dir.path, 'unc.d'))
        ..writeAsStringSync(
          r'/tmp/out.dill: \\\\server\\share\\evil.dart'
          '\n',
        );
      expect(parseDepfile(uncPath), isNull);

      final extPath = File(p.join(dir.path, 'ext.d'))
        ..writeAsStringSync(
          r'/tmp/out.dill: \\\\?\\C:\\proj\\a.dart'
          '\n',
        );
      expect(parseDepfile(extPath), isNull);

      final empty = File(p.join(dir.path, 'empty.d'))..writeAsStringSync('');
      expect(parseDepfile(empty), isNull);

      final bad = File(p.join(dir.path, 'bad.d'))
        ..writeAsStringSync('no-separator-here\n');
      expect(parseDepfile(bad), isNull);

      expect(parseDepfile(File(p.join(dir.path, 'missing.d'))), isNull);
    });

    test('handles escaped metacharacters, POSIX UNC paths, oversized files, '
        'and excessive entry counts', () {
      final dir = _tempDir('depfile-edge-');

      final escaped = File(p.join(dir.path, 'escaped.d'))
        ..writeAsStringSync(
          '/tmp/out.o: /tmp/a\$\$b.c /tmp/c\\:d.c /tmp/e\\#f.c /tmp/g\\\th.c\n',
        );
      expect(parseDepfile(escaped), [
        r'/tmp/a$b.c',
        '/tmp/c:d.c',
        '/tmp/e#f.c',
        '/tmp/g\th.c',
      ]);

      final posixUnc = File(p.join(dir.path, 'posix-unc.d'))
        ..writeAsStringSync('/tmp/out.dill: //server/share/evil.dart\n');
      expect(parseDepfile(posixUnc), isNull);

      final oversized = File(p.join(dir.path, 'oversized.d'));
      final raf = oversized.openSync(mode: FileMode.write);
      try {
        raf.truncateSync(maxBuildCacheBytes + 1);
      } finally {
        raf.closeSync();
      }
      expect(parseDepfile(oversized), isNull);

      final tooMany = File(p.join(dir.path, 'too-many.d'));
      final entries = List.generate(
        maxTrackedBuildInputs + 1,
        (i) => '/tmp/f$i.dart',
      ).join(' ');
      tooMany.writeAsStringSync('/tmp/out.dill: $entries\n');
      expect(parseDepfile(tooMany), isNull);
    });

    test('rejects symlinked depfile', () {
      final dir = _tempDir('depfile-sym-');
      final real = File(p.join(dir.path, 'real.d'))
        ..writeAsStringSync('/tmp/out.dill: /tmp/a.dart\n');
      final linkPath = p.join(dir.path, 'link.d');
      try {
        Link(linkPath).createSync(real.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        markTestSkipped('Host does not permit creating symbolic links.');
        return;
      }
      expect(parseDepfile(File(linkPath)), isNull);
    });

    test('relativePathSegmentsWithin matches case-insensitively on Windows '
        'and macOS and rejects escapes', () {
      final root = Platform.isWindows ? r'C:\Users\dev\app' : '/Users/dev/app';
      final inside = Platform.isWindows
          ? r'C:\Users\dev\app\sub\file.dart'
          : '/Users/dev/app/sub/file.dart';
      expect(relativePathSegmentsWithin(root, inside), ['sub', 'file.dart']);
      final escape = Platform.isWindows
          ? r'C:\Users\dev\app2\file.dart'
          : '/Users/dev/app2/file.dart';
      expect(relativePathSegmentsWithin(root, escape), isNull);
      if (Platform.isWindows || Platform.isMacOS) {
        final caseVaried = Platform.isWindows
            ? r'C:\USERS\DEV\APP\sub\file.dart'
            : '/Users/DEV/APP/sub/file.dart';
        expect(relativePathSegmentsWithin(root, caseVaried), [
          'sub',
          'file.dart',
        ]);
      }
    });
  });

  group('DeviceRunner incremental build cache', () {
    DeviceRunSettings settingsFor(
      Directory project,
      String sdkPath, {
      BuildMode mode = BuildMode.aot,
      bool paired = false,
      BuildOptions buildOptions = const BuildOptions(),
    }) => DeviceRunSettings(
      mode: mode,
      device: ConsoleAt(InternetAddress.loopbackIPv4),
      paired: paired,
      wait: const Duration(seconds: 5),
      timeout: const Duration(seconds: 30),
      hostPort: 17499,
      project: project.path,
      offline: true,
      buildOnly: true,
      buildOptions: buildOptions,
      sdkPath: sdkPath,
    );

    test('runs pub get only when package config is missing, stale, workspace, '
        'or unsafe', () async {
      final err = StringBuffer();

      Future<int> runPubCase(
        String label,
        void Function(Directory project) mutate,
      ) async {
        final sdk = ctrBuildSdk();
        final project = _tempDir('pkg-case-$label-');
        _writeFreshPackageProject(project);
        mutate(project);
        final counts = <String, int>{};
        final runner = DeviceRunner(
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                onPubGet: (_) {},
                counts: counts,
              ),
        );
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: p.join(project.path, 'bin', 'main.dart'),
          err: err,
        );
        return counts['pub_get'] ?? 0;
      }

      expect(await runPubCase('fresh', (_) {}), 0, reason: 'fresh project');
      expect(
        await runPubCase('nolock', (project) {
          File(p.join(project.path, 'pubspec.lock')).deleteSync();
        }),
        1,
        reason: 'missing pubspec.lock',
      );
      expect(
        await runPubCase('stub', (project) {
          File(
            p.join(project.path, '.dart_tool', 'package_config.json'),
          ).writeAsStringSync('{}');
        }),
        1,
        reason: 'stub package_config.json',
      );
      expect(
        await runPubCase('wsres', (project) {
          _writeFreshPackageProject(
            project,
            pubspecExtra: 'resolution: workspace\n',
          );
        }),
        1,
        reason: 'resolution: workspace',
      );
      expect(
        await runPubCase('wskey', (project) {
          _writeFreshPackageProject(
            project,
            pubspecExtra: 'workspace:\n  - sub\n',
          );
        }),
        1,
        reason: 'workspace members key',
      );
      expect(
        await runPubCase('stalepub', (project) {
          _touchLater(File(p.join(project.path, 'pubspec.yaml')));
        }),
        1,
        reason: 'newer pubspec.yaml',
      );
      expect(
        await runPubCase('stalelock', (project) {
          _touchLater(File(p.join(project.path, 'pubspec.lock')));
        }),
        1,
        reason: 'newer pubspec.lock',
      );
      expect(
        await runPubCase('staleovr', (project) {
          final overrides = File(p.join(project.path, 'pubspec_overrides.yaml'))
            ..writeAsStringSync('dependency_overrides: {}\n');
          _touchLater(overrides);
        }),
        1,
        reason: 'newer pubspec_overrides.yaml',
      );
      expect(
        await runPubCase('delovr', (project) {
          _writeFreshPackageProject(
            project,
            lockExtra:
                'packages:\n'
                '  dep_pkg:\n'
                '    dependency: "direct overridden"\n'
                '    version: "1.0.0"\n',
          );
        }),
        1,
        reason: 'deleted pubspec_overrides.yaml still in lock',
      );
      expect(
        await runPubCase('delovr-pubspec', (project) {
          _writeFreshPackageProject(
            project,
            pubspecExtra:
                'dependency_overrides:\n'
                '  dep_pkg:\n'
                '    path: dep_pkg\n',
          );
        }),
        1,
        reason: 'pubspec.yaml dependency_overrides without overrides file',
      );
      expect(
        await runPubCase('nodep', (project) {
          Directory(
            p.join(project.path, 'dep_pkg'),
          ).deleteSync(recursive: true);
        }),
        1,
        reason: 'missing dependency directory',
      );
      expect(
        await runPubCase('staledep', (project) {
          _touchLater(File(p.join(project.path, 'dep_pkg', 'pubspec.yaml')));
        }),
        1,
        reason: 'newer path-dependency pubspec.yaml',
      );

      // Symlinked .dart_tool/package_config.json (skip if OS forbids links).
      final symSdk = ctrBuildSdk();
      final symProject = _tempDir('pkg-symcfg-');
      final outside = _tempDir('pkg-outside-');
      _writeFreshPackageProject(symProject);
      final cfgPath = p.join(
        symProject.path,
        '.dart_tool',
        'package_config.json',
      );
      final movedCfg = p.join(outside.path, 'package_config.json');
      File(cfgPath).renameSync(movedCfg);
      var linkCreated = false;
      try {
        Link(cfgPath).createSync(movedCfg);
        linkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (linkCreated) {
        final counts = <String, int>{};
        final runner = DeviceRunner(
          environment: symSdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                onPubGet: (_) {},
                counts: counts,
              ),
        );
        await expectLater(
          runner.build(
            settingsFor(symProject, symSdk.root.path),
            entry: p.join(symProject.path, 'bin', 'main.dart'),
            err: err,
          ),
          throwsA(isA<FileSystemException>()),
          reason: 'symlinked package_config.json',
        );
      }
    });

    test('cold build running pub get saves post-pub config so next run hits '
        'cache', () async {
      final sdk = ctrBuildSdk();
      final project = _tempDir('cache-cold-pub-');
      _writeFreshPackageProject(project, includeManifests: false);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};

      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              onPubGet: (cwd) {
                if (cwd == null) return;
                writeFreshPackageManifests(
                  cwd,
                  packageName: 'cache_demo',
                  extraPackages: {'dep_pkg': p.join(cwd, 'dep_pkg')},
                );
              },
              counts: counts,
            ),
      );
      final err = StringBuffer();
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['pub_get'], 1);
      expect(counts['kernel'], 1);

      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['pub_get'], 1);
      expect(counts['kernel'], 1);
    });

    test('hits cache skipping pub get and rebuild, warns once on truncation, '
        'and invalidates on Dart, import, define, asset, icon, VM option, and '
        'artifact edits', () async {
      final sdk = ctrBuildSdk();
      final project = _tempDir('cache-e2e-');
      File(p.join(project.path, 'data', 'a.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('asset-v1');
      final iconFile = File(p.join(project.path, 'data', 'icon.png'))
        ..writeAsBytesSync(_makePng(255, 0, 0));
      final longTitle = 'T' * 80;
      _writeFreshPackageProject(
        project,
        pubspecExtra:
            'dartbrew:\n'
            '  title: $longTitle\n'
            '  icon: data/icon.png\n'
            '  assets:\n'
            '    - data/\n',
        entrySource: "import 'helper.dart'; void main() => value();\n",
        extraImportFile: 'helper.dart',
      );
      final helper = File(p.join(project.path, 'bin', 'helper.dart'));
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};

      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              kernelDeps: () => [helper.path],
              counts: counts,
            ),
      );
      final err = StringBuffer();

      // Cold build populates build_cache.json, skips pub get, and emits a
      // single Warning line for the truncated title.
      final first = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['pub_get'] ?? 0, 0);
      expect(counts['kernel'], 1);
      expect(
        err.toString().split('\n').where((line) => line.startsWith('Warning:')),
        hasLength(1),
      );
      final outDir = first.application.parent;
      expect(
        File(p.join(outDir.path, buildCacheFileName)).existsSync(),
        isTrue,
      );

      // Warm build skips kernel/snapshot/as/ld and cleans stale .dill,
      // run.json, and verdict.json.
      File(p.join(outDir.path, 'stale.dill')).writeAsStringSync('old');
      File(p.join(outDir.path, 'run.json')).writeAsStringSync('{}');
      File(p.join(outDir.path, 'verdict.json')).writeAsStringSync('{}');
      final second = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 1);
      expect(second.artifactSha256, first.artifactSha256);
      expect(File(p.join(outDir.path, 'stale.dill')).existsSync(), isFalse);
      expect(File(p.join(outDir.path, 'run.json')).existsSync(), isFalse);
      expect(File(p.join(outDir.path, 'verdict.json')).existsSync(), isFalse);

      // Editing imported file invalidates cache.
      helper.writeAsStringSync('int value() => 2;\n');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 2);

      // Editing asset invalidates cache.
      File(p.join(project.path, 'data', 'a.txt')).writeAsStringSync('asset-v2');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 3);

      // Editing PNG icon invalidates cache.
      iconFile.writeAsBytesSync(_makePng(0, 255, 0));
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 4);

      // Changing -D define invalidates cache.
      await runner.build(
        settingsFor(
          project,
          sdk.root.path,
          buildOptions: const BuildOptions(defines: {'K': 'V'}),
        ),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 5);

      // Changing VM option invalidates cache.
      await runner.build(
        settingsFor(
          project,
          sdk.root.path,
          buildOptions: const BuildOptions(
            defines: {'K': 'V'},
            vmOptions: ['--deterministic'],
          ),
        ),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 6);

      // Corrupting built artifact invalidates cache.
      File(first.application.path).writeAsStringSync('corrupted');
      await runner.build(
        settingsFor(
          project,
          sdk.root.path,
          buildOptions: const BuildOptions(
            defines: {'K': 'V'},
            vmOptions: ['--deterministic'],
          ),
        ),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 7);
    });

    test('tracks hook deps relative to pkg.rootPath, fails closed on '
        'incomplete, directory, or symlinked hook deps, and invalidates on '
        'added hook/link.dart', () async {
      final sdk = ctrBuildSdk(includeCcWrapper: true);
      final project = _tempDir('cache-hooks-');
      _writeFreshPackageProject(project);
      final depPkg = Directory(p.join(project.path, 'dep_pkg'));
      final hookDep = File(p.join(depPkg.path, 'native_input.txt'))
        ..writeAsStringSync('v1');
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};

      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              onHook: (outFile, _) {
                File(outFile).writeAsStringSync(
                  jsonEncode({
                    'dependencies': ['native_input.txt'],
                    'assets': <Object?>[],
                  }),
                );
              },
              counts: counts,
            ),
      );
      final err = StringBuffer();
      final baseline = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['hook'] ?? 0, 0);
      expect(
        File(
          p.join(baseline.application.parent.path, buildCacheFileName),
        ).existsSync(),
        isTrue,
      );

      // Adding hook/build.dart invalidates cache and tracks relative dep.
      File(p.join(depPkg.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// hook v1\n');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['hook'], 1);

      // Warm run hits cache without re-running hook.
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['hook'], 1);

      // Editing relative hook dependency invalidates cache.
      hookDep.writeAsStringSync('v2');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['hook'], 2);

      // Adding forbidden hook/link.dart invalidates cache and fails loudly.
      File(
        p.join(depPkg.path, 'hook', 'link.dart'),
      ).writeAsStringSync('// link\n');
      await expectLater(
        runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        ),
        throwsA(isA<FormatException>()),
      );
      File(p.join(depPkg.path, 'hook', 'link.dart')).deleteSync();

      Future<bool> cachesWithHookDeps(List<String> deps) async {
        final caseProject = _tempDir('cache-hooks-failclosed-');
        _writeFreshPackageProject(caseProject);
        final caseDepDir = Directory(p.join(caseProject.path, 'dep_pkg'));
        File(p.join(caseDepDir.path, 'hook', 'build.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('// hook\n');
        final caseRunner = DeviceRunner(
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                onHook: (outFile, _) {
                  File(outFile).writeAsStringSync(
                    jsonEncode({'dependencies': deps, 'assets': <Object?>[]}),
                  );
                },
              ),
        );
        final built = await caseRunner.build(
          settingsFor(caseProject, sdk.root.path),
          entry: p.join(caseProject.path, 'bin', 'main.dart'),
          err: err,
        );
        return File(
          p.join(built.application.parent.path, buildCacheFileName),
        ).existsSync();
      }

      // Incomplete hook deps (empty list) fail closed.
      expect(await cachesWithHookDeps(const []), isFalse);

      // Directory hook dependency fails closed.
      expect(await cachesWithHookDeps([depPkg.path]), isFalse);

      // Symlinked hook dependency fails closed (skip if OS forbids links).
      final linkTarget = File(p.join(_tempDir('hook-target-').path, 'real.txt'))
        ..writeAsStringSync('target');
      final linkPath = p.join(depPkg.path, 'linked_input.txt');
      var linkCreated = false;
      try {
        Link(linkPath).createSync(linkTarget.path);
        linkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (linkCreated) {
        expect(await cachesWithHookDeps([linkPath]), isFalse);
      }
    });

    test('fails closed on unknown devkitPro versions, tampered '
        'build_cache.json fields, symlinked cache metadata, and altered '
        'staged .so files', () async {
      final sdk = ctrBuildSdk();
      final err = StringBuffer();

      // Unknown pacman version fails closed (no build_cache.json).
      final unknownProject = _tempDir('cache-unknown-');
      _writeFreshPackageProject(unknownProject);
      final unknownRunner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              pacmanOutput: '',
            ),
      );
      final unknownBuild = await unknownRunner.build(
        settingsFor(unknownProject, sdk.root.path),
        entry: p.join(unknownProject.path, 'bin', 'main.dart'),
        err: err,
      );
      expect(
        File(
          p.join(unknownBuild.application.parent.path, buildCacheFileName),
        ).existsSync(),
        isFalse,
      );

      // Tampered metadata in build_cache.json causes cache miss.
      final project = _tempDir('cache-tamper-');
      _writeFreshPackageProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              counts: counts,
            ),
      );
      final built = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      final outDir = built.application.parent;
      final cacheFile = File(p.join(outDir.path, buildCacheFileName));
      final original =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;

      // Wrong compatibility.
      cacheFile.writeAsStringSync(
        jsonEncode({...original, 'compatibility': 'f' * 64}),
      );
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 2);

      // Wrong sdk_head.
      final afterCompat =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      cacheFile.writeAsStringSync(
        jsonEncode({...afterCompat, 'sdk_head': '0' * 40}),
      );
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 3);

      // split_jit launch_kind rejected when allowSplitJit is false.
      final saved =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      cacheFile.writeAsStringSync(
        jsonEncode({...saved, 'launch_kind': 'split_jit'}),
      );
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 4);

      // Duplicate file_name in shared_libraries rejected.
      final saved2 =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      final workSo = File(p.join(outDir.path, 'work', 'libdup.so'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('so');
      final soEntry = {
        'file_name': 'libdup.so',
        'path': workSo.path,
        'sha256': _sha256Bytes(utf8.encode('so')),
      };
      cacheFile.writeAsStringSync(
        jsonEncode({
          ...saved2,
          'shared_libraries': [soEntry, soEntry],
        }),
      );
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 5);

      // Valid staged .so hits cache; modified and deleted .so miss cache.
      final saved3 =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      final extBytes = utf8.encode('ext-so-v1');
      final extSo = File(p.join(outDir.path, 'work', 'libext.so'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(extBytes);
      final extRecord = {
        ...saved3,
        'shared_libraries': [
          {
            'file_name': 'libext.so',
            'path': extSo.path,
            'sha256': _sha256Bytes(extBytes),
          },
        ],
      };
      cacheFile.writeAsStringSync(jsonEncode(extRecord));
      final hitWithSo = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 5);
      expect(hitWithSo.sharedLibraries.single.fileName, 'libext.so');

      extSo.writeAsStringSync('ext-so-v2');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 6);

      final saved4 =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      extSo
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(extBytes);
      cacheFile.writeAsStringSync(
        jsonEncode({
          ...saved4,
          'shared_libraries': [
            {
              'file_name': 'libext.so',
              'path': extSo.path,
              'sha256': _sha256Bytes(extBytes),
            },
          ],
        }),
      );
      extSo.deleteSync();
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 7);

      // Symlinked build_cache.json misses cache and saveCtrBuildCache refuses
      // to overwrite it (skip if OS forbids unprivileged links).
      final outsideDir = _tempDir('cache-symlink-outside-');
      final outsideCacheText = cacheFile.readAsStringSync();
      final outsideCache = File(p.join(outsideDir.path, buildCacheFileName))
        ..writeAsStringSync(outsideCacheText);
      cacheFile.deleteSync();
      var linkCreated = false;
      try {
        Link(cacheFile.path).createSync(outsideCache.path);
        linkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (linkCreated) {
        final savedConfig =
            (jsonDecode(outsideCacheText)
                    as Map<String, Object?>)['config_sha256']!
                as String;
        await expectLater(
          saveCtrBuildCache(
            output: outDir,
            build: built,
            configSha256: savedConfig,
            entry: entry,
            projectRoot: project.path,
          ),
          throwsA(isA<FileSystemException>()),
        );
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 8);
        expect(outsideCache.readAsStringSync(), outsideCacheText);
        expect(
          FileSystemEntity.typeSync(cacheFile.path, followLinks: false),
          FileSystemEntityType.file,
        );
      }

      // Relative, UNC, extended-length, and case-variant duplicate inputs
      // fail closed, as do oversized or case-duplicate shared_libraries lists.
      var expectedKernels = counts['kernel']!;
      final entrySha = _sha256Bytes(File(entry).readAsBytesSync());
      for (final badInputs in <Map<String, String>>[
        {'bin/main.dart': entrySha},
        {r'\\attacker.example\share\main.dart': entrySha},
        {r'\\?\' + entry: entrySha},
        if (Platform.isWindows || Platform.isMacOS)
          {entry: entrySha, entry.toUpperCase(): entrySha},
      ]) {
        final cur =
            jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
        cacheFile.writeAsStringSync(jsonEncode({...cur, 'inputs': badInputs}));
        expectedKernels++;
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], expectedKernels, reason: '$badInputs');
      }

      final curShared =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      final oversizedShared = [
        for (var i = 0; i <= maxCachedSharedLibraries; i++)
          {
            'file_name': 'lib$i.so',
            'path': p.join(outDir.path, 'work', 'lib$i.so'),
            'sha256': 'a' * 64,
          },
      ];
      cacheFile.writeAsStringSync(
        jsonEncode({...curShared, 'shared_libraries': oversizedShared}),
      );
      expectedKernels++;
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], expectedKernels, reason: 'oversized shared');

      if (Platform.isWindows || Platform.isMacOS) {
        final curCase =
            jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
        final soBytes = utf8.encode('so');
        final lowerSo = File(p.join(outDir.path, 'work', 'libcase.so'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(soBytes);
        cacheFile.writeAsStringSync(
          jsonEncode({
            ...curCase,
            'shared_libraries': [
              {
                'file_name': 'libcase.so',
                'path': lowerSo.path,
                'sha256': _sha256Bytes(soBytes),
              },
              {
                'file_name': 'LIBCASE.SO',
                'path': p.join(outDir.path, 'work', 'LIBCASE.SO'),
                'sha256': _sha256Bytes(soBytes),
              },
            ],
          }),
        );
        expectedKernels++;
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], expectedKernels, reason: 'case dup shared');
      }
    });

    test(
      'tracks gcc -MMD headers and fails closed on missing depfile',
      () async {
        final sdk = ctrBuildSdk();
        final project = _tempDir('cache-native-');
        final nativeDir = Directory(p.join(project.path, 'native'))
          ..createSync();
        File(
          p.join(nativeDir.path, 'foo.c'),
        ).writeAsStringSync('int f(void){return 1;}');
        final header = File(p.join(nativeDir.path, 'foo.h'))
          ..writeAsStringSync('#define X 1\n');
        _writeFreshPackageProject(
          project,
          pubspecExtra:
              'dartbrew:\n  native:\n    sources:\n      - native/foo.c\n',
        );
        final entry = p.join(project.path, 'bin', 'main.dart');
        final counts = <String, int>{};

        final runner = DeviceRunner(
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                nativeDeps: () => [header.path],
                counts: counts,
              ),
        );
        final err = StringBuffer();
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 1);
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 1);

        // Editing included C header invalidates cache.
        header.writeAsStringSync('#define X 2\n');
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 2);

        // Missing depfile fails closed (never writes build_cache.json).
        final noDepProject = _tempDir('cache-nodep-');
        _writeFreshPackageProject(noDepProject);
        final noDepRunner = DeviceRunner(
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                emitKernelDepfile: false,
              ),
        );
        final built = await noDepRunner.build(
          settingsFor(noDepProject, sdk.root.path),
          entry: p.join(noDepProject.path, 'bin', 'main.dart'),
          err: err,
        );
        expect(
          File(
            p.join(built.application.parent.path, buildCacheFileName),
          ).existsSync(),
          isFalse,
        );
      },
    );

    test('invalidates split-JIT cache when cached runner entry is evicted or '
        'runner_path escapes NativeCache layout', () async {
      final sdk = ctrBuildSdk();
      final project = _tempDir('cache-split-');
      _writeFreshPackageProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
        linkTransport: _StubSplitLink.new,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              onPubGet: (cwd) {
                if (cwd == null) return;
                writeFreshPackageManifests(
                  cwd,
                  packageName: 'cache_demo',
                  extraPackages: {'dep_pkg': p.join(cwd, 'dep_pkg')},
                );
              },
              counts: counts,
            ),
      );
      final err = StringBuffer();
      final first = await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(first.launchArtifact, isA<SplitJitArtifact>());
      final splitRunnerFile = (first.launchArtifact as SplitJitArtifact).runner;
      expect(counts['kernel'], 1);

      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 1);

      // Tampered runner_path outside NativeCache or at wrong depth misses cache.
      final cacheRoot = NativeCache.forUser(environment: sdk.environment).root;
      final fakeBytes = utf8.encode('fake-runner');
      final fakeSha = _sha256Bytes(fakeBytes);
      final badRunners = [
        File(p.join(_tempDir('outside-runner-').path, 'runner.3dsx')),
        File(p.join(cacheRoot.path, 'runner.3dsx')),
        File(p.join(cacheRoot.path, 'a' * 64, 'sub', 'runner.3dsx')),
      ];
      final cacheFile = File(
        p.join(first.application.parent.path, buildCacheFileName),
      );
      var expectedKernels = 1;
      for (final badRunner in badRunners) {
        badRunner
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(fakeBytes);
        final saved =
            jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
        cacheFile.writeAsStringSync(
          jsonEncode({
            ...saved,
            'runner_path': badRunner.path,
            'runner_sha256': fakeSha,
          }),
        );
        expectedKernels++;
        await runner.build(
          settingsFor(
            project,
            sdk.root.path,
            mode: BuildMode.jit,
            paired: true,
          ),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], expectedKernels, reason: badRunner.path);
      }

      // Evicting the cached split runner entry directory forces a rebuild.
      splitRunnerFile.parent.deleteSync(recursive: true);
      expectedKernels++;
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], expectedKernels);
    });

    test('round-trips project .so and hook-produced static/shared assets '
        'through build_cache.json', () async {
      final sdk = ctrBuildSdk(includeCcWrapper: true);
      final project = _tempDir('cache-real-so-');
      final depDir = Directory(p.join(project.path, 'dep_pkg'))..createSync();
      File(p.join(depDir.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// hook\n');
      final hookDep = File(p.join(depDir.path, 'hook_dep.txt'))
        ..writeAsStringSync('v1');
      File(p.join(project.path, 'native', 'plug.c'))
        ..createSync(recursive: true)
        ..writeAsStringSync('int plug(void){return 1;}\n');
      _writeFreshPackageProject(
        project,
        pubspecExtra: '''
dartbrew:
  native:
    shared_libraries:
      libproj.so:
        sources:
          - native/plug.c
''',
      );
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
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
              if (tool == 'readelf' &&
                  args.first == '-h' &&
                  args.last.endsWith('.so')) {
                return _ImmediateExitProcess(
                  0,
                  stdoutText:
                      'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
                      '  Type: DYN (Shared object file)\n  Machine: ARM\n'
                      '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n',
                );
              }
              if (tool == 'readelf' &&
                  args.first == '-d' &&
                  args.last.endsWith('.so')) {
                return _ImmediateExitProcess(0);
              }
              if (tool == 'gcc' &&
                  !args.contains('-c') &&
                  args.contains('-o') &&
                  !args.last.startsWith('-print-file-name=')) {
                counts['link_so'] = (counts['link_so'] ?? 0) + 1;
                File(
                  args[args.indexOf('-o') + 1],
                ).writeAsStringSync('proj so bytes');
                return _ImmediateExitProcess(0);
              }
              return startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                nativeDeps: () => [p.join(project.path, 'native', 'plug.c')],
                onHook: (outFile, _) {
                  final outDir = p.dirname(outFile);
                  final st = File(p.join(outDir, 'libhook.a'))
                    ..writeAsStringSync('hook a');
                  final dy = File(p.join(outDir, 'libhook.so'))
                    ..writeAsStringSync('hook so');
                  File(outFile).writeAsStringSync(
                    jsonEncode({
                      'dependencies': [hookDep.path],
                      'assets': [
                        {
                          'type': 'code_assets/code',
                          'encoding': {
                            'id': 'package:dep_pkg/s.dart',
                            'file': st.path,
                            'link_mode': {'type': 'static'},
                          },
                        },
                        {
                          'type': 'code_assets/code',
                          'encoding': {
                            'id': 'package:dep_pkg/d.dart',
                            'file': dy.path,
                            'link_mode': {'type': 'dynamic_loading_bundle'},
                          },
                        },
                      ],
                    }),
                  );
                },
                counts: counts,
              );
            },
      );
      final err = StringBuffer();
      final first = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(first.sharedLibraries.map((s) => s.fileName).toList(), [
        'libhook.so',
        'libproj.so',
      ]);
      expect(counts['kernel'], 1);
      expect(counts['hook'], 1);
      expect(counts['link_so'], 1);

      final second = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 1);
      expect(counts['hook'], 1);
      expect(counts['link_so'], 1);
      expect(second.sharedLibraries.map((s) => s.fileName).toList(), [
        'libhook.so',
        'libproj.so',
      ]);
    });

    test('standalone scripts hit cache, invalidate on script switch, and '
        'invalidate when pubspec.yaml is added', () async {
      final sdk = ctrBuildSdk();
      final dir = _tempDir('cache-standalone-');
      final scriptA = File(p.join(dir.path, 'a.dart'))
        ..writeAsStringSync('void main() {}');
      final scriptB = File(p.join(dir.path, 'b.dart'))
        ..writeAsStringSync('void main() {}');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              counts: counts,
            ),
      );
      final err = StringBuffer();
      await runner.build(
        settingsFor(dir, sdk.root.path),
        entry: scriptA.path,
        err: err,
      );
      expect(counts['kernel'], 1);
      await runner.build(
        settingsFor(dir, sdk.root.path),
        entry: scriptA.path,
        err: err,
      );
      expect(counts['kernel'], 1);

      // Switching script in same directory invalidates cache.
      await runner.build(
        settingsFor(dir, sdk.root.path),
        entry: scriptB.path,
        err: err,
      );
      expect(counts['kernel'], 2);

      // Adding pubspec.yaml later invalidates cleanly.
      File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('name: added\n');
      writeFreshPackageManifests(dir.path, packageName: 'added');
      await runner.build(
        settingsFor(dir, sdk.root.path),
        entry: scriptB.path,
        err: err,
      );
      expect(counts['kernel'], 3);
    });

    test(
      'explicit --packages edits and moved project root invalidate cache',
      () async {
        final sdk = ctrBuildSdk();
        final project = _tempDir('cache-custom-pkg-');
        _writeFreshPackageProject(project);
        final customPkg = File(p.join(project.path, 'custom_packages.json'))
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {
                  'name': 'cache_demo',
                  'rootUri': project.uri.toString(),
                  'packageUri': 'lib/',
                },
              ],
            }),
          );
        final entry = p.join(project.path, 'bin', 'main.dart');
        final counts = <String, int>{};
        final runner = DeviceRunner(
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                counts: counts,
              ),
        );
        final opts = BuildOptions(packagesPath: customPkg.path);
        final err = StringBuffer();
        await runner.build(
          settingsFor(project, sdk.root.path, buildOptions: opts),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 1);
        await runner.build(
          settingsFor(project, sdk.root.path, buildOptions: opts),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 1);

        // Editing custom package_config.json invalidates cache.
        customPkg.writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {
                'name': 'cache_demo',
                'rootUri': project.uri.toString(),
                'packageUri': 'lib/',
              },
              {
                'name': 'dep_pkg',
                'rootUri': Directory(
                  p.join(project.path, 'dep_pkg'),
                ).uri.toString(),
                'packageUri': 'lib/',
              },
            ],
          }),
        );
        await runner.build(
          settingsFor(project, sdk.root.path, buildOptions: opts),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], 2);

        // Moved/copied project directory where ownEntry.rootPath != root fails freshness.
        final moved = _tempDir('cache-moved-');
        writeFreshPackageManifests(moved.path, packageName: 'cache_demo');
        File(
          p.join(moved.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: cache_demo\n');
        final otherRoot = _tempDir('cache-other-root-');
        File(
          p.join(moved.path, '.dart_tool', 'package_config.json'),
        ).writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {
                'name': 'cache_demo',
                'rootUri': otherRoot.uri.toString(),
                'packageUri': 'lib/',
              },
            ],
          }),
        );
        expect(isPackageConfigFresh(moved.path), isFalse);
      },
    );

    test('split-JIT fallback tracks kernel-linked.d and toggling --link '
        'invalidates cache', () async {
      final sdk = ctrBuildSdk();
      final project = _tempDir('cache-split-fallback-');
      _writeFreshPackageProject(
        project,
        entrySource: "import 'helper.dart'; void main() => value();\n",
        extraImportFile: 'helper.dart',
      );
      final helper = File(p.join(project.path, 'bin', 'helper.dart'));
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
        linkTransport: _StubSplitLink.new,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = await startDepfileBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                kernelDeps: () => [helper.path],
                counts: counts,
              );
              final tool = p.basenameWithoutExtension(exe);
              if (tool == 'kernel' && args.contains('--no-link-platform')) {
                final symPath = args
                    .firstWhere((a) => a.startsWith('--write-native-symbols='))
                    .substring('--write-native-symbols='.length);
                final code = await proc.exitCode;
                File(symPath).writeAsStringSync(
                  jsonEncode({
                    'symbols': ['hidScanInput'],
                  }),
                );
                return _ImmediateExitProcess(code);
              }
              return proc;
            },
      );
      final err = StringBuffer();
      final first = await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(first.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(counts['kernel'], 2);

      // Warm cache hit with allowSplitJit: true skips both kernel invocations.
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 2);

      // Editing file tracked via kernel-linked.d invalidates cache.
      helper.writeAsStringSync('int value() => 99;\n');
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 4);

      // Toggling --link off invalidates cache.
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: false),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 5);
    });

    test('fails closed on pubspec_overrides, malformed/oversized cache, '
        'missing entry input, elf_sha256 mismatch, tampered runner digest, and '
        'symlinked DeviceRunner artifacts/lock', () async {
      final sdk = ctrBuildSdk();
      final project = _tempDir('cache-edge-');
      _writeFreshPackageProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final counts = <String, int>{};
      final runner = DeviceRunner(
        environment: sdk.environment,
        linkTransport: _StubSplitLink.new,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => startDepfileBuildStub(
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
              onPubGet: (cwd) {
                if (cwd == null) return;
                writeFreshPackageManifests(
                  cwd,
                  packageName: 'cache_demo',
                  extraPackages: {'dep_pkg': p.join(cwd, 'dep_pkg')},
                );
              },
              counts: counts,
            ),
      );
      final err = StringBuffer();
      final built = await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      final outDir = built.application.parent;
      final cacheFile = File(p.join(outDir.path, buildCacheFileName));
      expect(counts['kernel'], 1);

      // pubspec_overrides.yaml invalidates cache.
      final ovr = File(p.join(project.path, 'pubspec_overrides.yaml'))
        ..writeAsStringSync('dependency_overrides: {}\n');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 2);
      ovr.deleteSync();
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 3);

      // Malformed JSON build_cache.json misses cache.
      cacheFile.writeAsStringSync('{not-json');
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 4);

      // Oversized build_cache.json (> maxBuildCacheBytes) misses cache.
      cacheFile.writeAsStringSync(' ' * (maxBuildCacheBytes + 1));
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 5);

      // inputs omitting entry (!sawEntry) misses cache.
      final other = File(p.join(project.path, 'bin', 'other.dart'))
        ..writeAsStringSync('int x = 1;');
      final saved =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      cacheFile.writeAsStringSync(
        jsonEncode({
          ...saved,
          'inputs': {other.path: _sha256Bytes(other.readAsBytesSync())},
        }),
      );
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 6);

      // Missing elf_sha256 on embedded build misses cache.
      final saved2 =
          jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      cacheFile.writeAsStringSync(jsonEncode({...saved2, 'elf_sha256': null}));
      await runner.build(
        settingsFor(project, sdk.root.path),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], 7);

      // Tampered runner.3dsx digest invalidates split-JIT cache.
      final splitBuilt = await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      final splitRunner =
          (splitBuilt.launchArtifact as SplitJitArtifact).runner;
      final splitCache = File(
        p.join(splitBuilt.application.parent.path, buildCacheFileName),
      );
      final splitSaved =
          jsonDecode(splitCache.readAsStringSync()) as Map<String, Object?>;
      // Unexpected non-null elf_sha256 on split_jit misses cache.
      splitCache.writeAsStringSync(
        jsonEncode({...splitSaved, 'elf_sha256': 'a' * 64}),
      );
      final kBefore = counts['kernel']!;
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], kBefore + 1);
      splitRunner.writeAsStringSync('tampered runner bytes');
      await runner.build(
        settingsFor(project, sdk.root.path, mode: BuildMode.jit, paired: true),
        entry: entry,
        err: err,
      );
      expect(counts['kernel'], kBefore + 2);

      // Non-regular stale run.json (directory) refused by DeviceRunner.
      Directory(p.join(outDir.path, 'run.json')).createSync();
      await expectLater(
        runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        ),
        throwsA(isA<FileSystemException>()),
      );
      Directory(p.join(outDir.path, 'run.json')).deleteSync();

      // Symlinked/junctioned ancestor in build lock path refused by DeviceRunner.
      final outside = _tempDir('cache-link-outside-');
      final outsideFile = File(p.join(outside.path, 'target.txt'))
        ..writeAsStringSync('x');
      final lockProject = _tempDir('cache-lock-sym-');
      _writeFreshPackageProject(lockProject);
      final lockDirLink = p.join(lockProject.path, '.dart_tool', 'dartbrew');
      if (Platform.isWindows) {
        final res = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          lockDirLink,
          outside.path,
        ]);
        expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      } else {
        Link(lockDirLink).createSync(outside.path);
      }
      addTearDown(() {
        if (FileSystemEntity.typeSync(lockDirLink, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(lockDirLink).deleteSync();
        }
      });
      await expectLater(
        runner.build(
          settingsFor(lockProject, sdk.root.path),
          entry: p.join(lockProject.path, 'bin', 'main.dart'),
          err: err,
        ),
        throwsA(isA<FileSystemException>()),
      );

      // Symlinked stale verdict.json, .dill, and input under projectRoot
      // (skip file symlinks only on unprivileged Windows error 1314).
      final verdictLink = Link(p.join(outDir.path, 'verdict.json'));
      var linkCreated = false;
      try {
        verdictLink.createSync(outsideFile.path);
        linkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (linkCreated) {
        await expectLater(
          runner.build(
            settingsFor(project, sdk.root.path),
            entry: entry,
            err: err,
          ),
          throwsA(isA<FileSystemException>()),
        );
        verdictLink.deleteSync();

        // Warm cache + symlinked stale .dill refused by DeviceRunner.
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        final staleDillLink = Link(p.join(outDir.path, 'stale.dill'))
          ..createSync(outsideFile.path);
        await expectLater(
          runner.build(
            settingsFor(project, sdk.root.path),
            entry: entry,
            err: err,
          ),
          throwsA(isA<FileSystemException>()),
        );
        staleDillLink.deleteSync();

        // Symlinked input file under projectRoot causes cache miss.
        final symInput = Link(p.join(project.path, 'bin', 'sym_dep.dart'))
          ..createSync(outsideFile.path);
        final cur =
            jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
        final curInputs = Map<String, Object?>.of(
          cur['inputs']! as Map<String, Object?>,
        )..[symInput.path] = _sha256Bytes(utf8.encode('x'));
        cacheFile.writeAsStringSync(jsonEncode({...cur, 'inputs': curInputs}));
        final kSym = counts['kernel']!;
        await runner.build(
          settingsFor(project, sdk.root.path),
          entry: entry,
          err: err,
        );
        expect(counts['kernel'], kSym + 1);
        symInput.deleteSync();
      }
    });
  });
}

final class _ImmediateExitProcess implements Process {
  @override
  final Future<int> exitCode;
  final String stdoutText;
  _ImmediateExitProcess(int code, {this.stdoutText = ''})
    : exitCode = Future.value(code);
  @override
  Stream<List<int>> get stdout => stdoutText.isEmpty
      ? const Stream.empty()
      : Stream.value(utf8.encode(stdoutText));
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}
