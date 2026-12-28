import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/devkitpro.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/console_device.dart';
import 'package:dartbrew/src/targets/ctr/jit_runner.dart';
import 'package:dartbrew/src/targets/ctr/native_build.dart';
import 'package:dartbrew/src/targets/ctr/package.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/test_folder.dart';

Future<Process> _startSplitStub(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  ProcessStartMode mode = ProcessStartMode.normal,
  List<String> symbols = const [],
}) async {
  final proc = await startBuildStub(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    mode: mode,
  );
  final tool = p.basenameWithoutExtension(executable);
  if (tool == 'kernel') {
    final symFlag = arguments.where(
      (a) => a.startsWith('--write-native-symbols='),
    );
    if (symFlag.isNotEmpty) {
      final path = symFlag.first.substring('--write-native-symbols='.length);
      return _AfterExit(
        proc,
        proc.exitCode.then((code) {
          File(path).writeAsStringSync(jsonEncode({'symbols': symbols}));
          return code;
        }),
      );
    }
  }
  return proc;
}

class _AfterExit implements Process {
  final Process _inner;
  @override
  final Future<int> exitCode;
  _AfterExit(this._inner, this.exitCode);
  @override
  Stream<List<int>> get stdout => _inner.stdout;
  @override
  Stream<List<int>> get stderr => _inner.stderr;
  @override
  IOSink get stdin => _inner.stdin;
  @override
  int get pid => _inner.pid;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _inner.kill(signal);
}

void main() {
  test(
    'programAssembly encodes kProgramExternalKernel and enforces guards',
    () {
      final asm = programAssembly(
        'jit',
        'split_jit_runner',
        'a' * 64,
        'b' * 64,
        123,
        externalKernel: true,
      );
      expect(asm, contains('.word 4\n.size ctr_program, 36'));
      final withAsserts = programAssembly(
        'jit',
        'split_jit_runner',
        'a' * 64,
        'b' * 64,
        123,
        enableAsserts: true,
        externalKernel: true,
      );
      expect(withAsserts, contains('.word 6\n.size ctr_program, 36'));
      expect(
        () => programAssembly(
          'aot',
          'app',
          'a' * 64,
          'b' * 64,
          0,
          externalKernel: true,
        ),
        throwsArgumentError,
      );
      expect(
        () => programAssembly(
          'jit',
          'app',
          'a' * 64,
          'b' * 64,
          10,
          hasRomfs: true,
          externalKernel: true,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'SplitJitRunnerCache reuses matching entry and invalidates on key changes',
    () async {
      final fake = ctrBuildSdk();
      final sdkObj = await NativeSdk.load(fake.root.path);
      final sdkEnv = fake.environment;
      final devkit = await DevkitPro.discover(
        environment: sdkEnv,
        start: startBuildStub,
      );
      final cacheDir = testFolder('split-jit-cache-');
      final native = await NativeBuild(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      ).build(mode: 'jit', sdkManifestSha256: sdkObj.manifestSha256);

      final runnerCache = SplitJitRunnerCache(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      );
      final first = await runnerCache.getOrBuild(
        native: native,
        enableAsserts: false,
        vmOptions: const [],
      );
      var hitSpawns = 0;
      final hitCache = SplitJitRunnerCache(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) {
              hitSpawns++;
              fail('Unexpected tool spawn on cache hit: $exe $args');
            },
      );
      final second = await hitCache.getOrBuild(
        native: native,
        enableAsserts: false,
        vmOptions: const [],
      );
      expect(hitSpawns, 0);
      expect(second.runner.path, first.runner.path);
      expect(second.sha256, first.sha256);

      final assertsOn = await runnerCache.getOrBuild(
        native: native,
        enableAsserts: true,
        vmOptions: const [],
      );
      expect(assertsOn.runner.path, isNot(first.runner.path));

      final customVm = await runnerCache.getOrBuild(
        native: native,
        enableAsserts: false,
        vmOptions: const ['--short_socket_read'],
      );
      expect(customVm.runner.path, isNot(first.runner.path));
      expect(customVm.runner.path, isNot(assertsOn.runner.path));
    },
  );

  test(
    'buildCtrApplication selects split JIT ignoring custom SMDH and baseline symbols',
    () async {
      final sdk = ctrBuildSdk();
      final owner = testFolder('split-jit-app-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        'name: snake\ndartbrew:\n  title: Custom Title\n  description: Custom\n',
      );
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final work = Directory(p.join(owner.path, 'work'))..createSync();
      final loadedSdk = await NativeSdk.load(sdk.root.path);

      final build = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: project.path,
          entry: entry.path,
          mode: BuildMode.jit,
          fixture: 'snake',
          work: work,
          application: File(p.join(owner.path, 'dartbrew-snake-jit.3dsx')),
          allowSplitJit: true,
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => _startSplitStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                symbols: const ['malloc', 'free'],
              ),
        ),
      );
      expect(build.launchArtifact, isA<SplitJitArtifact>());
      expect(build.elfSha256, isNull);
      expect(build.application.path, endsWith('.dill'));
      expect(build.artifactSha256, sha256.convert(build.artifact).toString());
      expect(sdk.calls('kernel').single, contains('--no-link-platform'));
      expect(sdk.calls('kernel').length, 1);

      expect(() => artifactRecord(build), throwsArgumentError);
      final packageDir = Directory(p.join(owner.path, 'pkg'))..createSync();
      expect(
        () => packageCtrApplication(loadedSdk, build, packageDir),
        throwsArgumentError,
      );
      expect(
        Directory(p.join(packageDir.path, 'SDROOT')).existsSync(),
        isFalse,
      );
    },
  );

  test(
    'buildCtrApplication falls back to embedded .3dsx on non-baseline @Native symbol',
    () async {
      final sdk = ctrBuildSdk();
      final owner = testFolder('split-jit-fallback-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(
        p.join(project.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: native_app\n');
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final work = Directory(p.join(owner.path, 'work'))..createSync();
      final loadedSdk = await NativeSdk.load(sdk.root.path);

      final build = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: project.path,
          entry: entry.path,
          mode: BuildMode.jit,
          fixture: 'native_app',
          work: work,
          application: File(p.join(owner.path, 'dartbrew-native_app-jit.3dsx')),
          allowSplitJit: true,
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => _startSplitStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
                symbols: const ['hidScanInput'],
              ),
        ),
      );
      expect(build.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(build.elfSha256, isNotNull);
      expect(build.application.path, endsWith('.3dsx'));
      expect(sdk.calls('kernel').length, 2);
      expect(sdk.calls('kernel')[0], contains('--no-link-platform'));
      expect(sdk.calls('kernel')[1], isNot(contains('--no-link-platform')));
    },
  );

  test(
    'buildCtrApplication keeps embedded .3dsx for RomFS assets and allowSplitJit false',
    () async {
      final sdk = ctrBuildSdk();
      final owner = testFolder('split-jit-assets-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        'name: asset_app\ndartbrew:\n  assets:\n    - data/\n',
      );
      File(p.join(project.path, 'data/a.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final work = Directory(p.join(owner.path, 'work'))..createSync();
      final loadedSdk = await NativeSdk.load(sdk.root.path);

      final withAssets = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: project.path,
          entry: entry.path,
          mode: BuildMode.jit,
          fixture: 'asset_app',
          work: work,
          application: File(p.join(owner.path, 'asset.3dsx')),
          allowSplitJit: true,
          environment: sdk.environment,
          start: startBuildStub,
        ),
      );
      expect(withAssets.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(sdk.calls('kernel').single, isNot(contains('--no-link-platform')));

      // Without allowSplitJit, pure Dart stays embedded too.
      final plain = Directory(p.join(owner.path, 'plain'))..createSync();
      File(
        p.join(plain.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: plain\n');
      final plainEntry = File(p.join(plain.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final plainWork = Directory(p.join(owner.path, 'plain-work'))
        ..createSync();
      final embedded = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: plain.path,
          entry: plainEntry.path,
          mode: BuildMode.jit,
          fixture: 'plain',
          work: plainWork,
          application: File(p.join(owner.path, 'plain.3dsx')),
          buildOptions: const BuildOptions(),
          environment: sdk.environment,
          start: startBuildStub,
        ),
      );
      expect(embedded.launchArtifact, isA<EmbeddedAppArtifact>());
    },
  );

  test(
    'SplitJitRunnerCache surfaces tool stderr and advice without a deleted log path',
    () async {
      final sdkObj = await NativeSdk.load(ctrBuildSdk().root.path);
      final sdkEnv = ctrBuildSdk().environment;
      final devkit = await DevkitPro.discover(
        environment: sdkEnv,
        start: startBuildStub,
      );
      final cacheDir = testFolder('split-jit-fail-');
      final native = await NativeBuild(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      ).build(mode: 'jit', sdkManifestSha256: sdkObj.manifestSha256);

      Future<Process> failingAs(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        ProcessStartMode mode = ProcessStartMode.normal,
      }) async {
        if (p.basenameWithoutExtension(exe) == 'as' ||
            p.basenameWithoutExtension(exe) == 'arm-none-eabi-as') {
          return _StaticProcess(exitCode: 1, stderrText: 'boom-from-as');
        }
        return startBuildStub(
          exe,
          args,
          workingDirectory: workingDirectory,
          environment: environment,
          mode: mode,
        );
      }

      final runnerCache = SplitJitRunnerCache(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: failingAs,
      );
      await expectLater(
        runnerCache.getOrBuild(
          native: native,
          enableAsserts: false,
          vmOptions: const [],
        ),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('boom-from-as'),
              contains('Qualified'),
              isNot(contains('.log')),
            ),
          ),
        ),
      );
    },
  );

  test(
    'SplitJitRunnerCache rethrows exit 130 cancellation without devkitPro advice',
    () async {
      final fake = ctrBuildSdk();
      final sdkObj = await NativeSdk.load(fake.root.path);
      final sdkEnv = fake.environment;
      final devkit = await DevkitPro.discover(
        environment: sdkEnv,
        start: startBuildStub,
      );
      final cacheDir = testFolder('split-jit-cancel-');
      final native = await NativeBuild(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      ).build(mode: 'jit', sdkManifestSha256: sdkObj.manifestSha256);

      late final BuildProcesses processes;
      processes = BuildProcesses((
        exe,
        args, {
        workingDirectory,
        environment,
        mode = ProcessStartMode.normal,
      }) async {
        final base = p.basenameWithoutExtension(exe);
        if (base == 'as' || base == 'arm-none-eabi-as') {
          throw const DartbrewException(130, 'Build interrupted.');
        }
        return startBuildStub(
          exe,
          args,
          workingDirectory: workingDirectory,
          environment: environment,
          mode: mode,
        );
      });

      final runnerCache = SplitJitRunnerCache(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      );
      await expectLater(
        runnerCache.getOrBuild(
          native: native,
          enableAsserts: false,
          vmOptions: const [],
          processes: processes,
        ),
        throwsA(
          isA<DartbrewException>()
              .having((e) => e.exitCode, 'exitCode', 130)
              .having(
                (e) => e.message,
                'message',
                isNot(contains('Qualified')),
              ),
        ),
      );
    },
  );

  test(
    'SplitJitRunnerCache wraps missing-tool ProcessException with devkitPro advice',
    () async {
      final fake = ctrBuildSdk();
      final sdkObj = await NativeSdk.load(fake.root.path);
      final sdkEnv = fake.environment;
      final devkit = await DevkitPro.discover(
        environment: sdkEnv,
        start: startBuildStub,
      );
      final cacheDir = testFolder('split-jit-missing-tool-');
      final native = await NativeBuild(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start: startBuildStub,
      ).build(mode: 'jit', sdkManifestSha256: sdkObj.manifestSha256);

      final runnerCache = SplitJitRunnerCache(
        sdk: sdkObj,
        devkitPro: devkit,
        cacheDirectory: cacheDir,
        environment: sdkEnv,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final base = p.basenameWithoutExtension(exe);
              if (base == 'as' || base == 'arm-none-eabi-as') {
                throw ProcessException(exe, args, 'No such file', 2);
              }
              return startBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
              );
            },
      );
      await expectLater(
        runnerCache.getOrBuild(
          native: native,
          enableAsserts: false,
          vmOptions: const [],
        ),
        throwsA(
          isA<DartbrewException>()
              .having((e) => e.exitCode, 'exitCode', 2)
              .having(
                (e) => e.message,
                'message',
                allOf(contains('No such file'), contains('Qualified')),
              ),
        ),
      );
    },
  );

  test('SplitJitRunnerCache rejects tampered platform.dill', () async {
    final fake = ctrBuildSdk();
    final sdkObj = await NativeSdk.load(fake.root.path);
    final sdkEnv = fake.environment;
    final devkit = await DevkitPro.discover(
      environment: sdkEnv,
      start: startBuildStub,
    );
    final cacheDir = testFolder('split-jit-tampered-platform-');
    final native = await NativeBuild(
      sdk: sdkObj,
      devkitPro: devkit,
      cacheDirectory: cacheDir,
      environment: sdkEnv,
      start: startBuildStub,
    ).build(mode: 'jit', sdkManifestSha256: sdkObj.manifestSha256);

    final platformFile = File(
      p.joinAll([
        fake.root.path,
        ...sdkObj.manifest.runtime.platform.split('/'),
      ]),
    );
    platformFile.writeAsStringSync('tampered platform bytes');

    final runnerCache = SplitJitRunnerCache(
      sdk: sdkObj,
      devkitPro: devkit,
      cacheDirectory: cacheDir,
      environment: sdkEnv,
      start: startBuildStub,
    );
    await expectLater(
      runnerCache.getOrBuild(
        native: native,
        enableAsserts: false,
        vmOptions: const [],
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('SDK asset hash mismatch'),
        ),
      ),
    );
  });

  test(
    'buildCtrApplication falls back to embedded .3dsx when kernel exceeds 16 MiB',
    () async {
      final sdk = ctrBuildSdk();
      final owner = testFolder('split-jit-oversized-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(
        p.join(project.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: huge_app\n');
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final work = Directory(p.join(owner.path, 'work'))..createSync();
      final loadedSdk = await NativeSdk.load(sdk.root.path);

      final build = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: project.path,
          entry: entry.path,
          mode: BuildMode.jit,
          fixture: 'huge_app',
          work: work,
          application: File(p.join(owner.path, 'huge_app.3dsx')),
          allowSplitJit: true,
          environment: sdk.environment,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                final proc = await _startSplitStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                );
                final tool = p.basenameWithoutExtension(exe);
                if (tool == 'kernel' && args.contains('--no-link-platform')) {
                  final outPath = args
                      .firstWhere((a) => a.startsWith('--output='))
                      .substring('--output='.length);
                  return _AfterExit(
                    proc,
                    proc.exitCode.then((code) {
                      final raf = File(outPath).openSync(mode: FileMode.write);
                      try {
                        raf.truncateSync(16 * 1024 * 1024 + 1);
                      } finally {
                        raf.closeSync();
                      }
                      return code;
                    }),
                  );
                }
                return proc;
              },
        ),
      );
      expect(build.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(build.elfSha256, isNotNull);
      expect(build.application.path, endsWith('.3dsx'));
      expect(sdk.calls('kernel').length, 2);
      expect(sdk.calls('kernel')[0], contains('--no-link-platform'));
      expect(sdk.calls('kernel')[1], isNot(contains('--no-link-platform')));
    },
  );

  test(
    'buildCtrApplication keeps embedded .3dsx when nativeConfig or hookResult is non-empty',
    () async {
      final sdk = ctrBuildSdk(includeCcWrapper: true);
      final loadedSdk = await NativeSdk.load(sdk.root.path);

      // 1. Non-empty nativeConfig.
      final nativeOwner = testFolder('split-jit-nativecfg-');
      final nativeProject = Directory(p.join(nativeOwner.path, 'project'))
        ..createSync();
      File(p.join(nativeProject.path, 'native', 'a.c'))
        ..createSync(recursive: true)
        ..writeAsStringSync('int a(void) { return 1; }\n');
      File(p.join(nativeProject.path, 'pubspec.yaml')).writeAsStringSync(
        'name: native_cfg_app\ndartbrew:\n  native:\n    sources:\n      - native/a.c\n',
      );
      final nativeEntry = File(p.join(nativeProject.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final nativeWork = Directory(p.join(nativeOwner.path, 'work'))
        ..createSync();
      final nativeBuild = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: nativeProject.path,
          entry: nativeEntry.path,
          mode: BuildMode.jit,
          fixture: 'native_cfg_app',
          work: nativeWork,
          application: File(p.join(nativeOwner.path, 'native_cfg_app.3dsx')),
          allowSplitJit: true,
          environment: sdk.environment,
          start: startDepfileBuildStub,
        ),
      );
      expect(nativeBuild.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(sdk.calls('kernel').length, 1);
      expect(sdk.calls('kernel').single, isNot(contains('--no-link-platform')));

      // 2. Non-empty hookResult.
      final hookOwner = testFolder('split-jit-hook-');
      final hookProject = Directory(p.join(hookOwner.path, 'project'))
        ..createSync();
      final pkgDir = Directory(p.join(hookOwner.path, 'hook_pkg'))
        ..createSync();
      File(p.join(pkgDir.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// stub hook\n');
      File(
        p.join(hookProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: hook_app\n');
      writeFreshPackageManifests(
        hookProject.path,
        packageName: 'hook_app',
        extraPackages: {'hook_pkg': pkgDir.path},
      );
      final hookEntry = File(p.join(hookProject.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final hookWork = Directory(p.join(hookOwner.path, 'work'))..createSync();
      final hookBuild = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: hookProject.path,
          entry: hookEntry.path,
          mode: BuildMode.jit,
          fixture: 'hook_app',
          work: hookWork,
          application: File(p.join(hookOwner.path, 'hook_app.3dsx')),
          allowSplitJit: true,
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
                onHook: (outFile, pkgRoot) {
                  final lib = File(p.join(p.dirname(outFile), 'libhook.a'))
                    ..writeAsStringSync('fake archive');
                  File(outFile).writeAsStringSync(
                    jsonEncode({
                      'assets': [
                        {
                          'type': 'code_assets/code',
                          'encoding': {
                            'id': 'package:hook_pkg/hook_pkg.dart',
                            'file': lib.path,
                            'link_mode': {'type': 'static'},
                          },
                        },
                      ],
                    }),
                  );
                },
              ),
        ),
      );
      expect(hookBuild.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(sdk.calls('kernel').length, 2);
      expect(sdk.calls('kernel')[1], isNot(contains('--no-link-platform')));
    },
  );

  test(
    'ConsoleDevice.splitJit delegates to uploadSplitJit and waits for return',
    () async {
      final dir = testFolder('console-split-');
      final runnerFile = File(p.join(dir.path, 'runner.3dsx'))
        ..writeAsStringSync('runner');
      final kernelFile = File(p.join(dir.path, 'app.dill'))
        ..writeAsStringSync('kernel');
      final calls = <String>[];
      final fake = _RecordingSplitTransport(calls);
      final device = ConsoleDevice.splitJit(
        fake,
        InternetAddress('192.168.1.40'),
        runner: runnerFile,
      );
      final identity = RunIdentity(
        schema: 2,
        runId: 'a' * 32,
        fixture: 'split_demo',
        mode: BuildMode.jit,
        compatibility: 'b' * 64,
        artifactSha256: 'c' * 64,
        buildId: 'd' * 64,
        environment: RunEnvironment.hardware,
      );
      await device.launch(kernelFile, identity, 17491);
      await device.dispose();
      expect(calls, [
        'uploadSplitJit:${runnerFile.path}:${kernelFile.path}',
        'waitForReturn:${identity.runId}',
      ]);
    },
  );
}

final class _StaticProcess implements Process {
  final String stderrText;
  @override
  final Future<int> exitCode;

  _StaticProcess({required int exitCode, required this.stderrText})
    : exitCode = Future.value(exitCode);

  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => Stream.value(utf8.encode(stderrText));
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}

final class _RecordingSplitTransport implements SplitKernelTransport {
  final List<String> calls;
  _RecordingSplitTransport(this.calls);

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
  }) => throw UnsupportedError('Expected uploadSplitJit');
  @override
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    calls.add('uploadSplitJit:${runner.path}:${kernel.path}');
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    calls.add('waitForReturn:$runId');
  }
}
