import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/sdk/devkitpro.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/hooks.dart';
import 'package:dartbrew/src/targets/ctr/native_config.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:dartbrew/src/targets/ctr/toolchain_config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/fake_sdk.dart';
import '../../support/test_folder.dart';

final class _OkProcess implements Process {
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

Future<String> _validArmv6kReadelf(String tool, List<String> args) async {
  if (tool == 'readelf' && args.first == '-h') {
    final isSo = RegExp(r'\.so(?:\.[0-9]+)*$').hasMatch(args.last);
    return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
        '${isSo ? '  Type: DYN (Shared object file)\n' : ''}'
        '  Machine: ARM\n'
        '${isSo ? '  Flags: 0x5000400, Version5 EABI, hard-float ABI\n' : ''}';
  }
  if (tool == 'readelf' && args.first.startsWith('-d')) {
    return '';
  }
  if (tool == 'readelf' && args.first == '-A') {
    return 'Tag_CPU_arch: v6K\nTag_ABI_VFP_args: VFP registers\n';
  }
  return ' 0: e12fff1e bx lr\n';
}

Future<String> _armv7Readelf(String tool, List<String> args) async {
  if (tool == 'readelf' && args.first == '-h') {
    return 'ELF Header:\n  Class: ELF32\n  Data: little endian\n'
        '  Machine: ARM\n';
  }
  if (tool == 'readelf' && args.first == '-A') {
    return 'Tag_CPU_arch: v7\nTag_ABI_VFP_args: VFP registers\n';
  }
  return ' 0: e710f110 sdiv r0, r0, r1\n';
}

typedef _HookCall = ({
  String scriptPath,
  List<String> arguments,
  Map<String, Object?> input,
});

void main() {
  late FakeSdk fake;
  late NativeSdk sdk;
  late DevkitPro devkitPro;
  late CtrToolchainConfig toolchain;
  late Directory temp;
  late File wrapperBin;

  setUp(() async {
    fake = ctrBuildSdk(includeCcWrapper: true);
    sdk = await NativeSdk.load(fake.root.path);
    devkitPro = await DevkitPro.discover(
      environment: fake.environment,
      start: startBuildStub,
    );
    toolchain = CtrToolchainConfig(
      devkitPro: devkitPro,
      cflags: const ['-marm', '-march=armv6k'],
      libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
    );
    temp = testFolder('ctr-hooks-link-');
    wrapperBin = File(p.join(temp.path, 'ctr-cc-wrapper'))
      ..writeAsStringSync('stub');
  });

  File writePackageConfig(Map<String, Directory> packages) {
    final pkgCfg = File(p.join(temp.path, '.dart_tool', 'package_config.json'))
      ..createSync(recursive: true);
    pkgCfg.writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          for (final MapEntry(:key, :value) in packages.entries)
            {'name': key, 'rootUri': value.uri.toString()},
        ],
      }),
    );
    return pkgCfg;
  }

  Directory createPackage(
    String name, {
    bool buildHook = false,
    bool linkHook = false,
  }) {
    final dir = Directory(p.join(temp.path, 'pkg_$name'))
      ..createSync(recursive: true);
    if (buildHook) {
      File(p.join(dir.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// build\n');
    }
    if (linkHook) {
      File(p.join(dir.path, 'hook', 'link.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// link\n');
    }
    return dir;
  }

  SdkStageRunner makeHookRunner(
    Directory work,
    Map<String, Object?> Function(_HookCall call) handler, {
    List<_HookCall>? log,
  }) => SdkStageRunner(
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
          final cfgArg = arguments.firstWhere((a) => a.startsWith('--config='));
          final scriptPath = arguments[arguments.indexOf(cfgArg) - 1];
          final input =
              jsonDecode(
                    File(
                      cfgArg.substring('--config='.length),
                    ).readAsStringSync(),
                  )
                  as Map<String, Object?>;
          final call = (
            scriptPath: scriptPath,
            arguments: arguments,
            input: input,
          );
          log?.add(call);
          final outputJson = handler(call);
          File(
            input['out_file']! as String,
          ).writeAsStringSync('${jsonEncode(outputJson)}\n');
          return _OkProcess();
        },
  );

  group('hooks v2 input schemas', () {
    test('buildHookInputJson toggles config.linking_enabled', () {
      final disabled = buildHookInputJson(
        packageName: 'demo',
        packageRoot: Directory(p.join(temp.path, 'pkg')),
        projectRoot: temp,
        outDirShared: Directory(p.join(temp.path, 'shared')),
        outFile: File(p.join(temp.path, 'out.json')),
        linkMode: NativeLinkMode.staticLink,
        cc: File(p.join(temp.path, 'ctr-gcc')),
        ld: File(p.join(temp.path, 'ctr-ld')),
        ar: File(p.join(temp.path, 'ctr-gcc-ar')),
        userDefines: const {},
      );
      expect(
        (disabled['config']! as Map<String, Object?>)['linking_enabled'],
        isFalse,
      );

      final enabled = buildHookInputJson(
        packageName: 'demo',
        packageRoot: Directory(p.join(temp.path, 'pkg')),
        projectRoot: temp,
        outDirShared: Directory(p.join(temp.path, 'shared')),
        outFile: File(p.join(temp.path, 'out.json')),
        linkMode: NativeLinkMode.staticLink,
        cc: File(p.join(temp.path, 'ctr-gcc')),
        ld: File(p.join(temp.path, 'ctr-ld')),
        ar: File(p.join(temp.path, 'ctr-gcc-ar')),
        userDefines: const {},
        linkingEnabled: true,
      );
      expect(
        (enabled['config']! as Map<String, Object?>)['linking_enabled'],
        isTrue,
      );
    });

    test('linkHookInputJson follows hooks 2.2.0 LinkInput schema', () {
      final recordedFile = File(p.join(temp.path, 'recorded.json'));
      final input = linkHookInputJson(
        packageName: 'demo',
        packageRoot: Directory(p.join(temp.path, 'pkg')),
        projectRoot: temp,
        outDirShared: Directory(p.join(temp.path, 'shared')),
        outFile: File(p.join(temp.path, 'out.json')),
        linkMode: NativeLinkMode.dynamicLink,
        cc: File(p.join(temp.path, 'ctr-gcc')),
        ld: File(p.join(temp.path, 'ctr-ld')),
        ar: File(p.join(temp.path, 'ctr-gcc-ar')),
        userDefines: const {'mode': 'trimmed'},
        assets: const [
          {'type': 'data_assets/data', 'id': 'package:demo/table'},
        ],
        resourceIdentifiers: recordedFile,
      );
      expect(input['package_name'], 'demo');
      expect(input['assets'], [
        {'type': 'data_assets/data', 'id': 'package:demo/table'},
      ]);
      expect(input['resource_identifiers'], recordedFile.path);
      expect(input.containsKey('recorded_usages_file'), isFalse);
      expect(input['user_defines'], {
        'workspace_pubspec': {
          'base_path': temp.absolute.uri.toFilePath(),
          'defines': const {'mode': 'trimmed'},
        },
      });
      final config = input['config']! as Map<String, Object?>;
      expect(config.containsKey('linking_enabled'), isFalse);
      final code =
          (config['extensions']! as Map<String, Object?>)['code_assets']!
              as Map<String, Object?>;
      expect(code['target_os'], 'linux');
      expect(code['target_architecture'], 'arm');
      expect(code['link_mode_preference'], 'dynamic');
      expect(code['c_compiler'], {
        'cc': p.join(temp.path, 'ctr-gcc'),
        'ld': p.join(temp.path, 'ctr-ld'),
        'ar': p.join(temp.path, 'ctr-gcc-ar'),
      });
    });

    test('package_root and out_dir_shared end with path separator for '
        'Uri.directory resolution', () {
      final pkgDir = Directory(p.join(temp.path, 'pkg'));
      final sharedDir = Directory(p.join(temp.path, 'shared'));
      final buildInput = buildHookInputJson(
        packageName: 'demo',
        packageRoot: pkgDir,
        projectRoot: temp,
        outDirShared: sharedDir,
        outFile: File(p.join(temp.path, 'out.json')),
        linkMode: NativeLinkMode.staticLink,
        cc: File(p.join(temp.path, 'ctr-gcc')),
        ld: File(p.join(temp.path, 'ctr-ld')),
        ar: File(p.join(temp.path, 'ctr-gcc-ar')),
        userDefines: const {},
      );
      final linkInput = linkHookInputJson(
        packageName: 'demo',
        packageRoot: pkgDir,
        projectRoot: temp,
        outDirShared: sharedDir,
        outFile: File(p.join(temp.path, 'out.json')),
        linkMode: NativeLinkMode.staticLink,
        cc: File(p.join(temp.path, 'ctr-gcc')),
        ld: File(p.join(temp.path, 'ctr-ld')),
        ar: File(p.join(temp.path, 'ctr-gcc-ar')),
        userDefines: const {},
      );
      for (final input in [buildInput, linkInput]) {
        final pkgRoot = input['package_root']! as String;
        final outShared = input['out_dir_shared']! as String;
        expect(pkgRoot, endsWith(Platform.pathSeparator));
        expect(outShared, endsWith(Platform.pathSeparator));
        expect(
          Uri.file(pkgRoot).resolve('hook/build.dart').toFilePath(),
          p.join(pkgDir.absolute.path, 'hook', 'build.dart'),
        );
        expect(
          Uri.file(outShared).resolve('cache.bin').toFilePath(),
          p.join(sharedDir.absolute.path, 'cache.bin'),
        );
      }
    });
  });

  group('runCtrBuildHooks linking', () {
    test('routes code and non-code assets_for_linking, passes validated '
        'build outputs to link hook, and merges static and dynamic '
        'outputs', () async {
      final producer = createPackage('producer', buildHook: true);
      final consumer = createPackage('consumer', linkHook: true);
      final pkgCfg = writePackageConfig({
        'producer': producer,
        'consumer': consumer,
      });
      final directStatic = File(p.join(producer.path, 'libdirect.a'))
        ..writeAsStringSync('direct');
      final routedStatic = File(p.join(producer.path, 'librouted.a'))
        ..writeAsStringSync('routed');
      final linkedShared = File(p.join(consumer.path, 'liblinked.so'))
        ..writeAsStringSync('shared');
      final work = Directory(p.join(temp.path, 'work'))
        ..createSync(recursive: true);
      final calls = <_HookCall>[];

      final res = await runCtrBuildHooks(
        sdk: sdk,
        toolchain: toolchain,
        packageConfig: pkgCfg,
        projectRoot: temp,
        nativeConfig: const CtrNativeConfig(),
        work: work,
        compilerWrapperExecutable: wrapperBin,
        runToolOutput: _validArmv6kReadelf,
        run: makeHookRunner(work, log: calls, (call) {
          if (call.scriptPath.endsWith('build.dart')) {
            return {
              'status': 'success',
              'dependencies': [directStatic.path],
              'assets': [
                {
                  'type': 'code_assets/code',
                  'encoding': {
                    'id': 'package:producer/direct.dart',
                    'file': directStatic.path,
                    'link_mode': {'type': 'static'},
                  },
                },
              ],
              'assets_for_linking': {
                'consumer': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:producer/routed.dart',
                      'file': routedStatic.path,
                      'link_mode': {'type': 'static'},
                    },
                  },
                  {
                    'type': 'data_assets/data',
                    'encoding': {
                      'id': 'package:producer/blob',
                      'file': p.join(producer.path, 'blob.bin'),
                    },
                  },
                  {
                    'type': 'custom/meta',
                    'payload': {'enabled': true},
                  },
                ],
              },
            };
          }
          // Link hook passes through the validated build asset and emits a .so.
          final routed = call.input['assets']! as List<Object?>;
          expect(routed, hasLength(3));
          return {
            'status': 'success',
            'dependencies': [linkedShared.path],
            'assets_for_linking': <String, Object?>{},
            'assets': [
              routed.first,
              {
                'type': 'code_assets/code',
                'encoding': {
                  'id': 'package:consumer/dyn.dart',
                  'file': linkedShared.path,
                  'link_mode': {'type': 'dynamic_loading_bundle'},
                },
              },
            ],
          };
        }),
      );

      expect(calls, hasLength(2));
      final buildCall = calls[0];
      final linkCall = calls[1];
      expect(buildCall.scriptPath, endsWith('build.dart'));
      expect(
        (buildCall.input['config']! as Map<String, Object?>)['linking_enabled'],
        isTrue,
      );
      expect(linkCall.scriptPath, endsWith('link.dart'));
      expect(linkCall.arguments[0], '--packages=${p.normalize(pkgCfg.path)}');
      expect(linkCall.arguments[1], '-Ddartbrew.target=ctr');
      expect(
        (linkCall.input['config']! as Map<String, Object?>).containsKey(
          'linking_enabled',
        ),
        isFalse,
      );
      expect(linkCall.input.containsKey('recorded_usages_file'), isFalse);

      expect(res.hasHooks, isTrue);
      expect(res.isEmpty, isFalse);
      expect(res.staticLibraries, [directStatic.path, routedStatic.path]);
      expect(res.sharedLibraries.single.fileName, 'liblinked.so');
      expect(
        res.dependencies,
        contains(p.join(producer.path, 'hook', 'build.dart')),
      );
      expect(
        res.dependencies,
        contains(p.join(consumer.path, 'hook', 'link.dart')),
      );
      expect(res.nativeAssetsFile, isNotNull);
      final nativeAssets =
          jsonDecode(res.nativeAssetsFile!.readAsStringSync())
              as Map<String, Object?>;
      final ctrArm =
          (nativeAssets['native-assets']! as Map<String, Object?>)['ctr_arm']!
              as Map<String, Object?>;
      expect(ctrArm, {
        'package:consumer/dyn.dart': ['relative', 'liblinked.so'],
        'package:producer/direct.dart': ['process'],
        'package:producer/routed.dart': ['process'],
      });
    });

    test(
      'sets linking_enabled false when no package has hook/link.dart',
      () async {
        final pkg = createPackage('only_build', buildHook: true);
        final pkgCfg = writePackageConfig({'only_build': pkg});
        final work = Directory(p.join(temp.path, 'work'))
          ..createSync(recursive: true);
        final calls = <_HookCall>[];

        final res = await runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(
            work,
            log: calls,
            (_) => {'status': 'success', 'assets': const <Object>[]},
          ),
        );

        expect(res.hasHooks, isTrue);
        expect(res.isEmpty, isTrue);
        expect(
          (calls.single.input['config']!
              as Map<String, Object?>)['linking_enabled'],
          isFalse,
        );
      },
    );

    test('tree-shaking to zero assets keeps hasHooks true and disables '
        'Split-JIT in buildCtrApplication', () async {
      final project = testFolder('ctr-hooks-tree-shake-');
      final pkgDir = Directory(p.join(project.path, 'shaker'))
        ..createSync(recursive: true);
      File(p.join(pkgDir.path, 'hook', 'build.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// build\n');
      File(p.join(pkgDir.path, 'hook', 'link.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('// link\n');
      File(
        p.join(project.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: app\n');
      File(p.join(project.path, 'bin', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      writeFreshPackageManifests(
        project.path,
        packageName: 'app',
        extraPackages: {'shaker': pkgDir.path},
      );
      final unused = File(p.join(pkgDir.path, 'unused.a'))
        ..writeAsStringSync('unused');
      final work = Directory(p.join(project.path, 'work'))
        ..createSync(recursive: true);
      final app = File(p.join(project.path, 'out', 'app.3dsx'))
        ..parent.createSync(recursive: true);

      final built = await buildCtrApplication(
        CtrBuildRequest(
          sdk: sdk,
          project: project.path,
          entry: p.join(project.path, 'bin', 'main.dart'),
          mode: BuildMode.jit,
          fixture: 'app',
          work: work,
          application: app,
          allowSplitJit: true,
          environment: fake.environment,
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
                  if (args.any((a) => a.endsWith('build.dart'))) {
                    File(outFile).writeAsStringSync(
                      jsonEncode({
                        'status': 'success',
                        'assets_for_linking': {
                          'shaker': [
                            {
                              'type': 'code_assets/code',
                              'encoding': {
                                'id': 'package:shaker/unused.dart',
                                'file': unused.path,
                                'link_mode': {'type': 'static'},
                              },
                            },
                          ],
                        },
                      }),
                    );
                  } else {
                    File(outFile).writeAsStringSync(
                      jsonEncode({'status': 'success', 'assets': const []}),
                    );
                  }
                },
              ),
        ),
      );

      expect(built.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(built.application.path, endsWith('.3dsx'));
    });

    test('rejects failure status from build and link hooks', () async {
      final pkg = createPackage('failing', buildHook: true, linkHook: true);
      final pkgCfg = writePackageConfig({'failing': pkg});
      final work1 = Directory(p.join(temp.path, 'work-fail-build'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work1,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(
            work1,
            (_) => {
              'status': 'failure',
              'failure_details': {'type': 'build'},
            },
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('failure'),
          ),
        ),
      );

      final work2 = Directory(p.join(temp.path, 'work-fail-link'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work2,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work2, (call) {
            if (call.scriptPath.endsWith('link.dart')) {
              return {
                'status': 'failure',
                'failure_details': {'type': 'infra'},
              };
            }
            return {'status': 'success', 'assets': const <Object>[]};
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('failure'),
          ),
        ),
      );
    });

    test(
      'rejects unknown target package and target without hook/link.dart',
      () async {
        final producer = createPackage('producer', buildHook: true);
        final plain = createPackage('plain');
        final pkgCfg = writePackageConfig({
          'producer': producer,
          'plain': plain,
        });

        for (final target in ['missing_pkg', 'plain']) {
          final work = Directory(p.join(temp.path, 'work-$target'))
            ..createSync(recursive: true);
          await expectLater(
            runCtrBuildHooks(
              sdk: sdk,
              toolchain: toolchain,
              packageConfig: pkgCfg,
              projectRoot: temp,
              nativeConfig: const CtrNativeConfig(),
              work: work,
              compilerWrapperExecutable: wrapperBin,
              runToolOutput: _validArmv6kReadelf,
              run: makeHookRunner(
                work,
                (_) => {
                  'assets_for_linking': {target: const <Object>[]},
                },
              ),
            ),
            throwsFormatException,
          );
        }
      },
    );

    test('rejects escaping code asset in assets_for_linking and unrouted '
        'cross-package file in link output', () async {
      final producer = createPackage('producer', buildHook: true);
      final consumer = createPackage('consumer', linkHook: true);
      final pkgCfg = writePackageConfig({
        'producer': producer,
        'consumer': consumer,
      });
      final outside = File(p.join(temp.path, 'outside.a'))
        ..writeAsStringSync('outside');
      final secretInProducer = File(p.join(producer.path, 'secret.a'))
        ..writeAsStringSync('secret');

      final work1 = Directory(p.join(temp.path, 'work-escape'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work1,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(
            work1,
            (_) => {
              'assets_for_linking': {
                'consumer': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:producer/escape.dart',
                      'file': outside.path,
                      'link_mode': {'type': 'static'},
                    },
                  },
                ],
              },
            },
          ),
        ),
        throwsFormatException,
      );

      final work2 = Directory(p.join(temp.path, 'work-unrouted'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work2,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work2, (call) {
            if (call.scriptPath.endsWith('link.dart')) {
              return {
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:consumer/steal.dart',
                      'file': secretInProducer.path,
                      'link_mode': {'type': 'static'},
                    },
                  },
                ],
              };
            }
            return {'assets': const <Object>[]};
          }),
        ),
        throwsFormatException,
      );
    });

    test(
      'rejects ARMv7 prebuilt and duplicate .so filename from link hook',
      () async {
        final producer = createPackage('producer', buildHook: true);
        final consumer = createPackage('consumer', linkHook: true);
        final pkgCfg = writePackageConfig({
          'producer': producer,
          'consumer': consumer,
        });
        final buildSo = File(p.join(producer.path, 'libdup.so'))
          ..writeAsStringSync('build-so');
        final linkSo = File(p.join(consumer.path, 'libdup.so'))
          ..writeAsStringSync('link-so');

        final work1 = Directory(p.join(temp.path, 'work-armv7'))
          ..createSync(recursive: true);
        await expectLater(
          runCtrBuildHooks(
            sdk: sdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: work1,
            compilerWrapperExecutable: wrapperBin,
            runToolOutput: _armv7Readelf,
            run: makeHookRunner(work1, (call) {
              if (call.scriptPath.endsWith('link.dart')) {
                return {
                  'assets': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:consumer/bad.dart',
                        'file': linkSo.path,
                        'link_mode': {'type': 'dynamic_loading_bundle'},
                      },
                    },
                  ],
                };
              }
              return {'assets': const <Object>[]};
            }),
          ),
          throwsFormatException,
        );

        final work2 = Directory(p.join(temp.path, 'work-dup-so'))
          ..createSync(recursive: true);
        await expectLater(
          runCtrBuildHooks(
            sdk: sdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: work2,
            compilerWrapperExecutable: wrapperBin,
            runToolOutput: _validArmv6kReadelf,
            run: makeHookRunner(work2, (call) {
              if (call.scriptPath.endsWith('build.dart')) {
                return {
                  'assets': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:producer/dup.dart',
                        'file': buildSo.path,
                        'link_mode': {'type': 'dynamic_loading_bundle'},
                      },
                    },
                  ],
                };
              }
              return {
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:consumer/dup.dart',
                      'file': linkSo.path,
                      'link_mode': {'type': 'dynamic_loading_bundle'},
                    },
                  },
                ],
              };
            }),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('libdup.so'),
            ),
          ),
        );
      },
    );

    test(
      'rejects symlinked hook/link.dart and symlinked routed code asset',
      () async {
        final pkg = createPackage('sympkg', buildHook: true);
        final target = File(p.join(temp.path, 'real_link.dart'))
          ..writeAsStringSync('// real\n');
        final linkPath = p.join(pkg.path, 'hook', 'link.dart');
        var linkCreated = false;
        try {
          Link(linkPath).createSync(target.path);
          linkCreated = true;
        } on FileSystemException {
          // OS policy forbids symlinks.
        }
        if (!linkCreated) return;

        final pkgCfg = writePackageConfig({'sympkg': pkg});
        final work1 = Directory(p.join(temp.path, 'work-sym-hook'))
          ..createSync(recursive: true);
        await expectLater(
          runCtrBuildHooks(
            sdk: sdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: work1,
            compilerWrapperExecutable: wrapperBin,
            runToolOutput: _validArmv6kReadelf,
            run: makeHookRunner(work1, (_) => {'assets': const <Object>[]}),
          ),
          throwsFormatException,
        );

        Link(linkPath).deleteSync();
        File(linkPath).writeAsStringSync('// real link\n');
        final realAsset = File(p.join(temp.path, 'real.a'))
          ..writeAsStringSync('real');
        final assetLink = p.join(pkg.path, 'sym.a');
        Link(assetLink).createSync(realAsset.path);
        final work2 = Directory(p.join(temp.path, 'work-sym-asset'))
          ..createSync(recursive: true);
        await expectLater(
          runCtrBuildHooks(
            sdk: sdk,
            toolchain: toolchain,
            packageConfig: pkgCfg,
            projectRoot: temp,
            nativeConfig: const CtrNativeConfig(),
            work: work2,
            compilerWrapperExecutable: wrapperBin,
            runToolOutput: _validArmv6kReadelf,
            run: makeHookRunner(
              work2,
              (_) => {
                'assets_for_linking': {
                  'sympkg': [
                    {
                      'type': 'code_assets/code',
                      'encoding': {
                        'id': 'package:sympkg/sym.dart',
                        'file': assetLink,
                        'link_mode': {'type': 'static'},
                      },
                    },
                  ],
                },
              },
            ),
          ),
          throwsFormatException,
        );
      },
    );

    test('rejects non-empty assets_for_linking, oversized .so, '
        'case-insensitive .so collisions, and duplicate asset IDs', () async {
      final producer = createPackage('producer', buildHook: true);
      final consumer = createPackage('consumer', linkHook: true);
      final pkgCfg = writePackageConfig({
        'producer': producer,
        'consumer': consumer,
      });

      // 1. Non-empty assets_for_linking from link hook.
      final work1 = Directory(p.join(temp.path, 'work-link-route'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work1,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work1, (call) {
            if (call.scriptPath.endsWith('link.dart')) {
              return {
                'assets_for_linking': {'consumer': const <Object>[]},
              };
            }
            return {'assets': const <Object>[]};
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('assets_for_linking'),
          ),
        ),
      );

      // 2. Oversized .so from link hook.
      final bigSo = File(p.join(consumer.path, 'libbig.so'));
      final raf = bigSo.openSync(mode: FileMode.write);
      try {
        raf.truncateSync(ctrMaxSharedObjectBytes + 1);
      } finally {
        raf.closeSync();
      }
      final work2 = Directory(p.join(temp.path, 'work-big-so'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work2,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work2, (call) {
            if (call.scriptPath.endsWith('link.dart')) {
              return {
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:consumer/big.dart',
                      'file': bigSo.path,
                      'link_mode': {'type': 'dynamic_loading_bundle'},
                    },
                  },
                ],
              };
            }
            return {'assets': const <Object>[]};
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('$ctrMaxSharedObjectBytes'),
          ),
        ),
      );

      // 3. Case-insensitive .so collision (FAT32).
      final upperSo = File(p.join(producer.path, 'libCase.so'))
        ..writeAsStringSync('upper');
      final lowerSo = File(p.join(consumer.path, 'libcase.so'))
        ..writeAsStringSync('lower');
      final work3 = Directory(p.join(temp.path, 'work-case-so'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work3,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work3, (call) {
            if (call.scriptPath.endsWith('build.dart')) {
              return {
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:producer/case.dart',
                      'file': upperSo.path,
                      'link_mode': {'type': 'dynamic_loading_bundle'},
                    },
                  },
                ],
              };
            }
            return {
              'assets': [
                {
                  'type': 'code_assets/code',
                  'encoding': {
                    'id': 'package:consumer/case.dart',
                    'file': lowerSo.path,
                    'link_mode': {'type': 'dynamic_loading_bundle'},
                  },
                },
              ],
            };
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('libcase.so'),
          ),
        ),
      );

      // 4. Duplicate asset.id across build and link hooks.
      final archiveA = File(p.join(producer.path, 'liba.a'))
        ..writeAsStringSync('a');
      final archiveB = File(p.join(consumer.path, 'libb.a'))
        ..writeAsStringSync('b');
      final work4 = Directory(p.join(temp.path, 'work-dup-id'))
        ..createSync(recursive: true);
      await expectLater(
        runCtrBuildHooks(
          sdk: sdk,
          toolchain: toolchain,
          packageConfig: pkgCfg,
          projectRoot: temp,
          nativeConfig: const CtrNativeConfig(),
          work: work4,
          compilerWrapperExecutable: wrapperBin,
          runToolOutput: _validArmv6kReadelf,
          run: makeHookRunner(work4, (call) {
            if (call.scriptPath.endsWith('build.dart')) {
              return {
                'assets': [
                  {
                    'type': 'code_assets/code',
                    'encoding': {
                      'id': 'package:shared/dup.dart',
                      'file': archiveA.path,
                      'link_mode': {'type': 'static'},
                    },
                  },
                ],
              };
            }
            return {
              'assets': [
                {
                  'type': 'code_assets/code',
                  'encoding': {
                    'id': 'package:shared/dup.dart',
                    'file': archiveB.path,
                    'link_mode': {'type': 'static'},
                  },
                },
              ],
            };
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('package:shared/dup.dart'),
          ),
        ),
      );
    });
  });
}
