import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/commands/compile.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:dartbrew/src/targets/ctr/project_pubspec.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

/// A project directory with `main.dart` inside a temporary owner directory.
class _Project {
  final Directory owner;
  final String root;
  final String entry;
  _Project(this.owner, this.root, this.entry);
  String get output => p.join(owner.path, 'output');
}

_Project _project({String? pubspec}) {
  // The CLI resolves symlinks in the project path (macOS's TMPDIR is
  // /var/folders/..., a symlink to /private/var/...), so expectations must too.
  final owner = Directory(
    testFolder('dartbrew-compile-').resolveSymbolicLinksSync(),
  );
  final root = Directory(p.join(owner.path, 'project'))..createSync();
  if (pubspec != null) {
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  }
  final entry = File(p.join(root.path, 'main.dart'))
    ..writeAsStringSync('void main() {}');
  return _Project(owner, root.path, entry.path);
}

/// Runs `compile` with stub tools and returns its standard output.
Future<String> _compile(FakeSdk sdk, List<String> args) async {
  final controller = StreamController<List<int>>();
  final text = utf8.decodeStream(controller.stream);
  final out = IOSink(controller);
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      CompileCommand(
        environment: sdk.environment,
        start: startBuildStub,
        out: out,
      ),
    );
  try {
    expect(await runner.run(['compile', '--sdk', sdk.root.path, ...args]), 0);
  } finally {
    await out.close();
  }
  return text;
}

List<String> _stages(String output) => [
  for (final command
      in jsonDecode(
            File(p.join(output, 'work/commands.json')).readAsStringSync(),
          )
          as List)
    (command as Map)['stage'] as String,
];

Map<String, Object?> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;

void main() {
  test('metadata assembly has exactly the native Program fields', () {
    final assembly = programAssembly('jit', 'app', 'a' * 64, 'b' * 64, 123);
    expect(assembly, contains('.word 0, 0, ctr_kernel, 123'));
    expect(assembly, contains('.word 0\n.size ctr_program, 36'));
    expect(
      assembly,
      contains('.word ctr_fixture, ctr_mode, ctr_compatibility, ctr_build_id'),
    );
    final withAssets = programAssembly(
      'aot',
      'app',
      'a' * 64,
      'b' * 64,
      0,
      hasRomfs: true,
    );
    expect(withAssets, contains('.word 1\n.size ctr_program, 36'));
    final withAsserts = programAssembly(
      'aot',
      'app',
      'a' * 64,
      'b' * 64,
      0,
      enableAsserts: true,
    );
    expect(withAsserts, contains('.word 2\n.size ctr_program, 36'));
    final withBoth = programAssembly(
      'aot',
      'app',
      'a' * 64,
      'b' * 64,
      0,
      hasRomfs: true,
      enableAsserts: true,
    );
    expect(withBoth, contains('.word 3\n.size ctr_program, 36'));
  });

  test(
    'without --project-directory the nearest pubspec owns the entry',
    () async {
      final project = _project(pubspec: 'name: snake\n');
      final bin = Directory(p.join(project.root, 'bin'))..createSync();
      final entry = File(p.join(bin.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final sdk = ctrBuildSdk();
      await _compile(sdk, ['-o', project.output, entry.path]);
      expect(_stages(project.output).first, 'packages');
      expect(_json(p.join(project.output, 'run.json'))['fixture'], 'snake');
    },
  );

  test('missing SDK cannot modify the project or output', () async {
    final project = _project();
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(CompileCommand());
    await expectLater(
      runner.run([
        'compile',
        project.entry,
        '--sdk',
        p.join(project.owner.path, 'missing'),
        '--output',
        project.output,
      ]),
      throwsA(isA<FileSystemException>()),
    );
    expect(File(project.entry).readAsStringSync(), 'void main() {}');
    expect(project.owner.listSync().map((f) => f.path), [project.root]);
  });

  test('aot runs every stage in order and stages the SD card', () async {
    final sdk = ctrBuildSdk();
    final project = _project(pubspec: 'name: hello_app\n');
    final message = await _compile(sdk, [
      '--mode',
      'aot',
      '-o',
      project.output,
      project.entry,
    ]);
    final output = project.output;
    expect(_stages(output), [
      'packages',
      'kernel',
      'snapshot',
      'assemble-payload',
      'assemble-program',
      'link',
    ]);
    for (final stage in _stages(output)) {
      expect(File(p.join(output, 'work/$stage.log')).existsSync(), isTrue);
    }
    final application = File(p.join(output, 'application.3dsx'));
    expect(application.readAsBytesSync().sublist(0, 4), utf8.encode('3DSX'));
    final artifactSha = sha256
        .convert(application.readAsBytesSync())
        .toString();

    final artifact = _json(p.join(output, 'artifact.json'));
    final sdkHash = sha256
        .convert(File(p.join(sdk.root.path, 'sdk.json')).readAsBytesSync())
        .toString();
    final payloadHash = sha256
        .convert(File(p.join(output, 'work/payload.S')).readAsBytesSync())
        .toString();
    expect(artifact, {
      'schema': 1,
      'scope': 'compile-link-package-only',
      'fixture': 'hello_app',
      'mode': 'aot',
      'compatibility': 'a' * 64,
      'build_id': sha256
          .convert(
            utf8.encode(jsonEncode([sdkHash, 'aot', 'hello_app', payloadHash])),
          )
          .toString(),
      'artifact_sha256': artifactSha,
      'payload_sha256': payloadHash,
      'elf_sha256': sha256
          .convert(
            File(p.join(output, 'work/application.elf')).readAsBytesSync(),
          )
          .toString(),
      'sdk_head': 'head',
      'sdk_manifest_sha256': sdkHash,
    });

    final run = _json(p.join(output, 'run.json'));
    final runId = run['run_id'] as String;
    expect(runId, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(run, {
      'schema': 1,
      'run_id': runId,
      'fixture': 'hello_app',
      'mode': 'aot',
      'compatibility': 'a' * 64,
      'artifact_sha256': artifactSha,
      'build_id': artifact['build_id'],
      'environment': 'hardware',
    });
    expect(
      File(p.join(output, 'SDROOT/ctr-runtime-run.cfg')).readAsStringSync(),
      run.entries.map((e) => '${e.key}=${e.value}\n').join(),
    );
    final app = 'ctr-dart-aot-${runId.substring(0, 8)}';
    final appDirectory = p.join(output, 'SDROOT/3ds', app);
    expect(
      File(p.join(appDirectory, '$app.3dsx')).readAsBytesSync(),
      application.readAsBytesSync(),
    );
    expect(
      File(p.join(appDirectory, 'notices/LICENSE.txt')).readAsStringSync(),
      'notices/LICENSE.txt',
    );

    expect(message, contains(application.path));
    expect(message, contains('application.3dsx'));
    expect(message, contains('SDROOT'));
    expect(message.replaceAll('.3dsx', ''), isNot(contains('3DS')));
  });

  test('jit skips the snapshot stage and embeds the kernel', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    await _compile(sdk, ['--mode', 'jit', '-o', project.output, project.entry]);
    expect(_stages(project.output), [
      'kernel',
      'assemble-payload',
      'assemble-program',
      'link',
    ]);
    expect(sdk.calls('snapshot'), isEmpty);
    expect(sdk.calls('kernel').single, isNot(contains('--aot')));
    expect(
      File(p.join(project.output, 'work/payload.S')).readAsStringSync(),
      contains('.incbin "application.dill"'),
    );
    expect(_json(p.join(project.output, 'artifact.json'))['mode'], 'jit');
  });

  for (final mode in ['aot', 'jit']) {
    test(
      '$mode links the dart:io archive ahead of the runtime archive',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        await _compile(sdk, [
          '--mode',
          mode,
          '-o',
          project.output,
          project.entry,
        ]);
        final link = [
          for (final argument in sdk.calls('ld').single)
            argument.replaceAll(r'\', '/'),
        ];
        int position(String suffix) =>
            link.indexWhere((a) => a.endsWith(suffix));
        final io = position('/io.a');
        // The launcher objects call into the I/O layer, which calls the VM.
        expect(io, greaterThan(position('/work/payload.o')));
        expect(io, lessThan(position('/runtime.a')));
      },
    );
  }

  test(
    'link failure names the installed and qualified package versions',
    () async {
      final sdk = ctrBuildSdk();
      final linker = File(p.join(sdk.root.path, 'tools', 'ld.dart'));
      linker.writeAsStringSync(
        linker.readAsStringSync().replaceFirst(
          'exitCode = 0;',
          'exitCode = 42;',
        ),
      );
      final project = _project();
      await expectLater(
        _compile(sdk, ['-o', project.output, project.entry]),
        throwsA(
          isA<ProcessException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Installed: devkitARM r68-1, libctru 2.7.1-1'),
              contains('Qualified: devkitARM r68-1, libctru 2.7.0-1'),
              contains('Update dartbrew or devkitPro'),
            ),
          ),
        ),
      );
    },
  );

  group('SDK verification', () {
    test('ignores a modified asset the build does not read', () async {
      final sdk = ctrBuildSdk();
      File(p.join(sdk.root.path, 'bin', 'tool')).writeAsStringSync('changed');
      final project = _project();
      await _compile(sdk, ['-o', project.output, project.entry]);
      expect(
        File(p.join(project.output, 'application.3dsx')).existsSync(),
        isTrue,
      );
    });

    test('names a modified asset the build reads', () async {
      final sdk = ctrBuildSdk();
      File(
        p.join(sdk.root.path, 'native-src', 'io.cc'),
      ).writeAsStringSync('changed');
      final project = _project();
      await expectLater(
        _compile(sdk, ['-o', project.output, project.entry]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('SDK asset hash mismatch: native-src/io.cc'),
          ),
        ),
      );
    });

    test(
      'an SDK manifest without the compile plan exits 65 naming the key',
      () async {
        final sdk = ctrBuildSdk();
        sdk.editManifest((json) {
          (json['runtime']! as Map).remove('compile_plan');
        });
        final project = _project();
        final result = await Process.run(Platform.resolvedExecutable, [
          File('bin/dartbrew.dart').absolute.path,
          'compile',
          '--sdk',
          sdk.root.path,
          '-o',
          project.output,
          project.entry,
        ]);
        expect(result.exitCode, 65);
        expect(result.stderr, contains('runtime.compile_plan'));
        expect(
          (result.stderr as String).toLowerCase(),
          contains('update dartbrew'),
        );
        expect(Directory(project.output).existsSync(), isFalse);
      },
      // Starting the CLI from source in a fresh VM can exceed the default
      // 30 s under a fully loaded parallel run.
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });

  test('compiles AOT when no mode is given', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    await _compile(sdk, ['-o', project.output, project.entry]);
    expect(_stages(project.output), contains('snapshot'));
    expect(sdk.calls('kernel').single, contains('--aot'));
    expect(_json(p.join(project.output, 'artifact.json'))['mode'], 'aot');
  });

  test('without a pubspec skips packages and names the entry', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    await _compile(sdk, ['-o', project.output, project.entry]);
    expect(_stages(project.output), isNot(contains('packages')));
    expect(sdk.calls('dart'), isEmpty);
    expect(_json(p.join(project.output, 'run.json'))['fixture'], 'main');
  });

  test('the application carries the project title in its SMDH', () async {
    final sdk = ctrBuildSdk();
    final project = _project(pubspec: 'name: snake\ndescription: Eat.\n');
    await _compile(sdk, ['-o', project.output, project.entry]);
    final bytes = File(
      p.join(project.output, 'application.3dsx'),
    ).readAsBytesSync();
    final header = ByteData.sublistView(bytes);
    expect(header.getUint16(4, Endian.little), 44);
    final offset = header.getUint32(32, Endian.little);
    expect(utf8.decode(bytes.sublist(offset, offset + 4)), 'SMDH');
    // English short title.
    final title = offset + 8 + 0x200;
    expect(bytes.sublist(title, title + 12), [
      for (final unit in 'snake\x00'.codeUnits) ...[unit, 0],
    ]);
  });

  test('a missing icon fails before any stage runs', () async {
    final sdk = ctrBuildSdk();
    final project = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: icon.png\n',
    );
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        CompileCommand(environment: sdk.environment, start: startBuildStub),
      );
    await expectLater(
      runner.run([
        'compile',
        '--sdk',
        sdk.root.path,
        '-o',
        project.output,
        project.entry,
      ]),
      throwsA(
        isA<FileSystemException>().having(
          (e) => e.path,
          'path',
          endsWith('icon.png'),
        ),
      ),
    );
    expect(sdk.calls('dart'), isEmpty);
    expect(
      File(p.join(project.output, 'application.3dsx')).existsSync(),
      isFalse,
    );
  });

  group('RomFS assets', () {
    test(
      'packs declared assets and changes build_id without invalidating native cache',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project(
          pubspec:
              'name: asset_app\n'
              'dartbrew:\n'
              '  assets:\n'
              '    - data/\n',
        );
        final hello = File(p.join(project.root, 'data', 'hello.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('v1');
        final out1 = p.join(project.owner.path, 'out1');
        await _compile(sdk, ['-o', out1, project.entry]);

        final app1 = File(p.join(out1, 'application.3dsx')).readAsBytesSync();
        final header1 = ByteData.sublistView(app1);
        final smdhOffset = header1.getUint32(32, Endian.little);
        final smdhSize = header1.getUint32(36, Endian.little);
        final romfsOffset = header1.getUint32(40, Endian.little);
        expect(romfsOffset, smdhOffset + smdhSize);
        expect(
          ByteData.sublistView(app1, romfsOffset).getUint32(0, Endian.little),
          0x28,
        );
        expect(
          File(p.join(out1, 'work', 'program.S')).readAsStringSync(),
          contains('.word 1\n.size ctr_program, 36'),
        );
        final artifact1 = _json(p.join(out1, 'artifact.json'));
        final gccCallsAfterFirst = sdk.calls('gcc').length;
        final gxxCallsAfterFirst = sdk.calls('g++').length;

        // Change only one asset and rebuild; build_id and artifact_sha256 must
        // change while the cached native runtime is reused.
        hello.writeAsStringSync('v2-changed');
        final out2 = p.join(project.owner.path, 'out2');
        await _compile(sdk, ['-o', out2, project.entry]);
        final artifact2 = _json(p.join(out2, 'artifact.json'));
        expect(artifact2['build_id'], isNot(artifact1['build_id']));
        expect(
          artifact2['artifact_sha256'],
          isNot(artifact1['artifact_sha256']),
        );
        expect(sdk.calls('gcc').length, gccCallsAfterFirst);
        expect(sdk.calls('g++').length, gxxCallsAfterFirst);
      },
    );

    test(
      'empty assets list produces a byte-identical no-assets container',
      () async {
        final sdk = ctrBuildSdk();
        final plain = _project(pubspec: 'name: app\n');
        final empty = _project(pubspec: 'name: app\ndartbrew:\n  assets: []\n');
        await _compile(sdk, ['-o', plain.output, plain.entry]);
        await _compile(sdk, ['-o', empty.output, empty.entry]);
        final plainBytes = File(
          p.join(plain.output, 'application.3dsx'),
        ).readAsBytesSync();
        final emptyBytes = File(
          p.join(empty.output, 'application.3dsx'),
        ).readAsBytesSync();
        expect(emptyBytes, orderedEquals(plainBytes));
        expect(
          ByteData.sublistView(emptyBytes).getUint32(40, Endian.little),
          0,
        );
      },
    );

    test(
      'missing or escaping asset fails before any stage runs and publishes nothing',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project(
          pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/missing.txt\n',
        );
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            CompileCommand(environment: sdk.environment, start: startBuildStub),
          );
        await expectLater(
          runner.run([
            'compile',
            '--sdk',
            sdk.root.path,
            '-o',
            project.output,
            project.entry,
          ]),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('data/missing.txt'),
            ),
          ),
        );
        expect(sdk.calls('dart'), isEmpty);
        expect(sdk.calls('kernel'), isEmpty);
        expect(Directory(project.output).existsSync(), isFalse);
      },
    );
  });

  test('--offline is passed to pub get', () async {
    final sdk = ctrBuildSdk();
    final project = _project(pubspec: 'name: hello_app\n');
    await _compile(sdk, ['--offline', '-o', project.output, project.entry]);
    expect(sdk.calls('dart'), [
      ['pub', 'get', '--offline'],
    ]);
    expect(
      sdk.calls('kernel').single,
      contains(
        '--packages=${p.join(project.root, '.dart_tool', 'package_config.json')}',
      ),
    );

    final online = _project(pubspec: 'name: hello_app\n');
    await _compile(sdk, ['-o', online.output, online.entry]);
    expect(sdk.calls('dart').last, ['pub', 'get']);
  });

  test('the hidden --fixture option sets the identity token', () async {
    final sdk = ctrBuildSdk();
    final project = _project(pubspec: 'name: hello_app\n');
    await _compile(sdk, [
      '--fixture',
      'hello',
      '-o',
      project.output,
      project.entry,
    ]);
    expect(_json(p.join(project.output, 'run.json'))['fixture'], 'hello');
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        CompileCommand(environment: sdk.environment, start: startBuildStub),
      );
    expect(runner.commands['compile']!.usage, isNot(contains('--fixture')));
  });

  test('an existing output fails and stays untouched', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final owned = File(p.join(project.output, 'owner'))
      ..createSync(recursive: true)
      ..writeAsStringSync('keep');
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        CompileCommand(environment: sdk.environment, start: startBuildStub),
      );
    await expectLater(
      runner.run([
        'compile',
        '--sdk',
        sdk.root.path,
        '-o',
        project.output,
        project.entry,
      ]),
      throwsA(
        isA<FileSystemException>().having(
          (e) => e.message,
          'message',
          contains('Output already exists'),
        ),
      ),
    );
    expect(Directory(project.output).listSync().map((f) => f.path), [
      owned.path,
    ]);
    expect(owned.readAsStringSync(), 'keep');
    expect(sdk.calls('kernel'), isEmpty);
  });

  test('an entry outside the project is a usage error', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final other = Directory(p.join(project.owner.path, 'other'))..createSync();
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        CompileCommand(environment: sdk.environment, start: startBuildStub),
      );
    await expectLater(
      runner.run([
        'compile',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        other.path,
        '-o',
        project.output,
        project.entry,
      ]),
      throwsA(isA<UsageException>()),
    );
    expect(Directory(project.output).existsSync(), isFalse);
  });

  test('compile requires an entrypoint and an output', () async {
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(CompileCommand());
    await expectLater(
      runner.run(['compile', 'main.dart']),
      throwsA(isA<UsageException>()),
    );
    await expectLater(
      runner.run(['compile', '-o', 'out']),
      throwsA(isA<UsageException>()),
    );
  });

  test(
    'refuses --output inside the SDK even through a symlinked ancestor',
    () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final linkParent = testFolder('dartbrew-sdk-link-');
      final linkPath = p.join(linkParent.path, 'sdk-link');
      if (Platform.isWindows) {
        final result = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkPath,
          sdk.root.path,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } else {
        Link(linkPath).createSync(sdk.root.path);
      }
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          CompileCommand(environment: sdk.environment, start: startBuildStub),
        );
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '-o',
          p.join(linkPath, 'nested-out'),
          project.entry,
        ]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('outside the SDK'),
          ),
        ),
      );
      expect(
        Directory(p.join(sdk.root.path, 'nested-out')).existsSync(),
        isFalse,
      );
    },
  );

  test(
    'refuses to compile when .dart_tool is a symlink or junction outside the '
    'project',
    () async {
      final sdk = ctrBuildSdk();
      final project = _project(pubspec: 'name: snake\n');
      final outside = testFolder('dartbrew-outside-');
      final dartTool = p.join(project.root, '.dart_tool');
      if (Platform.isWindows) {
        final result = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          dartTool,
          outside.path,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } else {
        Link(dartTool).createSync(outside.path);
      }
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          CompileCommand(environment: sdk.environment, start: startBuildStub),
        );
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '-o',
          project.output,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(sdk.calls('dart'), isEmpty);
      expect(Directory(project.output).existsSync(), isFalse);
    },
  );

  test('refuses to compile when a pub workspace member has a symlinked '
      '.dart_tool or .dart_tool/pub descendant', () async {
    final sdk = ctrBuildSdk();
    final project = _project(pubspec: 'name: root_ws\nworkspace:\n  - sub\n');
    final sub = Directory(p.join(project.root, 'sub'))..createSync();
    File(
      p.join(sub.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: sub_pkg\nresolution: workspace\n');
    final outside = testFolder('dartbrew-ws-out-');
    final subDartTool = p.join(sub.path, '.dart_tool');
    if (Platform.isWindows) {
      final result = Process.runSync('cmd', [
        '/c',
        'mklink',
        '/J',
        subDartTool,
        outside.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } else {
      Link(subDartTool).createSync(outside.path);
    }
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        CompileCommand(environment: sdk.environment, start: startBuildStub),
      );
    await expectLater(
      runner.run([
        'compile',
        '--sdk',
        sdk.root.path,
        '-o',
        project.output,
        project.entry,
      ]),
      throwsA(isA<FileSystemException>()),
    );
    expect(sdk.calls('dart'), isEmpty);
    expect(Directory(project.output).existsSync(), isFalse);
  });

  test('validates nested enclosing workspaces, pubspec_overrides.yaml, and '
      'glob-matched nested workspace subdirectories', () {
    void linkDir(String linkPath, String targetPath) {
      if (Platform.isWindows) {
        final result = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkPath,
          targetPath,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } else {
        Link(linkPath).createSync(targetPath);
      }
    }

    // 1. Nested workspace root -> mid -> app via pubspec_overrides.yaml
    final nestedRoot = testFolder('dartbrew-ws-n-');
    final outside = testFolder('dartbrew-ws-ext-');
    File(
      p.join(nestedRoot.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: root\nworkspace:\n  - mid\n');
    linkDir(p.join(nestedRoot.path, '.dart_tool'), outside.path);
    final mid = Directory(p.join(nestedRoot.path, 'mid'))..createSync();
    File(p.join(mid.path, 'pubspec.yaml')).writeAsStringSync(
      'name: mid\nresolution: workspace\nworkspace:\n  - app\n',
    );
    final app = Directory(p.join(mid.path, 'app'))..createSync();
    File(p.join(app.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
    File(
      p.join(app.path, 'pubspec_overrides.yaml'),
    ).writeAsStringSync('resolution: workspace\n');
    expect(
      () => validateSafePubProject(app.path),
      throwsA(isA<FileSystemException>()),
    );

    // 2. Glob workspace matching nested symlink below a package directory
    final globRoot = testFolder('dartbrew-ws-g-');
    File(
      p.join(globRoot.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: glob_root\nworkspace:\n  - "packages/**"\n');
    final pkgA = Directory(p.join(globRoot.path, 'packages', 'a'))
      ..createSync(recursive: true);
    File(
      p.join(pkgA.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: a\nresolution: workspace\n');
    linkDir(p.join(pkgA.path, 'example'), outside.path);
    expect(
      () => validateSafePubProject(globRoot.path),
      throwsA(isA<FileSystemException>()),
    );

    // 3. Orphan pubspec_overrides.yaml in intermediate folder cannot mask
    // an enclosing workspace root.
    final orphanRoot = testFolder('dartbrew-ws-o-');
    File(
      p.join(orphanRoot.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: root\nworkspace:\n  - packages/app\n');
    linkDir(p.join(orphanRoot.path, '.dart_tool'), outside.path);
    final orphanPackages = Directory(p.join(orphanRoot.path, 'packages'))
      ..createSync();
    File(
      p.join(orphanPackages.path, 'pubspec_overrides.yaml'),
    ).writeAsStringSync('workspace: []\n');
    final orphanApp = Directory(p.join(orphanPackages.path, 'app'))
      ..createSync();
    File(
      p.join(orphanApp.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: app\nresolution: workspace\n');
    expect(
      () => validateSafePubProject(orphanApp.path),
      throwsA(isA<FileSystemException>()),
    );

    // 4. Backslash, brace, and character-class workspace glob entries are
    // rejected so glob flattening cannot synthesize ".." or absolute paths.
    for (final bad in [
      r'packages/s\ub',
      'packages/[.][.]/victim',
      'packages/{../victim,a/b}',
      '{/tmp/outside,a/b}',
    ]) {
      final badRoot = testFolder('dartbrew-ws-b-');
      File(
        p.join(badRoot.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: root\nworkspace:\n  - ${jsonEncode(bad)}\n');
      expect(() => validateSafePubProject(badRoot.path), throwsFormatException);
    }
  });

  group('--define / -D', () {
    test('forwards defines with empty values, embedded =, and last-wins order '
        'to kernel', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      await _compile(sdk, [
        '-DA=first',
        '--define=A=second',
        '-DEMPTY=',
        '-DURL=https://example.com/?x=1&y=2',
        '-DLIST=one,two',
        '-o',
        project.output,
        project.entry,
      ]);
      final kernelArgs = sdk.calls('kernel').single;
      expect(kernelArgs, contains('-DA=second'));
      expect(kernelArgs, isNot(contains('-DA=first')));
      expect(kernelArgs, contains('-DEMPTY='));
      expect(kernelArgs, contains('-DURL=https://example.com/?x=1&y=2'));
      expect(kernelArgs, contains('-DLIST=one,two'));
    });

    test('rejects empty keys, missing =, and reserved dart.* keys', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      for (final bad in [
        'NO_EQUALS',
        '=value',
        'dart.library.io=false',
        'dart.vm.product=true',
        'dart.isVM=false',
        'dart.tool.dart2js=true',
      ]) {
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            CompileCommand(environment: sdk.environment, start: startBuildStub),
          );
        await expectLater(
          runner.run([
            'compile',
            '--sdk',
            sdk.root.path,
            '-D$bad',
            '-o',
            project.output,
            project.entry,
          ]),
          throwsA(isA<UsageException>()),
          reason: bad,
        );
      }
      expect(sdk.calls('kernel'), isEmpty);
    });
  });

  group('fixtureFor', () {
    test('uses the pubspec name', () {
      final project = _project(pubspec: "name: 'quoted_name' # comment\n");
      expect(fixtureFor(project.root, project.entry), 'quoted_name');
    });

    test('reads the name of a flow-style pubspec', () {
      final project = _project(pubspec: '{version: 1.0.0, name: flow_name}\n');
      expect(fixtureFor(project.root, project.entry), 'flow_name');
    });

    test('falls back to the entry name for a pubspec that is not YAML', () {
      final project = _project(pubspec: 'name: [broken\n');
      expect(fixtureFor(project.root, project.entry), 'main');
    });

    test('falls back to the entry name, reduced to the token rule', () {
      final project = _project();
      expect(
        fixtureFor(project.root, p.join(project.root, 'my app.v2.dart')),
        'my_app_v2',
      );
      final long = 'a' * 80;
      expect(fixtureFor(project.root, '$long.dart'), 'a' * 64);
    });
  });

  group('compile kernel', () {
    test('builds a child before its parent asset exists', () async {
      final sdk = ctrBuildSdk();
      final project = _project(
        pubspec: 'name: parent\ndartbrew:\n  assets:\n    - data/child.dill\n',
      );
      final file = File(p.join(project.root, 'data', 'child.dill'));
      final message = await _compile(sdk, [
        'kernel',
        '--offline',
        '-Dflag=a=b',
        '--enable-asserts',
        '-o',
        file.path,
        project.entry,
      ]);
      expect(message, contains('Built ${file.path}'));
      expect(file.readAsStringSync(), 'kernel bytes');
      expect(file.parent.listSync().map((e) => e.path), [file.path]);
      expect(
        File(
          p.join(project.root, '.dart_tool', 'package_config.json'),
        ).existsSync(),
        isTrue,
      );
    });

    test('only replaces an existing kernel on explicit request', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final output = File('${project.output}.dill')..writeAsStringSync('safe');
      final args = ['kernel', '-o', output.path, project.entry];
      await expectLater(
        _compile(sdk, ['--force', ...args]),
        throwsA(isA<FileSystemException>()),
      );
      expect(output.readAsStringSync(), 'safe');
      output.writeAsBytesSync([0x90, 0xab, 0xcd, 0xef, 0]);
      await expectLater(
        _compile(sdk, args),
        throwsA(isA<FileSystemException>()),
      );
      await _compile(sdk, ['--force', ...args]);
      expect(output.readAsStringSync(), 'kernel bytes');
    });

    test('rejects incompatible settings and protected output paths', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      for (final options in [
        ['--mode=aot'],
        ['--vm-option=--deterministic'],
        ['--fixture=other'],
      ]) {
        await expectLater(
          _compile(sdk, [
            'kernel',
            ...options,
            '-o',
            '${project.output}.dill',
            project.entry,
          ]),
          throwsA(isA<UsageException>()),
        );
      }
      await expectLater(
        _compile(sdk, ['kernel', '-o', project.entry, project.entry]),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _compile(sdk, [
          'kernel',
          '-o',
          p.join(sdk.root.path, 'x.dill'),
          project.entry,
        ]),
        throwsA(isA<FormatException>()),
      );
      expect(File(project.entry).readAsStringSync(), 'void main() {}');
    });
  });

  group('Phase 1 CLI parity options', () {
    test('compile exe builds identically to compile', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final out = await _compile(sdk, [
        'exe',
        '-o',
        project.output,
        project.entry,
      ]);
      expect(out, contains('Built '));
      expect(_stages(project.output), contains('snapshot'));
    });

    test('--enable-asserts forwards flags to kernel/snapshot, sets program '
        'flag bit 1, and changes build_id', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final outNoAsserts = p.join(project.owner.path, 'out-no-asserts');
      final outAsserts = p.join(project.owner.path, 'out-asserts');
      await _compile(sdk, ['-o', outNoAsserts, project.entry]);
      await _compile(sdk, [
        '--enable-asserts',
        '-o',
        outAsserts,
        project.entry,
      ]);
      expect(sdk.calls('kernel').first, isNot(contains('--enable-asserts')));
      expect(sdk.calls('kernel').last, contains('--enable-asserts'));
      expect(sdk.calls('snapshot').first, isNot(contains('--enable_asserts')));
      expect(sdk.calls('snapshot').last, contains('--enable_asserts'));
      expect(
        File(p.join(outAsserts, 'work', 'program.S')).readAsStringSync(),
        contains('.word 2\n.size ctr_program, 36'),
      );
      expect(
        _json(p.join(outAsserts, 'artifact.json'))['build_id'],
        isNot(_json(p.join(outNoAsserts, 'artifact.json'))['build_id']),
      );
    });

    test(
      'VM options reach the launcher and applicable snapshot stages',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final plain = p.join(project.owner.path, 'plain');
        await _compile(sdk, ['-o', plain, project.entry]);
        const threshold = '--optimization_counter_threshold=10';
        const optimization = '--no-intrinsify';
        const passes = '--compiler-passes=-Inlining';
        const io = '--short_socket_write';
        const exit = '--disable-exit';
        const traces = '--dwarf_stack_traces';
        const debug = r'--save-debugging-info=$TEST_COMPILATION_DIR/debug.so';
        await _compile(sdk, [
          '--vm-option=$optimization',
          '--vm-option=$passes',
          '--vm-option=$threshold',
          '--vm-option=$io',
          '--vm-option=$exit',
          '--vm-option=$traces',
          '--vm-option=$debug',
          '--enable-experiment=augmentations,enhanced-parts',
          '-o',
          project.output,
          project.entry,
        ]);
        final snapshot = sdk.calls('snapshot').last;
        const experiment = '--enable-experiment=augmentations,enhanced-parts';
        expect(sdk.calls('kernel').last, contains(experiment));
        expect(snapshot, isNot(contains(experiment)));
        expect(snapshot, contains(optimization));
        expect(snapshot, contains(passes));
        expect(snapshot, isNot(contains(threshold)));
        expect(snapshot, isNot(contains(io)));
        expect(snapshot, isNot(contains(exit)));
        expect(snapshot, contains(traces));
        final debugFile = File(p.join(project.output, 'work', 'debug.so'));
        expect(debugFile.readAsStringSync(), 'debug data');
        expect(snapshot, isNot(contains(debug)));
        expect(snapshot, contains(startsWith('--save-debugging-info=')));
        expect(
          File(p.join(project.output, 'work', 'program.S')).readAsStringSync(),
          contains(
            'ctr_vm_options:\n.asciz "$threshold"\n.asciz "$io"\n'
            '.asciz "$exit"\n.byte 0',
          ),
        );
        expect(
          _json(p.join(project.output, 'artifact.json'))['build_id'],
          isNot(_json(p.join(plain, 'artifact.json'))['build_id']),
        );
      },
    );

    test(
      'unsafe VM options are rejected before invoking the toolchain',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        for (final flag in [
          '--old_gen_heap_size=500',
          '--old_gen_heap_size=0',
          '--old-gen-heap-size=25',
          '--optimization-filter=unsafe"\n.byte 99',
          '--new-gen-semi-max-size=16',
          '__inline_alloc',
          '--marker_tasks=256',
          '--scavenger_tasks=8',
          '--experimental-shared-data',
          '--no-intrinsify"\n.word 1',
          '--optimization-counter-threshold=1000000000',
          '--optimization-counter-threshold=-2',
          '--enable-vm-service',
          '--save-debugging-info=../overwrite.so',
        ]) {
          await expectLater(
            _compile(sdk, [
              '--vm-option=$flag',
              '-o',
              project.output,
              project.entry,
            ]),
            throwsA(isA<UsageException>()),
            reason: flag,
          );
        }
        expect(sdk.calls('kernel'), isEmpty);
      },
    );

    test(
      '-p/--packages skips dart pub get and passes explicit file to kernel',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project(pubspec: 'name: app\n');
        final customPkg = File(p.join(project.owner.path, 'custom_pkg.json'))
          ..writeAsStringSync('{"configVersion":2,"packages":[]}');
        await _compile(sdk, [
          '-p',
          customPkg.path,
          '--verbosity',
          'error',
          '-o',
          project.output,
          project.entry,
        ]);
        expect(_stages(project.output), isNot(contains('packages')));
        final kernelArgs = sdk.calls('kernel').single;
        expect(
          kernelArgs,
          contains('--packages=${customPkg.resolveSymbolicLinksSync()}'),
        );
        expect(kernelArgs, contains('--verbosity=error'));
      },
    );

    test(
      '--packages rejects missing, directory, symlink, empty, and NUL paths',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            CompileCommand(environment: sdk.environment, start: startBuildStub),
          );
        final missing = p.join(project.owner.path, 'nope.json');
        final dir = Directory(p.join(project.owner.path, 'pkg_dir'))
          ..createSync();
        final linkPath = p.join(project.owner.path, 'pkg_link.json');
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            linkPath,
            dir.path,
          ]);
          expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
        } else {
          Link(linkPath).createSync(dir.path);
        }
        addTearDown(() {
          if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
              FileSystemEntityType.link) {
            Link(linkPath).deleteSync();
          }
        });

        final realPkg = File(p.join(project.owner.path, 'real_pkg.json'))
          ..writeAsStringSync('{"configVersion":2,"packages":[]}');
        final fileLinkPath = p.join(project.owner.path, 'pkg_file_link.json');
        var createdFileLink = false;
        try {
          Link(fileLinkPath).createSync(realPkg.path);
          createdFileLink = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
          // Unprivileged Windows without Developer Mode only permits junctions.
        }
        if (createdFileLink) {
          addTearDown(() {
            if (FileSystemEntity.typeSync(fileLinkPath, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(fileLinkPath).deleteSync();
            }
          });
        }

        for (final bad in [
          missing,
          dir.path,
          linkPath,
          if (createdFileLink) fileLinkPath,
          '',
          p.join(project.owner.path, 'bad\x00.json'),
        ]) {
          await expectLater(
            runner.run([
              'compile',
              '--sdk',
              sdk.root.path,
              '--packages',
              bad,
              '-o',
              project.output,
              project.entry,
            ]),
            throwsA(isA<UsageException>()),
            reason: 'bad packages path: $bad',
          );
        }
      },
    );

    test('--force overwrites an existing dartbrew compile output but refuses '
        'unrelated non-empty directories', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      await _compile(sdk, ['-o', project.output, project.entry]);
      await _compile(sdk, ['--force', '-o', project.output, project.entry]);
      expect(
        File(p.join(project.output, 'artifact.json')).existsSync(),
        isTrue,
      );

      final unrelated = Directory(p.join(project.owner.path, 'unrelated'))
        ..createSync();
      File(p.join(unrelated.path, 'important.txt')).writeAsStringSync('keep');
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          CompileCommand(environment: sdk.environment, start: startBuildStub),
        );
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          unrelated.path,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        File(p.join(unrelated.path, 'important.txt')).readAsStringSync(),
        'keep',
      );

      // A directory containing only a generic work/ (no commands.json) or an
      // extra sibling file next to artifact.json is refused.
      final genericWork = Directory(p.join(project.owner.path, 'generic-work'))
        ..createSync();
      Directory(p.join(genericWork.path, 'work')).createSync();
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          genericWork.path,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(Directory(p.join(genericWork.path, 'work')).existsSync(), isTrue);

      File(p.join(project.output, 'extra.txt')).writeAsStringSync('keep');
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          project.output,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(p.join(project.output, 'extra.txt')).existsSync(), isTrue);
      File(p.join(project.output, 'extra.txt')).deleteSync();

      // Invalid --fixture must fail BEFORE deleting the existing output.
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '--fixture',
          'bad fixture!',
          '-o',
          project.output,
          project.entry,
        ]),
        throwsA(isA<FormatException>()),
      );
      expect(
        File(p.join(project.output, 'artifact.json')).existsSync(),
        isTrue,
      );

      // Refuses a protected directory containing the project/entry even when
      // it would otherwise look like a valid dartbrew compile output dir.
      final protectedOut = Directory(p.join(project.owner.path, 'protected'))
        ..createSync();
      File(
        p.join(protectedOut.path, 'artifact.json'),
      ).writeAsStringSync(jsonEncode({'scope': 'compile-link-package-only'}));
      final protectedEntry = File(p.join(protectedOut.path, 'lib', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '--project-directory',
          protectedOut.path,
          '-o',
          protectedOut.path,
          protectedEntry.path,
        ]),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('Refusing to overwrite a protected directory'),
          ),
        ),
      );
      expect(protectedEntry.existsSync(), isTrue);

      // Refuses an ancestor directory containing the SDK.
      final sdkParent = Directory(p.dirname(sdk.root.path));
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          sdkParent.path,
          project.entry,
        ]),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('Refusing to overwrite a protected directory'),
          ),
        ),
      );
      expect(sdk.root.existsSync(), isTrue);
    });

    test(
      '--force refuses file, symlink/junction, and dangling link targets',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            CompileCommand(environment: sdk.environment, start: startBuildStub),
          );

        final fileOut = File(p.join(project.owner.path, 'out_file'))
          ..writeAsStringSync('keep');
        await expectLater(
          runner.run([
            'compile',
            '--sdk',
            sdk.root.path,
            '--force',
            '-o',
            fileOut.path,
            project.entry,
          ]),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('Refusing to overwrite non-directory output path'),
            ),
          ),
        );
        expect(fileOut.readAsStringSync(), 'keep');

        final targetDir = Directory(p.join(project.owner.path, 'link_target'))
          ..createSync();
        File(p.join(targetDir.path, 'keep.txt')).writeAsStringSync('safe');
        final linkOut = p.join(project.owner.path, 'link_out');
        void createDirLink(String linkPath, String targetPath) {
          if (Platform.isWindows) {
            final res = Process.runSync('cmd', [
              '/c',
              'mklink',
              '/J',
              linkPath,
              targetPath,
            ]);
            expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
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

        createDirLink(linkOut, targetDir.path);
        await expectLater(
          runner.run([
            'compile',
            '--sdk',
            sdk.root.path,
            '--force',
            '-o',
            linkOut,
            project.entry,
          ]),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('Refusing to overwrite symbolic link output path'),
            ),
          ),
        );
        expect(
          File(p.join(targetDir.path, 'keep.txt')).readAsStringSync(),
          'safe',
        );

        final danglingTarget = Directory(
          p.join(project.owner.path, 'gone_target'),
        )..createSync();
        final danglingOut = p.join(project.owner.path, 'dangling_out');
        createDirLink(danglingOut, danglingTarget.path);
        danglingTarget.deleteSync();
        await expectLater(
          runner.run([
            'compile',
            '--sdk',
            sdk.root.path,
            '--force',
            '-o',
            danglingOut,
            project.entry,
          ]),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('Refusing to overwrite symbolic link output path'),
            ),
          ),
        );
      },
    );

    test(
      'compile kernel --force refuses directory and symlinked .dill targets',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            CompileCommand(environment: sdk.environment, start: startBuildStub),
          );

        final dirDill = Directory(p.join(project.owner.path, 'dir.dill'))
          ..createSync();
        await expectLater(
          runner.run([
            'compile',
            'kernel',
            '--sdk',
            sdk.root.path,
            '--force',
            '-o',
            dirDill.path,
            project.entry,
          ]),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('use --force to replace a kernel file'),
            ),
          ),
        );

        final linkDill = p.join(project.owner.path, 'link.dill');
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            linkDill,
            dirDill.path,
          ]);
          expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
        } else {
          Link(linkDill).createSync(dirDill.path);
        }
        addTearDown(() {
          if (FileSystemEntity.typeSync(linkDill, followLinks: false) ==
              FileSystemEntityType.link) {
            Link(linkDill).deleteSync();
          }
        });
        await expectLater(
          runner.run([
            'compile',
            'kernel',
            '--sdk',
            sdk.root.path,
            '--force',
            '-o',
            linkDill,
            project.entry,
          ]),
          throwsA(isA<FileSystemException>()),
        );

        final realDill = File(p.join(project.owner.path, 'real.dill'))
          ..writeAsBytesSync([0x90, 0xab, 0xcd, 0xef]);
        final fileLinkDill = p.join(project.owner.path, 'file_link.dill');
        var createdFileLink = false;
        try {
          Link(fileLinkDill).createSync(realDill.path);
          createdFileLink = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
          // Unprivileged Windows without Developer Mode only permits junctions.
        }
        if (createdFileLink) {
          addTearDown(() {
            if (FileSystemEntity.typeSync(fileLinkDill, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(fileLinkDill).deleteSync();
            }
          });
          await expectLater(
            runner.run([
              'compile',
              'kernel',
              '--sdk',
              sdk.root.path,
              '--force',
              '-o',
              fileLinkDill,
              project.entry,
            ]),
            throwsA(isA<FileSystemException>()),
          );
        }
      },
    );

    test(
      'rejects invalid --enable-experiment names before invoking tools',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        for (final bad in ['123', 'BadName', 'foo_bar', '-lead', '']) {
          await expectLater(
            _compile(sdk, [
              '--enable-experiment=$bad',
              '-o',
              project.output,
              project.entry,
            ]),
            throwsA(isA<UsageException>()),
            reason: 'experiment="$bad"',
          );
        }
        expect(sdk.calls('kernel'), isEmpty);
      },
    );

    test(
      'rejects AOT-only VM flags in JIT mode before invoking tools',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        for (final flag in [
          '--always-generate-trampolines-for-testing',
          ctrDebugInfoOption,
        ]) {
          await expectLater(
            _compile(sdk, [
              '--mode',
              'jit',
              '--vm-option=$flag',
              '-o',
              project.output,
              project.entry,
            ]),
            throwsA(isA<FormatException>()),
            reason: 'flag=$flag',
          );
        }
        expect(sdk.calls('kernel'), isEmpty);
      },
    );

    test('--force recovers a failed dir with work/commands.json and rejects '
        'wrong-scope or oversized artifact.json', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          CompileCommand(environment: sdk.environment, start: startBuildStub),
        );

      final wrongScope = Directory(p.join(project.owner.path, 'wrong-scope'))
        ..createSync();
      File(
        p.join(wrongScope.path, 'artifact.json'),
      ).writeAsStringSync(jsonEncode({'scope': 'other'}));
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          wrongScope.path,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        File(p.join(wrongScope.path, 'artifact.json')).existsSync(),
        isTrue,
      );

      final oversized = Directory(p.join(project.owner.path, 'oversized'))
        ..createSync();
      File(p.join(oversized.path, 'artifact.json')).writeAsStringSync(
        jsonEncode({
          'scope': 'compile-link-package-only',
          'pad': 'a' * (64 * 1024),
        }),
      );
      await expectLater(
        runner.run([
          'compile',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          oversized.path,
          project.entry,
        ]),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        File(p.join(oversized.path, 'artifact.json')).existsSync(),
        isTrue,
      );

      // Prior failed output containing only work/commands.json is recovered.
      final failedDir = Directory(p.join(project.owner.path, 'failed-out'))
        ..createSync();
      File(p.join(failedDir.path, 'work', 'commands.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('[]');
      await _compile(sdk, ['--force', '-o', failedDir.path, project.entry]);
      expect(
        File(p.join(failedDir.path, 'application.3dsx')).existsSync(),
        isTrue,
      );
    });

    test('compile kernel keeps .dartbrew-kernel-* logs on StageFailure and '
        'leaves an existing .dill intact on --force failure', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final failScript = File(p.join(project.owner.path, 'fail_kernel.dart'))
        ..writeAsStringSync(
          'import "dart:io"; void main() { stderr.writeln("kernel boom"); exitCode = 9; }',
        );
      final target = File(p.join(project.owner.path, 'existing.dill'))
        ..writeAsBytesSync([0x90, 0xab, 0xcd, 0xef, 1, 2, 3, 4]);
      final originalBytes = target.readAsBytesSync();
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          CompileCommand(
            environment: sdk.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) {
                  if (p.basenameWithoutExtension(exe) == 'kernel') {
                    return Process.start(Platform.resolvedExecutable, [
                      failScript.path,
                    ], workingDirectory: workingDirectory);
                  }
                  return startBuildStub(
                    exe,
                    args,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    mode: mode,
                  );
                },
          ),
        );
      await expectLater(
        runner.run([
          'compile',
          'kernel',
          '--sdk',
          sdk.root.path,
          '--force',
          '-o',
          target.path,
          project.entry,
        ]),
        throwsA(isA<StageFailure>().having((e) => e.stage, 'stage', 'kernel')),
      );
      expect(target.readAsBytesSync(), originalBytes);
      final logs = project.owner
          .listSync(followLinks: false)
          .whereType<Directory>()
          .where((d) => p.basename(d.path).startsWith('.dartbrew-kernel-'))
          .toList();
      expect(logs, hasLength(1));
      expect(File(p.join(logs.single.path, 'kernel.log')).existsSync(), isTrue);
    });

    test('project_pubspec rejects oversized/symlinked pubspec.yaml and skips '
        'symlinked ancestor pubspec.yaml in findOwningProject', () {
      // Oversized pubspec.yaml.
      final oversizedDir = testFolder('dartbrew-big-pubspec-');
      File(
        p.join(oversizedDir.path, 'pubspec.yaml'),
      ).writeAsStringSync('a' * (maxPubspecBytes + 1));
      expect(
        () => readDartbrewPubspec(oversizedDir.path),
        throwsA(isA<FormatException>()),
      );
      expect(readPubspecName(oversizedDir.path), isNull);

      // Directory at pubspec.yaml (treated as non-regular file).
      final outer = testFolder('dartbrew-ancestor-pubspec-');
      File(
        p.join(outer.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: outer\n');
      final mid = Directory(p.join(outer.path, 'mid'))..createSync();
      Directory(p.join(mid.path, 'pubspec.yaml')).createSync();
      final entry = File(p.join(mid.path, 'bin', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      expect(
        () => readDartbrewPubspec(mid.path),
        throwsA(isA<FormatException>()),
      );
      expect(readPubspecName(mid.path), isNull);
      expect(findOwningProject(entry.path), outer.path);

      // Symlinked pubspec.yaml when host permits file symlinks.
      final realPubspec = File(p.join(outer.path, 'real.yaml'))
        ..writeAsStringSync('name: real\n');
      final symMid = Directory(p.join(outer.path, 'sym_mid'))..createSync();
      final symPubspec = p.join(symMid.path, 'pubspec.yaml');
      var created = false;
      try {
        Link(symPubspec).createSync(realPubspec.path);
        created = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      }
      if (created) {
        addTearDown(() {
          if (FileSystemEntity.typeSync(symPubspec, followLinks: false) ==
              FileSystemEntityType.link) {
            Link(symPubspec).deleteSync();
          }
        });
        final symEntry = File(p.join(symMid.path, 'main.dart'))
          ..writeAsStringSync('void main() {}');
        expect(
          () => readDartbrewPubspec(symMid.path),
          throwsA(isA<FormatException>()),
        );
        expect(readPubspecName(symMid.path), isNull);
        expect(findOwningProject(symEntry.path), outer.path);
      }
    });
  });
}
