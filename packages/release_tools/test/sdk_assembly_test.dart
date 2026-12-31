import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/host.dart';
import 'package:release_tools/src/sdk_assembly.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

void main() {
  test(
    'runtime assets cannot disguise compiled ARM objects or archives',
    () async {
      final directory = testFolder('runtime-assets-');
      final input = File.fromUri(directory.uri.resolve('source.inc'));
      final arm = Uint8List(20)..setAll(0, [0x7f, 0x45, 0x4c, 0x46, 1, 1]);
      ByteData.sublistView(arm).setUint16(18, 40, Endian.little);
      for (final bytes in [
        arm,
        ascii.encode('!<arch>\n'),
        ascii.encode('!<thin>\n'),
      ]) {
        await input.writeAsBytes(bytes);
        await expectLater(checkSourceAsset(input), throwsFormatException);
      }
      await input.writeAsString('int main(void) { return 0; }');
      await checkSourceAsset(input);
      for (final ext in const ['.a', '.o', '.ld', '.so', '.3dsx']) {
        final blocked = File.fromUri(directory.uri.resolve('benign$ext'))
          ..writeAsStringSync('plain text');
        await expectLater(
          checkSourceAsset(blocked),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Forbidden target build product'),
            ),
          ),
          reason: ext,
        );
      }
    },
  );
  final head = '1' * 40;
  final snapshot = 'a' * 32;
  final precompiler = {
    'host': 'linux-x64',
    'source': {'head': head},
    'generated': {
      'git_short_hash': head.substring(0, 10),
      'snapshot_hash': snapshot,
    },
  };
  final runtime = {'sdk_head': head, 'snapshot_hash': snapshot};
  for (final key in ['host', 'sdk_head', 'snapshot_hash']) {
    test('assembly rejects mismatched $key', () {
      expect(
        () => checkComponentIdentity(Host.linuxX64, precompiler, {
          ...runtime,
          key: 'wrong',
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(key),
          ),
        ),
      );
    });
  }
  test('assembly rejects mismatched compiler host and git_short_hash', () {
    expect(
      () => checkComponentIdentity(Host.linuxX64, {
        ...precompiler,
        'host': 'windows-x64',
      }, runtime),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('host'),
        ),
      ),
    );
    expect(
      () => checkComponentIdentity(Host.linuxX64, {
        ...precompiler,
        'generated': {
          ...(precompiler['generated']! as Map<String, Object?>),
          'git_short_hash': '0' * 10,
        },
      }, runtime),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('sdk_head'),
        ),
      ),
    );
  });
  test('cross-host codegen allows just the DWARF producer hostname', () {
    const version = 'Dart SDK version: 3.14 (stable) on "windows_arm"';
    final producer = 'Dart 3.14 (stable) on "windows_arm"\n';
    final listing =
        '.text\n.section .debug_info,""\n.string ${jsonEncode(producer)}\n';
    final expected = sha256
        .convert(utf8.encode(listing.replaceAll('windows_arm', 'linux_arm')))
        .toString();
    expect(
      checkCodegen(
        utf8.encode(listing),
        sha256.convert(utf8.encode(listing)).toString(),
        Host.windowsX64,
        version,
      )['match'],
      'exact',
    );
    expect(
      checkCodegen(
        utf8.encode(listing),
        expected,
        Host.windowsX64,
        version,
      )['match'],
      'dwarf-producer-host-only',
    );
    expect(
      () => checkCodegen(
        utf8.encode('.byte 42\n$listing'),
        expected,
        Host.windowsX64,
        version,
      ),
      throwsFormatException,
    );
    expect(
      () => checkCodegen(
        utf8.encode(listing),
        expected,
        Host.windowsX64,
        '$version\n',
      ),
      throwsFormatException,
    );
    expect(
      () => checkCodegen(
        utf8.encode('$listing.section .debug_info,""\n.string "dup"\n'),
        expected,
        Host.windowsX64,
        version,
      ),
      throwsFormatException,
    );
  });

  group('assembleSdk guards', () {
    late Directory root;
    late Directory precompilerDir;
    late Directory runtimeDir;
    late Directory repoDir;

    String shaFile(File file) =>
        sha256.convert(file.readAsBytesSync()).toString();

    setUp(() {
      root = testFolder('sdk-assemble-');
      precompilerDir = Directory(p.join(root.path, 'precompiler'))
        ..createSync();
      runtimeDir = Directory(p.join(root.path, 'runtime'))..createSync();
      repoDir = Directory(p.join(root.path, 'repo'))..createSync();

      final suffix = Host.linuxX64.executableSuffix;
      final genSnapshot = File(
        p.join(precompilerDir.path, 'gen_snapshot$suffix'),
      )..writeAsStringSync('stub snapshot');
      final ctrKernel = File(p.join(precompilerDir.path, 'ctr-kernel$suffix'))
        ..writeAsStringSync('stub kernel');
      Directory(p.join(precompilerDir.path, 'host-dart')).createSync();
      File(
        p.join(precompilerDir.path, 'native-precompiler.json'),
      ).writeAsStringSync(
        jsonEncode({
          'host': 'linux-x64',
          'source': {'head': head},
          'generated': {
            'git_short_hash': head.substring(0, 10),
            'snapshot_hash': snapshot,
          },
          'executable': {
            'path': 'gen_snapshot$suffix',
            'sha256': shaFile(genSnapshot),
          },
          'kernel_compiler': {
            'path': 'ctr-kernel$suffix',
            'sha256': shaFile(ctrKernel),
          },
          'host_dart': <String, Object?>{},
        }),
      );
    });

    void writeRuntime({required Map<String, Object?> files}) {
      File(p.join(runtimeDir.path, 'runtime.json')).writeAsStringSync(
        jsonEncode({
          'sdk_head': head,
          'snapshot_hash': snapshot,
          'native_src': 'native-src',
          'compile_plan': 'compile-plan.json',
          'platform': 'platform.dill',
          'files': files,
        }),
      );
    }

    test('refuses an existing output directory', () async {
      final existing = Directory(p.join(root.path, 'out'))..createSync();
      writeRuntime(files: const {});
      await expectLater(
        assembleSdk(
          host: Host.linuxX64,
          version: '0.1.0',
          repository: repoDir,
          precompiler: precompilerDir,
          runtime: runtimeDir,
          output: existing,
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('already exists'),
          ),
        ),
      );
    });

    test(
      'rejects unexpected runtime bundle members and missing required files',
      () async {
        final plan = File(p.join(runtimeDir.path, 'compile-plan.json'))
          ..writeAsStringSync('{}');
        final platform = File(p.join(runtimeDir.path, 'platform.dill'))
          ..writeAsStringSync('dill');
        final src = File(p.join(runtimeDir.path, 'native-src', 'unit.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int x;\n');
        final rogue = File(p.join(runtimeDir.path, 'unexpected', 'bad.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('nope');

        writeRuntime(
          files: {
            'compile-plan.json': shaFile(plan),
            'platform.dill': shaFile(platform),
            'native-src/unit.c': shaFile(src),
            'unexpected/bad.txt': shaFile(rogue),
          },
        );
        await expectLater(
          assembleSdk(
            host: Host.linuxX64,
            version: '0.1.0',
            repository: repoDir,
            precompiler: precompilerDir,
            runtime: runtimeDir,
            output: Directory(p.join(root.path, 'out-rogue')),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Unexpected runtime bundle member unexpected/bad.txt'),
            ),
          ),
        );

        writeRuntime(
          files: {
            'compile-plan.json': shaFile(plan),
            'native-src/unit.c': shaFile(src),
          },
        );
        await expectLater(
          assembleSdk(
            host: Host.linuxX64,
            version: '0.1.0',
            repository: repoDir,
            precompiler: precompilerDir,
            runtime: runtimeDir,
            output: Directory(p.join(root.path, 'out-missing')),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Missing sealed runtime sources'),
            ),
          ),
        );
      },
    );

    test(
      'accepts ctr-sdk-lib/ members and rejects disguised binaries under it',
      () async {
        final plan = File(p.join(runtimeDir.path, 'compile-plan.json'))
          ..writeAsStringSync('{}');
        final platform = File(p.join(runtimeDir.path, 'platform.dill'))
          ..writeAsStringSync('dill');
        final src = File(p.join(runtimeDir.path, 'native-src', 'unit.c'))
          ..createSync(recursive: true)
          ..writeAsStringSync('int x;\n');
        final ctrVersion =
            File(p.join(runtimeDir.path, 'ctr-sdk-lib', 'version'))
              ..createSync(recursive: true)
              ..writeAsStringSync('3.14.0\n');
        final ctrCore =
            File(
                p.join(
                  runtimeDir.path,
                  'ctr-sdk-lib',
                  'lib',
                  'core',
                  'core.dart',
                ),
              )
              ..createSync(recursive: true)
              ..writeAsStringSync('library dart.core;\n');

        writeRuntime(
          files: {
            'compile-plan.json': shaFile(plan),
            'platform.dill': shaFile(platform),
            'native-src/unit.c': shaFile(src),
            'ctr-sdk-lib/version': shaFile(ctrVersion),
            'ctr-sdk-lib/lib/core/core.dart': shaFile(ctrCore),
          },
        );
        // Progresses past _stageRuntimeSources and fails at the next stage
        // because the minimal fixture has no probe.json.
        final outValid = Directory(p.join(root.path, 'out-ctr-ok'));
        await expectLater(
          assembleSdk(
            host: Host.linuxX64,
            version: '0.1.0',
            repository: repoDir,
            precompiler: precompilerDir,
            runtime: runtimeDir,
            output: outValid,
          ),
          throwsA(
            isA<PathNotFoundException>().having(
              (e) => e.path,
              'path',
              contains('probe.json'),
            ),
          ),
        );
        expect(
          File(
            p.join(
              outValid.path,
              'dartbrew-0.1.0-linux-x64',
              'ctr-sdk-lib',
              'version',
            ),
          ).existsSync(),
          isTrue,
        );
        expect(
          File(
            p.join(
              outValid.path,
              'dartbrew-0.1.0-linux-x64',
              'ctr-sdk-lib',
              'lib',
              'core',
              'core.dart',
            ),
          ).existsSync(),
          isTrue,
        );

        final arm = Uint8List(20)..setAll(0, [0x7f, 0x45, 0x4c, 0x46, 1, 1]);
        ByteData.sublistView(arm).setUint16(18, 40, Endian.little);
        final disguisedElf = File(
          p.join(runtimeDir.path, 'ctr-sdk-lib', 'lib', 'core', 'evil.dart'),
        )..writeAsBytesSync(arm);
        writeRuntime(
          files: {
            'compile-plan.json': shaFile(plan),
            'platform.dill': shaFile(platform),
            'native-src/unit.c': shaFile(src),
            'ctr-sdk-lib/version': shaFile(ctrVersion),
            'ctr-sdk-lib/lib/core/evil.dart': shaFile(disguisedElf),
          },
        );
        await expectLater(
          assembleSdk(
            host: Host.linuxX64,
            version: '0.1.0',
            repository: repoDir,
            precompiler: precompilerDir,
            runtime: runtimeDir,
            output: Directory(p.join(root.path, 'out-ctr-elf')),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Found compiled target binary'),
            ),
          ),
        );

        final disguisedArchive = File(
          p.join(runtimeDir.path, 'ctr-sdk-lib', 'lib', 'core', 'evil.dart'),
        )..writeAsBytesSync(ascii.encode('!<arch>\n'));
        writeRuntime(
          files: {
            'compile-plan.json': shaFile(plan),
            'platform.dill': shaFile(platform),
            'native-src/unit.c': shaFile(src),
            'ctr-sdk-lib/version': shaFile(ctrVersion),
            'ctr-sdk-lib/lib/core/evil.dart': shaFile(disguisedArchive),
          },
        );
        await expectLater(
          assembleSdk(
            host: Host.linuxX64,
            version: '0.1.0',
            repository: repoDir,
            precompiler: precompilerDir,
            runtime: runtimeDir,
            output: Directory(p.join(root.path, 'out-ctr-archive')),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('Found compiled target binary'),
            ),
          ),
        );
      },
    );
  });
}
