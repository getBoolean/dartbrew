import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartbrew_channels/dartbrew_channels.dart';
import 'package:test/test.dart';

const _tempSegments = ['out', 'test-temp', 'dartbrew_channels'];

final Directory _packageRoot = Directory.fromUri(
  Isolate.resolvePackageUriSync(
    Uri.parse('package:dartbrew_channels/'),
  )!.resolve('../'),
);

final Directory _repoRoot = Directory.fromUri(
  _packageRoot.uri.resolve('../../'),
);

String _ensureTempRoot({required bool create}) {
  var current = _repoRoot.path;
  for (final segment in _tempSegments) {
    current = _join(current, segment);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw StateError('Refusing symlink in test scratch path: $current');
    }
    if (type == FileSystemEntityType.notFound) {
      if (!create) {
        throw StateError('Missing test scratch directory: $current');
      }
      Directory(current).createSync();
      continue;
    }
    if (type != FileSystemEntityType.directory) {
      throw StateError('Expected directory in test scratch path: $current');
    }
  }
  return current;
}

List<String> _splitAbsoluteParts(String path) => path
    .replaceAll(r'\', '/')
    .split('/')
    .where((part) => part.isNotEmpty && part != '.')
    .toList();

bool _isStrictlyWithinCanonical(String root, String candidate) {
  final rootParts = _splitAbsoluteParts(root);
  final targetParts = _splitAbsoluteParts(candidate);
  if (targetParts.length <= rootParts.length) return false;
  final foldCase = Platform.isWindows || Platform.isMacOS;
  for (var i = 0; i < rootParts.length; i++) {
    final a = foldCase ? rootParts[i].toLowerCase() : rootParts[i];
    final b = foldCase ? targetParts[i].toLowerCase() : targetParts[i];
    if (a != b) return false;
  }
  return true;
}

Directory _testFolder([String prefix = 'channels-test-']) {
  if (prefix.contains('/') ||
      prefix.contains(r'\') ||
      prefix.contains('..') ||
      prefix.contains(':') ||
      prefix.contains('\x00')) {
    throw ArgumentError.value(
      prefix,
      'prefix',
      'Must be a single path-component prefix without separators or "..".',
    );
  }
  final rootPath = _ensureTempRoot(create: true);
  final folder = Directory(rootPath).createTempSync(prefix);
  addTearDown(() async {
    final type = FileSystemEntity.typeSync(folder.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.directory) {
      throw StateError(
        'Refusing to delete non-directory or symlink test path: ${folder.path}',
      );
    }
    final currentRoot = _ensureTempRoot(create: false);
    final root = Directory(currentRoot).resolveSymbolicLinksSync();
    final target = folder.resolveSymbolicLinksSync();
    if (!_isStrictlyWithinCanonical(root, target)) {
      throw StateError('Refusing to delete directory outside $root: $target');
    }
    for (var attempt = 0; ; attempt++) {
      try {
        if (FileSystemEntity.typeSync(folder.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          return;
        }
        await folder.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 19) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  return folder;
}

String _join(String a, String b) => a.endsWith('/') || a.endsWith(r'\')
    ? '$a$b'
    : '$a${Platform.pathSeparator}$b';

final class _InMemoryMessenger implements BinaryMessenger {
  final Map<String, BinaryMessageHandler> nativeHandlers = {};
  final Map<String, BinaryMessageHandler> dartHandlers = {};

  @override
  Future<Uint8List?> send(String channel, Uint8List? message) async {
    final handler = nativeHandlers[channel];
    if (handler == null) return null;
    return handler(message);
  }

  @override
  void setMessageHandler(String channel, BinaryMessageHandler? handler) {
    if (handler == null) {
      dartHandlers.remove(channel);
    } else {
      dartHandlers[channel] = handler;
    }
  }

  Future<Uint8List?> simulateNativeSend(
    String channel,
    Uint8List? message,
  ) async {
    final handler = dartHandlers[channel];
    if (handler == null) return null;
    return handler(message);
  }
}

Future<String> _compileStubTool(Directory dir, String name) async {
  final source = File(_join(dir.path, '$name.dart'));
  await source.writeAsString('''
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final logPath = Platform.environment['FAKE_TOOL_LOG'];
  final targetIndex = args.indexOf('-o');
  String? outputPath;
  if (targetIndex != -1 && targetIndex + 1 < args.length) {
    outputPath = args[targetIndex + 1];
  } else if (args.length >= 2 && args.first == 'rcs') {
    outputPath = args[1];
  }
  final existedBefore = outputPath != null && File(outputPath).existsSync();
  if (logPath != null) {
    File(logPath).writeAsStringSync(
      '\${jsonEncode({'tool': '$name', 'args': args, 'existedBefore': existedBefore})}\\n',
      mode: FileMode.append,
    );
  }
  final exitText = Platform.environment['FAKE_\${'$name'.toUpperCase()}_EXIT'];
  final code = exitText == null ? 0 : int.parse(exitText);
  if (code != 0) {
    stderr.writeln('$name failed intentionally with \$code');
    exit(code);
  }
  if (outputPath != null) {
    File(outputPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('stub-$name-artifact');
  }
}
''');
  final exePath = _join(dir.path, Platform.isWindows ? '$name.exe' : name);
  final compile = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    source.path,
    '-o',
    exePath,
  ]);
  if (compile.exitCode != 0) {
    throw StateError(
      'Failed to compile fake $name stub:\n${compile.stdout}\n${compile.stderr}',
    );
  }
  return exePath;
}

void main() {
  test('host programs get an explicit error before opening a native port', () {
    expect(FfiBinaryMessenger.new, throwsUnsupportedError);
  });

  group('MethodChannel & BasicMessageChannel', () {
    test('invokes native method and returns decoded result', () async {
      final messenger = _InMemoryMessenger();
      const codec = StandardMethodCodec();
      messenger.nativeHandlers['ctr/math'] = (bytes) async {
        final call = codec.decodeMethodCall(bytes);
        if (call.method == 'add') {
          final args = call.arguments! as List<Object?>;
          return codec.encodeSuccessEnvelope(
            (args[0]! as int) + (args[1]! as int),
          );
        }
        if (call.method == 'fail') {
          return codec.encodeErrorEnvelope(
            code: 'DIV_ZERO',
            message: 'cannot divide by zero',
          );
        }
        return null;
      };

      final channel = MethodChannel('ctr/math', messenger: messenger);
      expect(await channel.invokeMethod<int>('add', <int>[2, 3]), 5);
      await expectLater(
        channel.invokeMethod<int>('fail'),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'DIV_ZERO')
              .having((e) => e.message, 'message', 'cannot divide by zero'),
        ),
      );
      await expectLater(
        channel.invokeMethod<int>('unknown'),
        throwsA(isA<MissingPluginException>()),
      );
    });

    test(
      'setMethodCallHandler encodes success, PlatformException, MissingPluginException, and removal',
      () async {
        final messenger = _InMemoryMessenger();
        const codec = StandardMethodCodec();
        final channel = MethodChannel('ctr/service', messenger: messenger);

        channel.setMethodCallHandler((call) async {
          switch (call.method) {
            case 'ping':
              return 'pong:${call.arguments}';
            case 'fail':
              throw const PlatformException(
                code: 'BAD_STATE',
                message: 'service unavailable',
                details: {'retry': false},
              );
            case 'missing':
              throw const MissingPluginException('not implemented');
            default:
              return null;
          }
        });

        final okBytes = await messenger.simulateNativeSend(
          'ctr/service',
          codec.encodeMethodCall(const MethodCall('ping', 42)),
        );
        expect(codec.decodeEnvelope(okBytes!), 'pong:42');

        final errBytes = await messenger.simulateNativeSend(
          'ctr/service',
          codec.encodeMethodCall(const MethodCall('fail')),
        );
        expect(
          () => codec.decodeEnvelope(errBytes!),
          throwsA(
            isA<PlatformException>()
                .having((e) => e.code, 'code', 'BAD_STATE')
                .having((e) => e.message, 'message', 'service unavailable')
                .having((e) => e.details, 'details', {'retry': false}),
          ),
        );

        final unhandledBytes = await messenger.simulateNativeSend(
          'ctr/service',
          codec.encodeMethodCall(const MethodCall('missing')),
        );
        expect(unhandledBytes, isNull);

        channel.setMethodCallHandler(null);
        expect(messenger.dartHandlers.containsKey('ctr/service'), isFalse);
        expect(
          await messenger.simulateNativeSend(
            'ctr/service',
            codec.encodeMethodCall(const MethodCall('ping', 1)),
          ),
          isNull,
        );
      },
    );

    test(
      'BasicMessageChannel send round-trips, returns null when unhandled, and removes handler',
      () async {
        final messenger = _InMemoryMessenger();
        const codec = StandardMessageCodec();
        final channel = BasicMessageChannel<Object?>(
          'ctr/messages',
          codec,
          messenger: messenger,
        );

        expect(await channel.send('hello'), isNull);

        messenger.nativeHandlers['ctr/messages'] = (bytes) async {
          final decoded = codec.decodeMessage(bytes);
          return codec.encodeMessage('echo:$decoded');
        };
        expect(await channel.send('hello'), 'echo:hello');

        channel.setMessageHandler((message) async => 'ack:$message');
        expect(messenger.dartHandlers.containsKey('ctr/messages'), isTrue);
        channel.setMessageHandler(null);
        expect(messenger.dartHandlers.containsKey('ctr/messages'), isFalse);
        expect(
          await messenger.simulateNativeSend(
            'ctr/messages',
            codec.encodeMessage('after-remove'),
          ),
          isNull,
        );
      },
    );

    test(
      'receives native-to-Dart events and replies on BasicMessageChannel',
      () async {
        final messenger = _InMemoryMessenger();
        const codec = StandardMessageCodec();
        final channel = BasicMessageChannel<Object?>(
          'ctr/events',
          codec,
          messenger: messenger,
        );
        final received = <Object?>[];
        channel.setMessageHandler((message) async {
          received.add(message);
          return 'ack:$message';
        });

        final replyBytes = await messenger.simulateNativeSend(
          'ctr/events',
          codec.encodeMessage('button-a'),
        );
        expect(received, ['button-a']);
        expect(codec.decodeMessage(replyBytes), 'ack:button-a');
      },
    );
  });

  group('hook/build.dart', () {
    late Directory stubDir;
    late String fakeCc;
    late String fakeAr;
    final hookScript = _join(
      _packageRoot.path,
      'hook${Platform.pathSeparator}build.dart',
    );
    final packageRootPath = _packageRoot.path.endsWith(Platform.pathSeparator)
        ? _packageRoot.path.substring(0, _packageRoot.path.length - 1)
        : _packageRoot.path;

    setUpAll(() async {
      stubDir = _testFolder('channels-hook-stubs-');
      fakeCc = await _compileStubTool(stubDir, 'cc');
      fakeAr = await _compileStubTool(stubDir, 'ar');
    });

    Future<ProcessResult> runHook({
      String? configPath,
      bool ctrTarget = false,
      Map<String, String>? environment,
    }) => Process.run(Platform.resolvedExecutable, [
      if (ctrTarget) '-Ddartbrew.target=ctr',
      hookScript,
      if (configPath != null) '--config=$configPath',
    ], environment: environment);

    File writeInput(
      Directory work, {
      required String outDirShared,
      required String outFile,
      String linkModePreference = 'static',
      bool includeCompiler = true,
    }) => File(_join(work.path, 'input.json'))
      ..writeAsStringSync(
        jsonEncode({
          'package_root': packageRootPath,
          'out_dir_shared': outDirShared,
          'out_file': outFile,
          'config': {
            'extensions': {
              'code_assets': {
                'link_mode_preference': linkModePreference,
                if (includeCompiler) 'c_compiler': {'cc': fakeCc, 'ar': fakeAr},
              },
            },
          },
        }),
      );

    List<Map<String, Object?>> readToolLog(File logFile) => logFile.existsSync()
        ? [
            for (final line in const LineSplitter().convert(
              logFile.readAsStringSync(),
            ))
              if (line.trim().isNotEmpty)
                jsonDecode(line) as Map<String, Object?>,
          ]
        : const [];

    test('exits 64 when --config is missing or empty', () async {
      final missing = await runHook();
      expect(missing.exitCode, 64);
      expect(missing.stderr, contains('--config='));

      final empty = await runHook(configPath: '');
      expect(empty.exitCode, 64);
      expect(empty.stderr, contains('--config='));
    });

    test('host mode emits empty assets and dependencies', () async {
      final work = _testFolder('hook-host-');
      final outShared = _join(work.path, 'shared');
      final outFile = _join(
        work.path,
        'out${Platform.pathSeparator}output.json',
      );
      final input = writeInput(work, outDirShared: outShared, outFile: outFile);

      final result = await runHook(configPath: input.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final output =
          jsonDecode(File(outFile).readAsStringSync()) as Map<String, Object?>;
      expect(output['assets'], isEmpty);
      expect(output['dependencies'], isEmpty);
    });

    test('CTR mode without c_compiler fails loudly', () async {
      final work = _testFolder('hook-nocc-');
      final outShared = _join(work.path, 'shared');
      final outFile = _join(work.path, 'output.json');
      final input = writeInput(
        work,
        outDirShared: outShared,
        outFile: outFile,
        includeCompiler: false,
      );

      final result = await runHook(configPath: input.path, ctrTarget: true);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('requires a C compiler'));
    });

    test(
      'CTR static mode compiles .o, removes stale .a, runs ar rcs, and emits static asset',
      () async {
        final work = _testFolder('hook-static-');
        final outShared = _join(work.path, 'shared');
        final outFile = _join(work.path, 'output.json');
        final logFile = File(_join(work.path, 'tools.jsonl'));
        final staleArchive = File(_join(outShared, 'libdartbrew_channel.a'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('STALE');
        final input = writeInput(
          work,
          outDirShared: outShared,
          outFile: outFile,
          linkModePreference: 'static',
        );

        final result = await runHook(
          configPath: input.path,
          ctrTarget: true,
          environment: {'FAKE_TOOL_LOG': logFile.path},
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(staleArchive.readAsStringSync(), 'stub-ar-artifact');

        final calls = readToolLog(logFile);
        expect(calls, hasLength(2));
        expect(calls[0]['tool'], 'cc');
        expect(calls[0]['args'], containsAll(['-O2', '-c']));
        expect(calls[1]['tool'], 'ar');
        expect(calls[1]['existedBefore'], isFalse);
        expect((calls[1]['args']! as List<Object?>).first, 'rcs');

        final output =
            jsonDecode(File(outFile).readAsStringSync())
                as Map<String, Object?>;
        final assets = (output['assets']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(assets, hasLength(1));
        expect(assets.single['type'], 'code_assets/code');
        final encoding = assets.single['encoding']! as Map<String, Object?>;
        expect(encoding['link_mode'], {'type': 'static'});
        expect(encoding['file'], endsWith('/libdartbrew_channel.a'));
        expect(output['dependencies'], [
          '$packageRootPath/native/dartbrew_channel.c',
          '$packageRootPath/native/dartbrew_channel.h',
        ]);
      },
    );

    test(
      'CTR dynamic mode builds shared library with -fPIC -O2 -shared',
      () async {
        final work = _testFolder('hook-dynamic-');
        final outShared = _join(work.path, 'shared');
        final outFile = _join(work.path, 'output.json');
        final logFile = File(_join(work.path, 'tools.jsonl'));
        final input = writeInput(
          work,
          outDirShared: outShared,
          outFile: outFile,
          linkModePreference: 'dynamic',
        );

        final result = await runHook(
          configPath: input.path,
          ctrTarget: true,
          environment: {'FAKE_TOOL_LOG': logFile.path},
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');

        final calls = readToolLog(logFile);
        expect(calls, hasLength(1));
        expect(calls.single['tool'], 'cc');
        expect(calls.single['args'], containsAll(['-fPIC', '-O2', '-shared']));

        final output =
            jsonDecode(File(outFile).readAsStringSync())
                as Map<String, Object?>;
        final assets = (output['assets']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(assets, hasLength(1));
        final encoding = assets.single['encoding']! as Map<String, Object?>;
        expect(encoding['link_mode'], {'type': 'dynamic_loading_bundle'});
        expect(encoding['file'], endsWith('/libdartbrew_channel.so'));
      },
    );

    test('propagates non-zero exit code from cc and ar', () async {
      final work = _testFolder('hook-exit-');
      final outShared = _join(work.path, 'shared');
      final outFile = _join(work.path, 'output.json');
      final input = writeInput(
        work,
        outDirShared: outShared,
        outFile: outFile,
        linkModePreference: 'static',
      );

      final ccFail = await runHook(
        configPath: input.path,
        ctrTarget: true,
        environment: {'FAKE_CC_EXIT': '7'},
      );
      expect(ccFail.exitCode, 7);
      expect(ccFail.stderr, contains('cc failed intentionally with 7'));
      expect(File(outFile).existsSync(), isFalse);

      final arFail = await runHook(
        configPath: input.path,
        ctrTarget: true,
        environment: {'FAKE_AR_EXIT': '9'},
      );
      expect(arFail.exitCode, 9);
      expect(arFail.stderr, contains('ar failed intentionally with 9'));
      expect(File(outFile).existsSync(), isFalse);
    });
  });
}
