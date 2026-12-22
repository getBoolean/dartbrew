import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';

void main() {
  late FakeSdk fake;
  late Directory work;
  late SdkStageRunner run;

  setUp(() async {
    fake = fakeSdk(tools: {'kernel': 0, 'ld': 3});
    final sdk = await NativeSdk.load(fake.root.path);
    work = Directory.systemTemp.createTempSync('dartbrew-work-');
    final progressFile = File('${work.path}.progress');
    final progress = progressFile.openWrite();
    addTearDown(() async {
      await progress.close();
      progressFile.deleteSync();
      work.deleteSync(recursive: true);
    });
    run = SdkStageRunner(sdk, work, start: startStub, progress: progress);
  });

  List<dynamic> commands() =>
      jsonDecode(File(p.join(work.path, 'commands.json')).readAsStringSync())
          as List<dynamic>;

  test('records each stage and writes its log', () async {
    await run('kernel', ['--output=a.dill', 'main.dart'], 'kernel');
    expect(fake.calls('kernel'), [
      ['--output=a.dill', 'main.dart'],
    ]);
    final log = File(p.join(work.path, 'kernel.log')).readAsStringSync();
    expect(log, contains('kernel stdout'));
    expect(log, contains('kernel stderr'));
    expect(commands(), [
      {
        'stage': 'kernel',
        'executable': p.join(
          fake.root.resolveSymbolicLinksSync(),
          'tools',
          'kernel.dart',
        ),
        'arguments': ['--output=a.dill', 'main.dart'],
      },
    ]);
  });

  test('a failing tool throws with the stage name and its log', () async {
    await run('kernel', [], 'kernel');
    await expectLater(
      run(
        'ld',
        ['-o', 'app.elf'],
        'link',
        executable: p.join(fake.root.path, 'tools', 'ld.dart'),
      ),
      throwsA(
        isA<StageFailure>()
            .having((e) => e.stage, 'stage', 'link')
            .having((e) => e.errorCode, 'errorCode', 3)
            .having(
              (e) => e.message,
              'message',
              'link failed (3); see ${p.join(work.path, 'link.log')}',
            ),
      ),
    );
    expect(
      File(p.join(work.path, 'link.log')).readAsStringSync(),
      contains('ld stderr'),
    );
    expect(commands().map((c) => (c as Map<String, dynamic>)['stage']), [
      'kernel',
      'link',
    ]);
  });

  test('closes the stage log file even when stdout errors', () async {
    final sdk = await NativeSdk.load(fake.root.path);
    final failing = SdkStageRunner(
      sdk,
      work,
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async => _BrokenOutputProcess(),
    );
    await expectLater(failing('kernel', [], 'broken'), throwsStateError);
    // Deleting the log immediately proves the handle was closed (even on Windows).
    final logFile = File(p.join(work.path, 'broken.log'));
    expect(logFile.existsSync(), isTrue);
    logFile.deleteSync();
  });

  test('rejects stage names containing path traversal or separators', () async {
    for (final bad in ['../escape', r'..\escape', 'a/b', '', '.hidden']) {
      await expectLater(run('kernel', [], bad), throwsA(isA<ArgumentError>()));
    }
  });

  test('refuses to write into a symlinked work directory', () async {
    final sdk = await NativeSdk.load(fake.root.path);
    final outside = Directory.systemTemp.createTempSync('dartbrew-stage-');
    addTearDown(() => outside.deleteSync(recursive: true));
    final linkedWork = p.join(work.path, 'linked-work');
    if (Platform.isWindows) {
      final result = Process.runSync('cmd', [
        '/c',
        'mklink',
        '/J',
        linkedWork,
        outside.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } else {
      Link(linkedWork).createSync(outside.path);
    }
    final linkedRunner = SdkStageRunner(
      sdk,
      Directory('$linkedWork${Platform.pathSeparator}'),
      start: startStub,
    );
    await expectLater(
      linkedRunner('kernel', [], 'kernel'),
      throwsA(isA<FileSystemException>()),
    );
    expect(File(p.join(outside.path, 'commands.json')).existsSync(), isFalse);
  });
}

final class _BrokenOutputProcess implements Process {
  @override
  Stream<List<int>> get stdout => Stream<List<int>>.error(StateError('boom'));
  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();
  @override
  Future<int> get exitCode => Future<int>.value(1);
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}
