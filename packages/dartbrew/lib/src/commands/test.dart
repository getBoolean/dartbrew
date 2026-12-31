import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../device/device.dart';
import '../device/device_choice.dart';
import '../device/device_runner.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../process/process.dart';
import '../process/stage_runner.dart';
import '../targets/ctr/azahar.dart';
import '../targets/ctr/netloader.dart';
import '../targets/ctr/paired_link.dart';
import '../targets/ctr/pipeline.dart';
import '../targets/ctr/project_pubspec.dart';
import '../targets/ctr/test_entrypoint.dart';
import '../test_runner/reporter.dart';
import '../test_runner/selection.dart';
import 'test_config.dart';

/// The exit code of a `test --reporter json` run the user interrupted:
/// 128 + SIGINT, as shells report a process stopped with Ctrl-C.
const interruptedExitCode = 130;

/// The `test` command, ready for `CommandRunner.addCommand`.
///
/// See [DeviceRunner] for [start], [transport], [listenAddress],
/// [deadlines], [settle], [azaharHost] and [input]. The report goes to
/// [out]; build progress, prompts and warnings go to [err].
///
/// With `--reporter json`, each event of [interrupts] (such as Ctrl-C)
/// ends the report with its `done` event and then calls [exitProcess] with
/// [interruptedExitCode]; null [interrupts] watches nothing. [exitProcess]
/// defaults to flushing standard output and exiting.
Command<int> testCommand({
  Map<String, String>? environment,
  ProcessStarter start = startProcess,
  DeviceTransport Function() transport = NetloaderClient.new,
  DeviceTransport Function() linkTransport = PairedLink.new,
  InternetAddress? listenAddress,
  RunDeadlines deadlines = const RunDeadlines(),
  Duration settle = const Duration(seconds: 1),
  AzaharHost? azaharHost,
  Stream<List<int>> Function()? input,
  Stream<Object?> Function()? interrupts,
  Future<void> Function(int exitCode) exitProcess = _exitProcess,
  StringSink? out,
  StringSink? err,
}) => _TestCommand(
  DeviceRunner(
    start: start,
    environment: environment,
    transport: transport,
    linkTransport: linkTransport,
    listenAddress: listenAddress,
    deadlines: deadlines,
    settle: settle,
    azaharHost: azaharHost,
    input: input,
  ),
  start,
  interrupts,
  exitProcess,
  out ?? stdout,
  err ?? stderr,
);

Future<void> _exitProcess(int exitCode) async {
  await stdout.flush();
  exit(exitCode);
}

class _TestCommand extends Command<int> {
  final DeviceRunner _runner;
  final ProcessStarter _start;
  final Stream<Object?> Function()? _interrupts;
  final Future<void> Function(int exitCode) _exitProcess;
  final StringSink _out;
  final StringSink _err;

  _TestCommand(
    this._runner,
    this._start,
    this._interrupts,
    this._exitProcess,
    this._out,
    this._err,
  ) {
    addDeviceRunOptions(
      argParser,
      defaultEnableAsserts: true,
      runTimeoutOption: 'run-timeout',
    );
    argParser
      ..addMultiOption(
        'name',
        abbr: 'n',
        help:
            'Run only tests whose name matches this regular expression. '
            'If given more than once, a test must match all of them.',
        splitCommas: false,
      )
      ..addMultiOption(
        'plain-name',
        abbr: 'N',
        help:
            'Run only tests whose name contains this text. If given more '
            'than once, a test must contain all of them.',
        splitCommas: false,
      )
      ..addMultiOption(
        'tags',
        abbr: 't',
        help: 'Run only tests associated with the specified tags.',
        splitCommas: false,
      )
      ..addMultiOption(
        'exclude-tags',
        abbr: 'x',
        help: 'Do not run tests associated with the specified tags.',
        splitCommas: false,
      )
      ..addMultiOption(
        'preset',
        abbr: 'P',
        help: 'The configuration preset(s) to use from dart_test.yaml.',
        splitCommas: false,
      )
      ..addOption(
        'timeout',
        help: 'The default test timeout. For example: 15s, 2x, none.',
        valueHelp: 'duration',
      )
      ..addFlag(
        'fail-fast',
        negatable: false,
        help: 'Stop running tests after the first failure.',
      )
      ..addFlag(
        'run-skipped',
        negatable: false,
        help: 'Run skipped tests instead of skipping them.',
      )
      ..addFlag(
        'chain-stack-traces',
        defaultsTo: true,
        help: 'Use chained stack traces to provide greater exception details.',
      )
      ..addFlag(
        'verdict',
        negatable: false,
        help: 'Write run.json and verdict.json next to the test application.',
      )
      ..addFlag(
        'allow-insecure-hybrid',
        negatable: false,
        help:
            'Allow plaintext LAN hybrid tests (spawnHybridUri and '
            'spawnHybridCode) on consoles without TLS.',
      )
      ..addFlag(
        'color',
        defaultsTo: null,
        help: 'Whether to use terminal colors in the test output.',
      )
      ..addOption(
        'test-randomize-ordering-seed',
        help:
            'Use the specified seed to randomize the execution order of test '
            'cases. Pass "random" to pick a random seed.',
        valueHelp: 'seed',
      )
      ..addOption(
        'reporter',
        abbr: 'r',
        help: 'How results are shown.',
        allowed: allowedTestReporters,
        allowedHelp: {
          'compact': 'A single line per test, with a summary.',
          'expanded': 'A separate line for each update.',
          'failures-only': 'A separate line for failing tests only.',
          'silent': 'No output; exit code still reflects the test results.',
          'json': 'The machine-readable JSON reporter protocol of dart test.',
        },
        defaultsTo: 'compact',
      );
  }

  @override
  String get name => 'test';

  @override
  String get description => 'Run package:test tests on a device.';

  @override
  String get invocation => 'dartbrew test [arguments] [<paths>...]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final settings = DeviceRunSettings.parse(
      args,
      usage,
      globalResults: globalResults,
      runTimeoutOption: 'run-timeout',
    );
    if (settings.buildOnly && args.flag('verdict')) {
      throw UsageException(
        '--build-only cannot be combined with --verdict.',
        usage,
      );
    }
    final project = settings.project;
    final yamlConfig = loadDartTestConfig(project);
    final plan = mergeTestConfiguration(
      args,
      yamlConfig,
      usage,
      defaultColor:
          identical(_out, stdout) &&
          stdout.hasTerminal &&
          stdout.supportsAnsiEscapes,
    );
    for (final notice in plan.notices) {
      _err.writeln(notice);
    }

    final suites = selectTestSuites(project, plan.requestedPaths, usage);
    if (suites.isEmpty) {
      _err.writeln(
        plan.requestedPaths.isEmpty
            ? 'No test files were found in ${p.join(project, 'test')}.'
            : 'No test files were found at the given paths.',
      );
      return noTestsRanExitCode;
    }

    if (_testEntrypointWarning(project) case final warning?) {
      _err.writeln(warning);
    }

    final allowInsecureHybrid = args.flag('allow-insecure-hybrid');
    final enableHybrid = switch (settings.device) {
      Azahar() => true,
      ConsoleAt() || DiscoverConsole() => settings.tls || allowInsecureHybrid,
    };

    if (settings.buildOnly) {
      final entry = _writeEntrypoint(
        project,
        suites,
        plan.entrypointConfig,
        firstId: 0,
      );
      try {
        await _runner.build(
          settings,
          entry: entry.path,
          fixture: _fixture(project, entry.path),
          enableHybrid: enableHybrid,
          err: _err,
          buildDirectory: 'test',
        );
      } on DartbrewException catch (error) {
        _err.writeln(error.message);
        return error.exitCode;
      }
      return 0;
    }

    final json = plan.reporter == 'json';
    final renderer = switch (plan.reporter) {
      'json' => JsonRenderer(_out, _err, pid: pid),
      'expanded' => ExpandedRenderer(_out, color: plan.color),
      'failures-only' => FailuresOnlyRenderer(_out, color: plan.color),
      'silent' => const SilentRenderer(),
      _ => CompactRenderer(_out, color: plan.color),
    };
    final session = TestSession(renderer)..begin(suites.length);
    final buildProcesses = json && _interrupts != null
        ? BuildProcesses(_start)
        : null;
    Future<void>? exiting;
    Future<void> stop(BuildProcesses processes) async {
      session.stop();
      await processes.cancelAndWait();
      await _exitProcess(interruptedExitCode);
    }

    final interrupted = buildProcesses == null
        ? null
        : _interrupts!().listen((_) => exiting ??= stop(buildProcesses));
    try {
      return await _runTests(
        settings,
        session,
        suites,
        baseConfig: plan.entrypointConfig,
        writeVerdict: args.flag('verdict'),
        enableHybrid: enableHybrid,
        buildProcesses: buildProcesses,
      );
    } finally {
      session.stop();
      await exiting;
      await interrupted?.cancel();
    }
  }

  /// Builds and runs [selected] suites on the device, reporting to [session],
  /// and returns the exit code. A file that fails to compile on its own is
  /// reported as a load error and the rest run without it.
  Future<int> _runTests(
    DeviceRunSettings settings,
    TestSession session,
    List<SelectedTestSuite> selected, {
    required TestEntrypointConfig baseConfig,
    required bool writeVerdict,
    required bool enableHybrid,
    required BuildProcesses? buildProcesses,
  }) async {
    final project = settings.project;
    var suites = selected;
    DeviceRun run;
    var checked = false;
    while (true) {
      final entry = _writeEntrypoint(
        project,
        suites,
        baseConfig,
        firstId: session.nextId,
      );
      try {
        run = await _runner(
          settings,
          entry: entry.path,
          fixture: _fixture(project, entry.path),
          enableHybrid: enableHybrid,
          onOutput: session.addOutput,
          onError: session.addOutput,
          err: _err,
          buildDirectory: 'test',
          buildProcesses: buildProcesses,
        );
        break;
      } on DartbrewException catch (error) {
        _err.writeln(error.message);
        return error.exitCode;
      } on StageFailure catch (error) {
        if (checked || error.stage != 'kernel') rethrow;
        checked = true;
        final uniqueFiles = {for (final suite in suites) suite.file}.toList();
        final failures = await BuildProcesses.scoped(
          _start,
          (scope) => _findLoadErrors(settings, uniqueFiles, scope.start),
          parent: buildProcesses,
        );
        if (failures.isEmpty) rethrow;
        failures.forEach(
          (file, message) =>
              session.loadError(_suitePath(project, file), message),
        );
        suites = [
          for (final suite in suites)
            if (!failures.containsKey(suite.file)) suite,
        ];
        if (suites.isEmpty) return session.finish();
      }
    }
    final result = run.result;
    final exited = result.verdict.exitCode;
    final code = session.finish(
      runExitCode: result.exit.code,
      runMessage:
          result.exit.message ??
          result.verdict.reason ??
          (exited == null ? null : 'exit code $exited'),
    );
    // A program that ended with exit(n), n != 0, makes the command exit n.
    final exitCode = code != 0 && exited != null && exited != 0
        ? result.exit.code
        : code;
    if (writeVerdict) run.writeVerdict(testExitCode: exitCode);
    return exitCode;
  }

  /// Compiles each of [files] to kernel on its own with the target's kernel
  /// tool, and returns the compiler output of each file that fails.
  ///
  /// This is the tool and platform the combined build used, so a file fails
  /// here exactly when it would fail there; host `dart compile kernel`
  /// would check against host libraries, and `dart analyze` reports a
  /// different set of errors.
  Future<Map<String, String>> _findLoadErrors(
    DeviceRunSettings settings,
    List<String> files,
    ProcessStarter start,
  ) async {
    final sdk = _runner.sdk!;
    final workPath = ensureSafeProjectPath(settings.project, const [
      '.dart_tool',
      'dartbrew',
      'test',
      'check',
    ]);
    final work = Directory(workPath);
    if (work.existsSync()) work.deleteSync(recursive: true);
    work.createSync(recursive: true);
    final explicitPackages = settings.buildOptions.packagesPath;
    final packages = File(
      explicitPackages ??
          ensureSafeProjectPath(settings.project, const [
            '.dart_tool',
            'package_config.json',
          ], expectFile: true),
    );
    final runner = SdkStageRunner(sdk, work, start: start);
    final nativeAssetsPath = ensureSafeProjectPath(settings.project, [
      '.dart_tool',
      'dartbrew',
      'test',
      'ctr',
      settings.mode.name,
      'work',
      'hooks',
      'native_assets.yaml',
    ], expectFile: true);
    final nativeAssets = File(nativeAssetsPath).existsSync()
        ? nativeAssetsPath
        : null;
    final failures = <String, String>{};
    for (var i = 0; i < files.length; i++) {
      final stage = 'check-$i';
      try {
        await runner(
          'kernel',
          kernelArguments(
            sdk,
            mode: settings.mode,
            packageConfig: packages,
            output: p.join(work.path, '$stage.dill'),
            entry: files[i],
            defines: settings.buildOptions.defines,
            enableAsserts: settings.buildOptions.enableAsserts,
            experiments: settings.buildOptions.experiments,
            verbosity: settings.buildOptions.verbosity,
            nativeAssets: nativeAssets,
          ),
          stage,
        );
      } on ProcessException {
        final log = File(p.join(work.path, '$stage.log'));
        failures[files[i]] = log.existsSync()
            ? log.readAsStringSync().trimRight()
            : 'The kernel compiler failed.';
      }
    }
    return failures;
  }

  /// A warning that [project]'s resolved `test_api` may not work with the
  /// test entrypoint, or null when it should.
  static String? _testEntrypointWarning(String project) {
    final testApi = resolvedTestApiVersion(project);
    if (testApi == null || isTestedTestApi(testApi)) return null;
    return 'Warning: this project resolves test_api $testApi, but dartbrew '
        'test is tested with test_api $testedTestApi. If the test build '
        'fails or results look wrong, use a test package version that '
        'resolves test_api $testedTestApi.';
  }

  static File _writeEntrypoint(
    String project,
    List<SelectedTestSuite> suites,
    TestEntrypointConfig baseConfig, {
    required int firstId,
  }) => writeTestEntrypoint(
    project: project,
    testFiles: [for (final suite in suites) suite.file],
    config: TestEntrypointConfig(
      names: baseConfig.names,
      plainNames: baseConfig.plainNames,
      tags: baseConfig.tags,
      excludeTags: baseConfig.excludeTags,
      timeout: baseConfig.timeout,
      skip: baseConfig.skip,
      skipReason: baseConfig.skipReason,
      retry: baseConfig.retry,
      addTags: baseConfig.addTags,
      verboseTrace: baseConfig.verboseTrace,
      failFast: baseConfig.failFast,
      runSkipped: baseConfig.runSkipped,
      chainStackTraces: baseConfig.chainStackTraces,
      foldStackFrames: baseConfig.foldStackFrames,
      tagRules: baseConfig.tagRules,
      randomizeOrderingSeed: baseConfig.randomizeOrderingSeed,
      suiteFilters: [for (final suite in suites) suite.filter],
      firstId: firstId,
      // Keep the generated entrypoint device-independent so `--build-only`
      // warms the build cache across Azahar and console runs. Runtime access
      // is gated by DeviceRunner's `enableHybrid` flag.
      enableHybrid: true,
    ),
  );

  static String _suitePath(String project, String file) =>
      posixRelative(file, from: project);

  /// The application identity token: the project's, marked as a test build
  /// so it does not overwrite the `run` application on the SD card.
  static String _fixture(String project, String entry) {
    const suffix = '-test';
    const maxBase = fixtureMaxLength - suffix.length;
    final base = fixtureFor(project, entry);
    return '${base.length > maxBase ? base.substring(0, maxBase) : base}'
        '$suffix';
  }
}
