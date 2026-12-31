import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/cache/cache.dart';
import 'package:dartbrew/src/commands/analyze.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

const _ctrLibrariesSource = '''
const Map<String, LibraryInfo> libraries = const {
  'core': const LibraryInfo('core/core.dart'),
  'async': const LibraryInfo('async/async.dart'),
};
''';

FakeSdk _ctrAnalyzerSdk({
  int exitCode = 0,
  bool includeCtrSdkLib = true,
  Map<String, String> extraAssets = const {},
}) {
  return fakeSdk(
    tools: {'dart': exitCode},
    assets: {
      if (includeCtrSdkLib) ...{
        ctrSdkVersionAsset: '3.14.0-test\n',
        ctrSdkLibrariesAsset: _ctrLibrariesSource,
        'ctr-sdk-lib/lib/core/core.dart': 'library dart.core;\n',
        'ctr-sdk-lib/lib/async/async.dart': 'library dart.async;\n',
        'ctr-sdk-lib/lib/_internal/ctr/platform.json': '{}\n',
      },
      ...extraAssets,
    },
  );
}

CommandRunner<int> _runnerFor({
  required FakeSdk sdk,
  NativeCache? cache,
  Map<String, String>? environment,
  ProcessStarter? start,
  String Function()? sdkDir,
}) {
  final runner = CommandRunner<int>('dartbrew', 'test');
  addSdkOption(runner.argParser);
  runner.addCommand(
    analyzeCommand(
      start: start ?? startStub,
      sdkDir: sdkDir ?? () => sdk.root.path,
      cache: cache,
      environment: environment ?? sdk.environment,
    ),
  );
  return runner;
}

void main() {
  test('materializes CTR overlay, writes marker snapshots, injects --sdk-path, '
      'and propagates exit code 3', () async {
    final sdk = _ctrAnalyzerSdk(exitCode: 3);
    final cacheRoot = testFolder('analyze-cache-');
    final cache = NativeCache(cacheRoot);
    final modes = <ProcessStartMode>[];
    final runner = _runnerFor(
      sdk: sdk,
      cache: cache,
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) {
            modes.add(mode);
            return startStub(exe, args);
          },
    );

    final code = await runner.run(['analyze', '--fatal-infos', 'lib']);
    expect(code, 3);
    expect(modes, [ProcessStartMode.inheritStdio]);

    final calls = sdk.calls('dart');
    expect(calls, hasLength(1));
    expect(calls.single[0], 'analyze');
    expect(calls.single[1], startsWith('--sdk-path='));
    expect(calls.single.sublist(2), ['--fatal-infos', 'lib']);

    final overlayPath = calls.single[1].substring('--sdk-path='.length);
    final overlay = Directory(overlayPath);
    expect(p.isWithin(cacheRoot.path, overlay.path), isTrue);
    expect(
      File(p.join(overlay.path, 'version')).readAsStringSync(),
      '3.14.0-test\n',
    );
    expect(
      File(
        p.join(
          overlay.path,
          'lib',
          '_internal',
          'sdk_library_metadata',
          'lib',
          'libraries.dart',
        ),
      ).readAsStringSync(),
      _ctrLibrariesSource,
    );
    expect(
      File(p.join(overlay.path, 'lib', 'core', 'core.dart')).readAsStringSync(),
      'library dart.core;\n',
    );
    expect(
      File(
        p.join(overlay.path, 'lib', 'async', 'async.dart'),
      ).readAsStringSync(),
      'library dart.async;\n',
    );
    expect(
      File(
        p.join(overlay.path, 'lib', '_internal', 'ctr', 'platform.json'),
      ).readAsStringSync(),
      '{}\n',
    );
    for (final marker in [
      'bin/snapshots/analysis_server_aot.dart.snapshot',
      'bin/snapshots/analysis_server.dart.snapshot',
    ]) {
      final file = File(p.joinAll([overlay.path, ...marker.split('/')]));
      expect(file.existsSync(), isTrue, reason: marker);
      expect(file.lengthSync(), 0, reason: marker);
    }
  });

  test('reuses cached CTR overlay without rebuilding on cache hit', () async {
    final sdk = _ctrAnalyzerSdk();
    final cacheRoot = testFolder('analyze-cache-hit-');
    final cache = NativeCache(cacheRoot);
    final runner = _runnerFor(sdk: sdk, cache: cache);

    expect(await runner.run(['analyze']), 0);
    final firstSdkPath = sdk.calls('dart').single[1];
    final overlayDir = Directory(firstSdkPath.substring('--sdk-path='.length));
    final sentinel = File(p.join(overlayDir.path, 'cache-sentinel'))
      ..writeAsStringSync('reused');

    expect(await runner.run(['analyze', 'bin']), 0);
    expect(sdk.calls('dart').last[1], firstSdkPath);
    expect(sentinel.readAsStringSync(), 'reused');
  });

  test(
    'uses dartbrew/analyzer-sdk user cache bucket when no cache is injected',
    () async {
      final sdk = _ctrAnalyzerSdk();
      final runner = _runnerFor(sdk: sdk);

      expect(await runner.run(['analyze']), 0);
      final sdkPathArg = sdk.calls('dart').single[1];
      final overlayPath = sdkPathArg.substring('--sdk-path='.length);
      final normalized = p.split(overlayPath);
      expect(normalized, containsAllInOrder(['dartbrew', 'analyzer-sdk']));
    },
  );

  test('fails loudly when SDK does not ship ctr-sdk-lib/', () async {
    final sdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
    final cache = NativeCache(testFolder('analyze-missing-'));
    final runner = _runnerFor(sdk: sdk, cache: cache);

    await expectLater(
      runner.run(['analyze']),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(contains('ctr-sdk-lib/'), contains('--host')),
        ),
      ),
    );
    expect(sdk.calls('dart'), isEmpty);
  });

  test('fails loudly when a ctr-sdk-lib/ asset is tampered', () async {
    final sdk = _ctrAnalyzerSdk();
    File(
      p.join(sdk.root.path, 'ctr-sdk-lib', 'lib', 'core', 'core.dart'),
    ).writeAsStringSync('// tampered\n');
    final cacheRoot = testFolder('analyze-tampered-');
    final cache = NativeCache(cacheRoot);
    final runner = _runnerFor(sdk: sdk, cache: cache);

    await expectLater(
      runner.run(['analyze']),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('SDK asset hash mismatch: ctr-sdk-lib/lib/core/core.dart'),
        ),
      ),
    );
    expect(sdk.calls('dart'), isEmpty);
    final entries = cacheRoot
        .listSync(followLinks: false)
        .where((e) => p.basename(e.path) != '.locks')
        .toList();
    expect(entries, isEmpty);
  });

  test('rejects invalid ctr-sdk-lib/ asset suffix', () async {
    final sdk = _ctrAnalyzerSdk(extraAssets: {'ctr-sdk-lib/evil.txt': 'bad'});
    final cache = NativeCache(testFolder('analyze-bad-suffix-'));
    final runner = _runnerFor(sdk: sdk, cache: cache);

    await expectLater(
      runner.run(['analyze']),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('ctr-sdk-lib/evil.txt'),
        ),
      ),
    );
    expect(sdk.calls('dart'), isEmpty);
  });

  test('--host strips flag and bypasses CTR overlay even when ctr-sdk-lib/ '
      'is absent', () async {
    final sdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
    final runner = _runnerFor(sdk: sdk);

    expect(await runner.run(['analyze', '--host', '--fatal-warnings']), 0);
    expect(sdk.calls('dart'), [
      ['analyze', '--fatal-warnings'],
    ]);
  });

  test(
    '--host after -- is preserved verbatim and CTR overlay is still used',
    () async {
      final sdk = _ctrAnalyzerSdk();
      final cache = NativeCache(testFolder('analyze-double-dash-'));
      final runner = _runnerFor(sdk: sdk, cache: cache);

      expect(await runner.run(['analyze', '--', '--host', 'file.dart']), 0);
      final call = sdk.calls('dart').single;
      expect(call[0], 'analyze');
      expect(call[1], startsWith('--sdk-path='));
      expect(call.sublist(2), ['--', '--host', 'file.dart']);
    },
  );

  test(
    'explicit --sdk-path and --sdk-path= bypass overlay without duplicating',
    () async {
      final sdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
      final runner = _runnerFor(sdk: sdk);

      expect(
        await runner.run(['analyze', '--sdk-path', '/custom/sdk', 'lib']),
        0,
      );
      expect(await runner.run(['analyze', '--sdk-path=/other/sdk', 'bin']), 0);
      expect(sdk.calls('dart'), [
        ['analyze', '--sdk-path', '/custom/sdk', 'lib'],
        ['analyze', '--sdk-path=/other/sdk', 'bin'],
      ]);
    },
  );

  test(
    '-h and --help skip overlay materialization and forward to dart analyze',
    () async {
      final sdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
      final runner = _runnerFor(sdk: sdk);

      expect(await runner.run(['analyze', '-h']), 0);
      expect(await runner.run(['analyze', '--help']), 0);
      expect(sdk.calls('dart'), [
        ['analyze', '-h'],
        ['analyze', '--help'],
      ]);
    },
  );

  test(
    '--sdk <dir>, --sdk=<dir>, and root --sdk override default SDK dir',
    () async {
      final defaultSdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
      final overrideSdk = _ctrAnalyzerSdk();
      final cache = NativeCache(testFolder('analyze-override-'));
      final runner = _runnerFor(
        sdk: defaultSdk,
        cache: cache,
        sdkDir: () => throw StateError('default sdkDir should not be called'),
      );

      expect(await runner.run(['analyze', '--sdk', overrideSdk.root.path]), 0);
      expect(
        await runner.run(['analyze', '--sdk=${overrideSdk.root.path}']),
        0,
      );
      expect(await runner.run(['--sdk', overrideSdk.root.path, 'analyze']), 0);
      expect(defaultSdk.calls('dart'), isEmpty);
      expect(overrideSdk.calls('dart'), hasLength(3));
      for (final call in overrideSdk.calls('dart')) {
        expect(call[0], 'analyze');
        expect(call[1], startsWith('--sdk-path='));
        expect(call.length, 2);
      }
    },
  );

  test('missing or empty --sdk throws UsageException', () async {
    final sdk = _ctrAnalyzerSdk();
    final runner = _runnerFor(sdk: sdk);

    for (final args in [
      ['analyze', '--sdk'],
      ['analyze', '--sdk', ''],
      ['analyze', '--sdk='],
    ]) {
      await expectLater(
        runner.run(args),
        throwsA(isA<UsageException>()),
        reason: '$args',
      );
    }
    expect(sdk.calls('dart'), isEmpty);
  });

  test('help analyze prints analyze command usage without trademark', () async {
    final sdk = _ctrAnalyzerSdk(includeCtrSdkLib: false);
    final runner = _runnerFor(sdk: sdk);
    final cmd = runner.commands['analyze']!;
    expect(cmd.description, contains('--host'));
    expect(cmd.description, contains('CTR'));
    expect(cmd.description, isNot(contains('3DS')));
    expect(cmd.usage, contains('dartbrew analyze'));
    expect(cmd.usage, isNot(contains('3DS')));
  });
}
