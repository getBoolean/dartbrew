import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/runtime_build.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

void main() {
  test(
    'platformCompileArguments uses portable org-dartlang-sdk single-root URIs',
    () {
      final sourcePath = p.join('builder', 'dart-sdk');
      final platformPath = p.join('work', 'platform.dill');
      final outlinePath = p.join('work', 'outline.dill');
      final args = platformCompileArguments(
        sourcePath: sourcePath,
        platformPath: platformPath,
        outlinePath: outlinePath,
      );
      expect(args, contains('--single-root-scheme=org-dartlang-sdk'));
      expect(args, contains('--single-root-base=$sourcePath'));
      expect(
        args,
        contains('org-dartlang-sdk:///sdk/lib/_internal/ctr/platform.json'),
      );
      expect(args, isNot(anyElement(startsWith('--sdk='))));
      expect(args.sublist(args.length - 2), [platformPath, outlinePath]);
    },
  );
  test(
    'refuses an existing destination before querying producer inputs',
    () async {
      final existing = testFolder('existing-runtime-');
      final sentinel = File(p.join(existing.path, 'owner'))
        ..writeAsStringSync('keep');
      await expectLater(
        buildRuntime(
          repository: existing,
          source: existing,
          buildRoot: existing,
          output: existing,
          genSnapshot: File(p.join(existing.path, 'no-snapshot')),
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('already exists'),
          ),
        ),
      );
      expect(existing.listSync().single.path, sentinel.path);
      expect(sentinel.readAsStringSync(), 'keep');
    },
  );

  group('filterCtrSdkLibrariesDart', () {
    String sampleLibrariesDart({
      Iterable<String>? include,
      List<String> extraEntries = const [],
    }) {
      final libs = include ?? ctrAnalyzerSdkLibraries;
      final buffer = StringBuffer()
        ..writeln('// Leading comment')
        ..writeln('const Map<String, LibraryInfo> libraries = const {');
      for (final name in libs) {
        buffer.writeln(
          "  '$name': const LibraryInfo(\n"
          "    '${name.replaceAll('_', '')}/$name.dart',\n"
          "    categories: 'Client,Server',\n"
          '  ),',
        );
      }
      for (final extra in extraEntries) {
        buffer.writeln(extra);
      }
      buffer
        ..writeln('};')
        ..writeln('// Trailing comment');
      return buffer.toString();
    }

    test('retains all 16 CTR libraries and drops host/web-only libraries', () {
      expect(ctrAnalyzerSdkLibraries, hasLength(16));
      expect(ctrAnalyzerSdkLibraries, isNot(contains('_native_typed_data')));
      final input = sampleLibrariesDart(
        extraEntries: [
          "  'mirrors': const LibraryInfo('mirrors/mirrors.dart'),",
          "  'concurrent': const LibraryInfo('concurrent/concurrent.dart'),",
          "  'html': const LibraryInfo('html/dart2js/html_dart2js.dart'),",
          "  'js': const LibraryInfo('js/js.dart'),",
          "  'js_interop': const LibraryInfo('js_interop/js_interop.dart'),",
          "  '_native_typed_data': const LibraryInfo('_internal/js_runtime/lib/native_typed_data.dart'),",
          "  '_wasm': const LibraryInfo('wasm/wasm_types.dart'),",
        ],
      );
      final filtered = filterCtrSdkLibrariesDart(input);
      expect(filtered, contains('// Leading comment'));
      expect(filtered, contains('// Trailing comment'));
      for (final required in ctrAnalyzerSdkLibraries) {
        expect(filtered, contains("'$required':"), reason: required);
      }
      for (final excluded in [
        'mirrors',
        'concurrent',
        'html',
        'js',
        'js_interop',
        '_native_typed_data',
        '_wasm',
      ]) {
        expect(filtered, isNot(contains("'$excluded':")), reason: excluded);
      }
    });

    test('throws FormatException when map structure is missing', () {
      expect(
        () => filterCtrSdkLibrariesDart('const int unrelated = 1;\n'),
        throwsFormatException,
      );
      expect(
        () => filterCtrSdkLibrariesDart(
          'const Map<String, LibraryInfo> libraries = const {\n'
          "  'core': const LibraryInfo('core/core.dart'),\n",
        ),
        throwsFormatException,
      );
    });

    test('throws FormatException when a required CTR library is missing', () {
      final withoutIo = ctrAnalyzerSdkLibraries.where((l) => l != 'io');
      expect(
        () =>
            filterCtrSdkLibrariesDart(sampleLibrariesDart(include: withoutIo)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('io'),
          ),
        ),
      );
    });
  });

  group('stageCtrSdkLib', () {
    const includedSubdirs = [
      'async',
      'cli',
      'collection',
      'convert',
      'core',
      'developer',
      'ffi',
      '_http',
      'internal',
      'io',
      'isolate',
      'math',
      'typed_data',
      '_vm',
      'vmservice',
    ];
    const includedInternalSubdirs = [
      'ctr',
      'sdk_library_metadata',
      'vm',
      'vm_shared',
    ];

    const realLibraryPaths = <String, String>{
      'async': 'async/async.dart',
      'cli': 'cli/cli.dart',
      'collection': 'collection/collection.dart',
      'convert': 'convert/convert.dart',
      'core': 'core/core.dart',
      'developer': 'developer/developer.dart',
      'ffi': 'ffi/ffi.dart',
      '_http': '_http/http.dart',
      '_internal': 'internal/internal.dart',
      'io': 'io/io.dart',
      'isolate': 'isolate/isolate.dart',
      'math': 'math/math.dart',
      'nativewrappers': 'html/dartium/nativewrappers.dart',
      'typed_data': 'typed_data/typed_data.dart',
      '_vm': '_vm/_vm.dart',
      'vmservice_io': '_internal/vm/bin/vmservice_io.dart',
    };

    Directory createFakeSourceSdk(Directory root) {
      final source = Directory(p.join(root.path, 'dart-sdk'))..createSync();
      void write(String rel, String content) {
        final file = File(p.joinAll([source.path, ...rel.split('/')]));
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(content);
      }

      for (final subdir in includedSubdirs) {
        write('sdk/lib/$subdir/$subdir.dart', '// $subdir\n');
        write('sdk/lib/$subdir/PRESUBMIT.py', '# skip\n');
        write('sdk/lib/$subdir/BUILD.gn', '# skip\n');
        write('sdk/lib/$subdir/OWNERS', 'skip\n');
      }
      write('sdk/lib/_http/http.dart', '// _http\n');
      write('sdk/lib/internal/internal.dart', '// _internal\n');
      write('sdk/lib/html/dartium/nativewrappers.dart', '// nativewrappers\n');
      write('sdk/lib/html/dart2js/html_dart2js.dart', '// excluded html\n');
      for (final excluded in ['mirrors', 'concurrent', 'js']) {
        write('sdk/lib/$excluded/$excluded.dart', '// excluded\n');
      }
      write('sdk/lib/_internal/allowed_experiments.json', '{}\n');
      write('sdk/lib/_internal/fix_data.yaml', 'version: 1\n');
      write('sdk/lib/_internal/BUILD.gn', '# skip\n');

      for (final subdir in includedInternalSubdirs) {
        if (subdir == 'sdk_library_metadata') continue;
        write('sdk/lib/_internal/$subdir/sample.dart', '// $subdir\n');
        write('sdk/lib/_internal/$subdir/OWNERS', 'skip\n');
      }
      write('sdk/lib/_internal/vm/bin/vmservice_io.dart', '// vmservice_io\n');
      write(
        'sdk/lib/_internal/js_runtime/lib/native_typed_data.dart',
        '// excluded _native_typed_data\n',
      );
      final libsBuffer = StringBuffer(
        'const Map<String, LibraryInfo> libraries = const {\n',
      );
      for (final MapEntry(key: name, value: path) in realLibraryPaths.entries) {
        libsBuffer.writeln("  '$name': const LibraryInfo('$path'),");
      }
      libsBuffer
        ..writeln(
          "  '_native_typed_data': const LibraryInfo('_internal/js_runtime/lib/native_typed_data.dart'),",
        )
        ..writeln("  'mirrors': const LibraryInfo('mirrors/mirrors.dart'),")
        ..writeln(
          "  'html': const LibraryInfo('html/dart2js/html_dart2js.dart'),",
        )
        ..writeln('};');
      write(
        'sdk/lib/_internal/sdk_library_metadata/lib/libraries.dart',
        libsBuffer.toString(),
      );
      write(
        'sdk/lib/_internal/sdk_library_metadata/lib/library_info.dart',
        '// info\n',
      );
      for (final excluded in ['js_dev_runtime', 'js_shared', 'wasm']) {
        write('sdk/lib/_internal/$excluded/excluded.dart', '// excluded\n');
      }
      return source;
    }

    test('copies only allowed files from CTR subdirs, filters libraries.dart, '
        'writes version, and records SHA-256 digests', () async {
      final root = testFolder('stage-ctr-sdk-lib-');
      final sourceSdk = createFakeSourceSdk(root);
      final bundle = Directory(p.join(root.path, 'bundle'))..createSync();
      final shipped = <String, String>{};

      await stageCtrSdkLib(
        sourceSdk: sourceSdk,
        dartVersion: '3.14.0-315.3.beta',
        bundle: bundle,
        shipped: shipped,
      );

      expect(
        File(p.join(bundle.path, 'ctr-sdk-lib', 'version')).readAsStringSync(),
        '3.14.0-315.3.beta\n',
      );
      expect(shipped, contains('ctr-sdk-lib/version'));
      expect(
        shipped,
        contains('ctr-sdk-lib/lib/_internal/allowed_experiments.json'),
      );
      expect(shipped, contains('ctr-sdk-lib/lib/_internal/fix_data.yaml'));
      expect(shipped, isNot(contains('ctr-sdk-lib/lib/_internal/BUILD.gn')));

      for (final subdir in includedSubdirs) {
        expect(shipped, contains('ctr-sdk-lib/lib/$subdir/$subdir.dart'));
        expect(
          shipped,
          isNot(contains('ctr-sdk-lib/lib/$subdir/PRESUBMIT.py')),
        );
        expect(shipped, isNot(contains('ctr-sdk-lib/lib/$subdir/BUILD.gn')));
        expect(shipped, isNot(contains('ctr-sdk-lib/lib/$subdir/OWNERS')));
      }
      expect(
        shipped,
        contains('ctr-sdk-lib/lib/html/dartium/nativewrappers.dart'),
      );
      expect(
        shipped.keys,
        isNot(anyElement(startsWith('ctr-sdk-lib/lib/html/dart2js/'))),
      );
      for (final excluded in ['mirrors', 'concurrent', 'js']) {
        expect(
          shipped.keys,
          isNot(anyElement(startsWith('ctr-sdk-lib/lib/$excluded/'))),
        );
      }
      for (final excluded in [
        'js_dev_runtime',
        'js_runtime',
        'js_shared',
        'wasm',
      ]) {
        expect(
          shipped.keys,
          isNot(anyElement(startsWith('ctr-sdk-lib/lib/_internal/$excluded/'))),
        );
      }

      final filteredFile = File(
        p.join(
          bundle.path,
          'ctr-sdk-lib',
          'lib',
          '_internal',
          'sdk_library_metadata',
          'lib',
          'libraries.dart',
        ),
      );
      final filteredText = filteredFile.readAsStringSync();
      expect(filteredText, contains("'core':"));
      expect(filteredText, contains("'nativewrappers':"));
      expect(filteredText, isNot(contains("'_native_typed_data':")));
      expect(filteredText, isNot(contains("'mirrors':")));
      expect(filteredText, isNot(contains("'html':")));

      for (final MapEntry(key: rel, value: digest) in shipped.entries) {
        final file = File(p.joinAll([bundle.path, ...rel.split('/')]));
        expect(
          sha256.convert(file.readAsBytesSync()).toString(),
          digest,
          reason: rel,
        );
      }
    });

    test(
      'fails loudly when a retained LibraryInfo backing file is missing',
      () async {
        final root = testFolder('stage-ctr-dangling-');
        final sourceSdk = createFakeSourceSdk(root);
        File(
          p.join(sourceSdk.path, 'sdk', 'lib', 'core', 'core.dart'),
        ).deleteSync();
        final bundle = Directory(p.join(root.path, 'bundle'))..createSync();
        await expectLater(
          stageCtrSdkLib(
            sourceSdk: sourceSdk,
            dartVersion: '3.14.0-315.3.beta',
            bundle: bundle,
            shipped: <String, String>{},
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(contains('core'), contains('core/core.dart')),
            ),
          ),
        );
      },
    );

    test('rejects empty and multi-line dartVersion', () async {
      final root = testFolder('stage-ctr-bad-ver-');
      final sourceSdk = createFakeSourceSdk(root);
      final bundle = Directory(p.join(root.path, 'bundle'))..createSync();

      for (final bad in ['', '   ', '3.14.0\nextra', '3.14.0\rextra']) {
        await expectLater(
          stageCtrSdkLib(
            sourceSdk: sourceSdk,
            dartVersion: bad,
            bundle: bundle,
            shipped: <String, String>{},
          ),
          throwsFormatException,
          reason: jsonEncode(bad),
        );
      }
    });

    test('rejects symbolic links inside staged directories', () async {
      final root = testFolder('stage-ctr-symlink-');
      final sourceSdk = createFakeSourceSdk(root);
      final targetDir = Directory(p.join(root.path, 'external'))..createSync();
      File(p.join(targetDir.path, 'leak.dart')).writeAsStringSync('// leak\n');
      final linkPath = p.join(
        sourceSdk.path,
        'sdk',
        'lib',
        'core',
        'linked_dir',
      );
      if (Platform.isWindows) {
        final res = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkPath,
          targetDir.path,
        ]);
        expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      } else {
        Link(linkPath).createSync(targetDir.path);
      }
      addTearDown(() {
        if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(linkPath).deleteSync();
        }
      });

      final bundle = Directory(p.join(root.path, 'bundle'))..createSync();
      await expectLater(
        stageCtrSdkLib(
          sourceSdk: sourceSdk,
          dartVersion: '3.14.0-315.3.beta',
          bundle: bundle,
          shipped: <String, String>{},
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('link'),
          ),
        ),
      );
    });
  });
  final runtime = Platform.environment['DARTBREW_RUNTIME_COMPONENT'];
  test(
    'published component contains only sealed native sources and host-independent metadata',
    () async {
      final root = Directory(runtime!);
      final record =
          jsonDecode(File(p.join(root.path, 'runtime.json')).readAsStringSync())
              as Map<String, Object?>;
      final plan =
          jsonDecode(
                File(p.join(root.path, 'compile-plan.json')).readAsStringSync(),
              )
              as Map<String, Object?>;
      final sealed = (record['files']! as Map<String, Object?>)
          .cast<String, String>();
      final actual = <String>{};
      for (final file
          in root
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()) {
        final path = p.split(p.relative(file.path, from: root.path)).join('/');
        expect(path, isNot(matches(RegExp(r'\.(?:o|a|so|elf|3dsx|ld)$'))));
        if (['runtime.json', 'probe.json', 'probe.dill'].contains(path)) {
          continue;
        }
        expect(
          sealed[path],
          (await sha256.bind(file.openRead()).first).toString(),
          reason: path,
        );
        actual.add(path);
      }
      expect(sealed.keys.toSet(), actual);
      final modes = plan['modes']! as Map<String, Object?>;
      expect(modes.keys.toSet(), {'jit', 'aot'});
      final probe =
          jsonDecode(File(p.join(root.path, 'probe.json')).readAsStringSync())
              as Map<String, Object?>;
      final proof = probe['native_build']! as Map<String, Object?>;
      final digest = matches(r'^[a-f0-9]{64}$');
      for (final name in ['aot', 'jit']) {
        final result = proof[name]! as Map<String, Object?>;
        expect(result['barrier_check'], 'pass');
        expect(result['io_barrier_check'], 'pass');
        for (final key in [
          'runtime_archive_sha256',
          'io_archive_sha256',
          'whole_io_link_sha256',
          if (name == 'aot') 'hello_elf_sha256',
        ]) {
          expect(result[key], digest, reason: '$name $key');
        }
      }
      for (final mode in modes.values) {
        final units = (mode! as List<Object?>).cast<Map<String, Object?>>();
        expect(units.map((u) => u['group']).toSet(), {
          'runtime',
          'io',
          'launcher',
          'check',
        });
        for (final unit in units) {
          expect(sealed.keys, contains('native-src/${unit['source']}'));
          final flags = (unit['flags']! as List<Object?>).cast<String>();
          expect(flags, isNot(contains('-Werror')));
          for (final flag in flags.where((f) => f.startsWith('-I'))) {
            expect(flag, matches(r'^-I@(src|devkitpro)@(/|$)'));
          }
        }
      }
    },
    skip: runtime == null
        ? 'Set DARTBREW_RUNTIME_COMPONENT to a directory produced by build_runtime.'
        : false,
  );
}
