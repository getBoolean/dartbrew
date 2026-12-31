import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/commands/compile.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:dartbrew/src/targets/ctr/project_pubspec.dart';
import 'package:dartbrew/src/targets/ctr/romfs_package_config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/fake_sdk.dart';
import '../../support/test_folder.dart';

/// Independent RomFS Level 3 reader for inspecting built 3DSX payloads.
Uint8List? _readRomfsFileFrom3dsx(Uint8List binary, String targetPath) {
  final header = ByteData.sublistView(binary);
  final headerSize = header.getUint16(4, Endian.little);
  if (headerSize < 44) return null;
  final romfsOffset = header.getUint32(40, Endian.little);
  if (romfsOffset == 0) return null;
  final bytes = Uint8List.sublistView(binary, romfsOffset);
  final data = ByteData.sublistView(bytes);
  final dirHashOffset = data.getUint32(0x04, Endian.little);
  final dirHashSize = data.getUint32(0x08, Endian.little);
  final dirMetaOffset = data.getUint32(0x0c, Endian.little);
  final fileHashOffset = data.getUint32(0x14, Endian.little);
  final fileHashSize = data.getUint32(0x18, Endian.little);
  final fileMetaOffset = data.getUint32(0x1c, Endian.little);
  final fileDataOffset = data.getUint32(0x24, Endian.little);

  int hash(int parentOffset, String name) {
    var h = (parentOffset ^ 123456789) & 0xffffffff;
    for (final unit in name.codeUnits) {
      h = (((h >>> 5) | (h << 27)) & 0xffffffff) ^ unit;
    }
    return h;
  }

  String utf16(int offset, int byteLength) => String.fromCharCodes([
    for (var i = 0; i < byteLength; i += 2)
      data.getUint16(offset + i, Endian.little),
  ]);

  final parts = targetPath.split('/');
  var dirOffset = 0;
  for (final segment in parts.sublist(0, parts.length - 1)) {
    final buckets = dirHashSize ~/ 4;
    var cursor = data.getUint32(
      dirHashOffset + (hash(dirOffset, segment) % buckets) * 4,
      Endian.little,
    );
    int? found;
    while (cursor != 0xffffffff) {
      final base = dirMetaOffset + cursor;
      final parent = data.getUint32(base + 0x00, Endian.little);
      final next = data.getUint32(base + 0x10, Endian.little);
      final nameLen = data.getUint32(base + 0x14, Endian.little);
      if (parent == dirOffset && utf16(base + 0x18, nameLen) == segment) {
        found = cursor;
        break;
      }
      cursor = next;
    }
    if (found == null) return null;
    dirOffset = found;
  }

  final fileName = parts.last;
  final buckets = fileHashSize ~/ 4;
  var cursor = data.getUint32(
    fileHashOffset + (hash(dirOffset, fileName) % buckets) * 4,
    Endian.little,
  );
  while (cursor != 0xffffffff) {
    final base = fileMetaOffset + cursor;
    final parent = data.getUint32(base + 0x00, Endian.little);
    final dataOffset = data.getUint64(base + 0x08, Endian.little);
    final dataSize = data.getUint64(base + 0x10, Endian.little);
    final next = data.getUint32(base + 0x18, Endian.little);
    final nameLen = data.getUint32(base + 0x1c, Endian.little);
    if (parent == dirOffset && utf16(base + 0x20, nameLen) == fileName) {
      final start = fileDataOffset + dataOffset;
      return Uint8List.sublistView(bytes, start, start + dataSize);
    }
    cursor = next;
  }
  return null;
}

({Directory owner, Directory project, Directory externalPkg, File entry})
_createProject({String pubspecExtra = ''}) {
  final owner = Directory(
    testFolder('pkg-cfg-romfs-').resolveSymbolicLinksSync(),
  );
  final project = Directory(p.join(owner.path, 'project'))..createSync();
  final helper = Directory(p.join(project.path, 'packages', 'helper'))
    ..createSync(recursive: true);
  File(
    p.join(helper.path, 'pubspec.yaml'),
  ).writeAsStringSync('name: helper\nversion: 1.0.0\n');
  final externalPkg = Directory(p.join(owner.path, 'pub_cache', 'ext_pkg'))
    ..createSync(recursive: true);
  File(
    p.join(externalPkg.path, 'pubspec.yaml'),
  ).writeAsStringSync('name: ext_pkg\nversion: 1.0.0\n');

  File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
    'name: demo_app\n'
    'environment:\n'
    '  sdk: ">=3.11.0 <4.0.0"\n'
    'dependencies:\n'
    '  helper:\n'
    '    path: packages/helper\n'
    '  ext_pkg:\n'
    '    path: ../pub_cache/ext_pkg\n'
    '$pubspecExtra',
  );
  final entry = File(p.join(project.path, 'main.dart'))
    ..writeAsStringSync('void main() {}');

  writeFreshPackageManifests(
    project.path,
    packageName: 'demo_app',
    extraPackages: {'helper': helper.path, 'ext_pkg': externalPkg.path},
  );
  return (
    owner: owner,
    project: project,
    externalPkg: externalPkg,
    entry: entry,
  );
}

Future<int> _runCompile(FakeSdk sdk, List<String> args) async {
  final controller = StreamController<List<int>>();
  final sink = IOSink(controller);
  final drained = controller.stream.drain<void>();
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      CompileCommand(
        environment: sdk.environment,
        start: startBuildStub,
        out: sink,
      ),
    );
  try {
    return (await runner.run(['compile', '--sdk', sdk.root.path, ...args]))!;
  } finally {
    await sink.close();
    await drained;
  }
}

Future<CtrBuild> _buildApp({
  required FakeSdk sdk,
  required Directory owner,
  required Directory project,
  required File entry,
  BuildMode mode = BuildMode.jit,
  bool allowSplitJit = false,
  BuildOptions buildOptions = const BuildOptions(),
}) async {
  final loadedSdk = await NativeSdk.load(sdk.root.path);
  final work = Directory(p.join(owner.path, 'work'))..createSync();
  return buildCtrApplication(
    CtrBuildRequest(
      sdk: loadedSdk,
      project: project.path,
      entry: entry.path,
      mode: mode,
      fixture: 'demo_app',
      work: work,
      application: File(p.join(owner.path, 'app.3dsx')),
      allowSplitJit: allowSplitJit,
      buildOptions: buildOptions,
      environment: sdk.environment,
      start: startDepfileBuildStub,
    ),
  );
}

void main() {
  test('does not bundle package_config.json by default', () async {
    final sdk = ctrBuildSdk();
    final fixture = _createProject();
    final output = p.join(fixture.owner.path, 'out');
    expect(await _runCompile(sdk, ['--output', output, fixture.entry.path]), 0);
    final binary = File(p.join(output, 'application.3dsx')).readAsBytesSync();
    expect(_readRomfsFileFrom3dsx(binary, ctrRomfsPackageConfigPath), isNull);
  });

  test(
    'bundles deterministic host-path-free package_config.json via pubspec and '
    'honors CLI overrides',
    () async {
      final sdk = ctrBuildSdk();
      final fixture = _createProject(
        pubspecExtra: 'dartbrew:\n  bundle_package_config: true\n',
      );
      final configFile = File(
        p.join(fixture.project.path, '.dart_tool', 'package_config.json'),
      );
      final helperPath = p.join(fixture.project.path, 'packages', 'helper');
      configFile.writeAsStringSync(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {
              'name': 'ext_pkg',
              'rootUri': Uri.directory(fixture.externalPkg.path).toString(),
              'packageUri': 'lib/',
              'languageVersion': '3.5',
            },
            {
              'name': 'helper',
              'rootUri': Uri.directory(helperPath).toString(),
              'packageUri': './lib',
              'languageVersion': '3.6',
            },
            {
              'name': 'demo_app',
              'rootUri': Uri.directory(fixture.project.path).toString(),
              'packageUri': 'lib/',
              'languageVersion': '3.11',
            },
          ],
        }),
      );

      final pubspecOut = p.join(fixture.owner.path, 'out-pubspec');
      expect(
        await _runCompile(sdk, ['--output', pubspecOut, fixture.entry.path]),
        0,
      );
      final pubspecBinary = File(
        p.join(pubspecOut, 'application.3dsx'),
      ).readAsBytesSync();
      final embeddedBytes = _readRomfsFileFrom3dsx(
        pubspecBinary,
        ctrRomfsPackageConfigPath,
      );
      expect(embeddedBytes, isNotNull);
      final embeddedText = utf8.decode(embeddedBytes!);
      expect(embeddedText, isNot(contains(fixture.owner.path)));
      expect(embeddedText, isNot(contains(fixture.project.path)));
      expect(embeddedText, isNot(contains('file://')));
      expect(
        jsonDecode(embeddedText),
        equals({
          'configVersion': 2,
          'packages': [
            {
              'name': 'demo_app',
              'rootUri': 'romfs:/',
              'packageUri': 'lib/',
              'languageVersion': '3.11',
            },
            {
              'name': 'helper',
              'rootUri': 'romfs:/packages/helper/',
              'packageUri': 'lib/',
              'languageVersion': '3.6',
            },
          ],
        }),
      );

      // Deterministic across repeated generation.
      expect(
        sha256
            .convert(
              generateRomfsPackageConfig(
                packageConfigFile: configFile,
                projectRoot: fixture.project.path,
              ),
            )
            .toString(),
        sha256.convert(embeddedBytes).toString(),
      );

      // --no-bundle-package-config overrides pubspec true.
      final disabledOut = p.join(fixture.owner.path, 'out-disabled');
      expect(
        await _runCompile(sdk, [
          '--no-bundle-package-config',
          '--output',
          disabledOut,
          fixture.entry.path,
        ]),
        0,
      );
      final disabledBinary = File(
        p.join(disabledOut, 'application.3dsx'),
      ).readAsBytesSync();
      expect(
        _readRomfsFileFrom3dsx(disabledBinary, ctrRomfsPackageConfigPath),
        isNull,
      );

      // --bundle-package-config overrides pubspec false.
      final optOffFixture = _createProject(
        pubspecExtra: 'dartbrew:\n  bundle_package_config: false\n',
      );
      final enabledOut = p.join(optOffFixture.owner.path, 'out-enabled');
      expect(
        await _runCompile(sdk, [
          '--bundle-package-config',
          '--output',
          enabledOut,
          optOffFixture.entry.path,
        ]),
        0,
      );
      final enabledBinary = File(
        p.join(enabledOut, 'application.3dsx'),
      ).readAsBytesSync();
      expect(
        _readRomfsFileFrom3dsx(enabledBinary, ctrRomfsPackageConfigPath),
        isNotNull,
      );
    },
  );

  test('disables split-JIT when bundle_package_config is enabled', () async {
    final sdk = ctrBuildSdk();
    final fixture = _createProject(
      pubspecExtra: 'dartbrew:\n  bundle_package_config: true\n',
    );
    final build = await _buildApp(
      sdk: sdk,
      owner: fixture.owner,
      project: fixture.project,
      entry: fixture.entry,
      mode: BuildMode.jit,
      allowSplitJit: true,
    );
    expect(build.launchArtifact, isA<EmbeddedAppArtifact>());
    expect(build.romfsSha256, isNotNull);
    expect(
      _readRomfsFileFrom3dsx(build.artifact, ctrRomfsPackageConfigPath),
      isNotNull,
    );
  });

  test(
    'rejects compile kernel --bundle-package-config with UsageException',
    () async {
      final sdk = ctrBuildSdk();
      final fixture = _createProject();
      final outKernel = p.join(fixture.owner.path, 'child.dill');
      await expectLater(
        _runCompile(sdk, [
          'kernel',
          '--bundle-package-config',
          '--output',
          outKernel,
          fixture.entry.path,
        ]),
        throwsA(isA<UsageException>()),
      );
    },
  );

  test(
    'rejects non-boolean dartbrew.bundle_package_config in pubspec.yaml',
    () {
      final fixture = _createProject(
        pubspecExtra: 'dartbrew:\n  bundle_package_config: "yes"\n',
      );
      expect(
        () => readBundlePackageConfig(fixture.project.path),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test('rejects RomFS collisions (exact, case-only, file-vs-dir)', () async {
    final sdk = ctrBuildSdk();

    Future<void> expectCollision(
      String label,
      void Function(Directory project) createAsset,
      String assetDecl, {
      bool useExternalPackagesPath = false,
    }) async {
      final fixture = _createProject(
        pubspecExtra:
            'dartbrew:\n'
            '  bundle_package_config: true\n'
            '  assets:\n'
            '    - $assetDecl\n',
      );
      String? packagesPath;
      if (useExternalPackagesPath) {
        final extConfig = File(
          p.join(fixture.owner.path, 'explicit_package_config.json'),
        );
        File(
          p.join(fixture.project.path, '.dart_tool', 'package_config.json'),
        ).copySync(extConfig.path);
        packagesPath = extConfig.path;
      }
      createAsset(fixture.project);
      await expectLater(
        _buildApp(
          sdk: sdk,
          owner: fixture.owner,
          project: fixture.project,
          entry: fixture.entry,
          buildOptions: BuildOptions(packagesPath: packagesPath),
        ),
        throwsA(isA<FormatException>()),
        reason: label,
      );
    }

    await expectCollision('exact file collision', (project) {
      // Already exists from writeFreshPackageManifests.
    }, '.dart_tool/package_config.json');
    await expectCollision('case-only directory collision', (project) {
      final dir = Directory(p.join(project.path, '.DART_TOOL'));
      if (!dir.existsSync()) dir.createSync();
      File(p.join(dir.path, 'note.txt')).writeAsStringSync('x');
    }, '.DART_TOOL');
    await expectCollision(
      'file-vs-directory collision on .dart_tool/package_config.json',
      (project) {
        File(
          p.join(project.path, '.dart_tool', 'package_config.json'),
        ).deleteSync();
        Directory(
          p.join(project.path, '.dart_tool', 'package_config.json'),
        ).createSync();
      },
      '.dart_tool',
      useExternalPackagesPath: true,
    );
    await expectCollision(
      'file-vs-directory collision on .dart_tool',
      (project) {
        Directory(
          p.join(project.path, '.dart_tool'),
        ).deleteSync(recursive: true);
        File(p.join(project.path, '.dart_tool')).writeAsStringSync('file');
      },
      '.dart_tool',
      useExternalPackagesPath: true,
    );
  });

  test('rejects oversized config, zero local packages, invalid packageUri, and '
      'missing package_config.json', () async {
    final fixture = _createProject();
    final configFile = File(
      p.join(fixture.project.path, '.dart_tool', 'package_config.json'),
    );

    // Zero project-local packages.
    configFile.writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'ext_pkg',
            'rootUri': Uri.directory(fixture.externalPkg.path).toString(),
          },
        ],
      }),
    );
    expect(
      () => generateRomfsPackageConfig(
        packageConfigFile: configFile,
        projectRoot: fixture.project.path,
      ),
      throwsA(isA<FormatException>()),
    );

    // Oversized (> 256 KiB).
    final many = [
      {
        'name': 'demo_app',
        'rootUri': Uri.directory(fixture.project.path).toString(),
      },
      for (var i = 0; i < 4000; i++)
        {
          'name': 'pkg_$i',
          'rootUri': Uri.directory(
            p.join(fixture.project.path, 'packages', 'helper'),
          ).toString(),
          'packageUri': 'lib/',
        },
    ];
    configFile.writeAsStringSync(
      jsonEncode({'configVersion': 2, 'packages': many}),
    );
    expect(
      () => generateRomfsPackageConfig(
        packageConfigFile: configFile,
        projectRoot: fixture.project.path,
      ),
      throwsA(isA<FormatException>()),
    );

    // Invalid packageUri containing traversal or percent-encoded hazards.
    for (final badPackageUri in <Object>[
      '../escape/',
      '%2e%2e/',
      'lib/%2e%2e/%2e%2e/',
      'a%2fb/',
      'a%5cb/',
      'a%00b/',
      'lib%ZZ/',
      123,
    ]) {
      configFile.writeAsStringSync(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {
              'name': 'demo_app',
              'rootUri': Uri.directory(fixture.project.path).toString(),
              'packageUri': badPackageUri,
            },
          ],
        }),
      );
      expect(
        () => generateRomfsPackageConfig(
          packageConfigFile: configFile,
          projectRoot: fixture.project.path,
        ),
        throwsA(isA<FormatException>()),
        reason: 'expected FormatException for packageUri=$badPackageUri',
      );
    }

    // Missing package_config.json via explicit path fails loudly.
    final sdk = ctrBuildSdk();
    final missingPath = p.join(fixture.owner.path, 'missing_config.json');
    await expectLater(
      _buildApp(
        sdk: sdk,
        owner: fixture.owner,
        project: fixture.project,
        entry: fixture.entry,
        buildOptions: BuildOptions(
          packagesPath: missingPath,
          bundlePackageConfig: true,
        ),
      ),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('rejects symlinked project-local package directory', () {
    final fixture = _createProject();
    final helperPath = p.join(fixture.project.path, 'packages', 'helper');
    final linkPath = p.join(fixture.project.path, 'packages', 'linked_pkg');
    try {
      Link(linkPath).createSync(helperPath);
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      markTestSkipped('Host does not permit creating symbolic links.');
      return;
    }
    final configFile = File(
      p.join(fixture.project.path, '.dart_tool', 'package_config.json'),
    );
    configFile.writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'demo_app',
            'rootUri': Uri.directory(fixture.project.path).toString(),
          },
          {'name': 'linked_pkg', 'rootUri': Uri.directory(linkPath).toString()},
        ],
      }),
    );
    expect(
      () => generateRomfsPackageConfig(
        packageConfigFile: configFile,
        projectRoot: fixture.project.path,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });
}
