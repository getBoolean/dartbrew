import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../cache/cache_lock.dart';
import '../commands/build_options.dart';
import '../commands/target_option.dart';
import '../errors.dart';
import '../hot_reload/vm_service_uri.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/azahar.dart';
import '../targets/ctr/azahar_device.dart';
import '../targets/ctr/build_cache.dart';
import '../targets/ctr/console_device.dart';
import '../targets/ctr/netloader.dart';
import '../targets/ctr/paired_link.dart';
import '../targets/ctr/pipeline.dart';
import '../targets/ctr/project_pubspec.dart';
import '../sdk/devkitpro.dart';
import '../../sdk_manifest.dart' show SdkTool;
import '../test_runner/hybrid_host.dart';
import 'device.dart';
import 'device_choice.dart';
import 'run_identity.dart';
import 'tls_session.dart';
import 'transport.dart';
import 'verdict.dart' show IsolateLifecycleState;

/// The default TCP port the host listens on for the app's connection; the
/// port `3dslink -s` uses, so one firewall rule covers both.
const defaultHostPort = 17491;

/// Adds the options shared by commands that build and run on a device
/// (`run`, `test`): target, mode (JIT on a console, AOT in Azahar), device,
/// wait, run timeout, host port, Azahar path, project directory, offline,
/// build options (`-D`, `--[no-]enable-asserts`, `-p`, `--verbosity`), and SDK.
void addDeviceRunOptions(
  ArgParser parser, {
  bool defaultEnableAsserts = false,
  String runTimeoutOption = 'timeout',
}) {
  addTargetOption(parser);
  parser
    ..addFlag(
      'link',
      negatable: false,
      help: 'Upload to a paired dartbrew-link console.',
    )
    ..addOption(
      'mode',
      help:
          'How the program is compiled. Defaults to jit on a console and '
          'aot in Azahar.',
      allowed: [BuildMode.jit.name, BuildMode.aot.name],
      allowedHelp: {
        'jit': 'Kernel file run by the JIT VM; builds faster.',
        'aot': 'Ahead-of-time snapshot linked into the application.',
      },
    )
    ..addOption(
      'device',
      abbr: 'd',
      help:
          'The device to run on: a console\'s IPv4 address, "console" to '
          'find one on the local network, or "azahar" for the Azahar '
          'emulator.',
      valueHelp: 'device',
      defaultsTo: 'console',
    )
    ..addOption(
      'wait',
      help: 'Seconds to wait for a console\'s netloader to answer.',
      defaultsTo: '30',
    )
    ..addOption(
      runTimeoutOption,
      help: 'Seconds the program may run before the run is stopped.',
      valueHelp: 's',
    )
    ..addOption(
      'host-port',
      help: 'TCP port this computer listens on for the program\'s output.',
      defaultsTo: '$defaultHostPort',
    )
    ..addOption(
      'azahar',
      help:
          'The Azahar executable for -d azahar; defaults to '
          'DARTBREW_AZAHAR, then azahar on PATH.',
      valueHelp: 'path',
    )
    ..addOption(
      'project-directory',
      help: "The project's root; defaults to the current directory.",
      valueHelp: 'dir',
    )
    ..addFlag(
      'offline',
      negatable: false,
      help: 'Resolve packages using only the local pub cache.',
    )
    ..addFlag(
      'build-only',
      negatable: false,
      help: 'Build and cache the application without launching a device.',
    )
    ..addFlag(
      'tls',
      defaultsTo: true,
      help:
          'Encrypt host output, hybrid tests, and VM Service connections '
          'with ephemeral session-pinned TLS.',
    );
  addBuildOptions(parser, defaultEnableAsserts: defaultEnableAsserts);
  addSdkOption(parser);
}

/// The validated options added by [addDeviceRunOptions].
final class DeviceRunSettings {
  final BuildMode mode;
  final DeviceChoice device;
  final bool paired;

  /// How long discovery waits for a console to answer.
  final Duration wait;
  final Duration? timeout;
  final int hostPort;

  /// The resolved project root.
  final String project;
  final bool offline;
  final bool buildOnly;
  final bool tls;
  final BuildOptions buildOptions;
  final String sdkPath;

  const DeviceRunSettings({
    required this.mode,
    required this.device,
    this.paired = false,
    required this.wait,
    required this.timeout,
    required this.hostPort,
    required this.project,
    required this.offline,
    this.buildOnly = false,
    this.tls = true,
    this.buildOptions = const BuildOptions(),
    required this.sdkPath,
  });

  /// Returns a copy with [project] replaced.
  DeviceRunSettings withProject(String project) => DeviceRunSettings(
    mode: mode,
    device: device,
    paired: paired,
    wait: wait,
    timeout: timeout,
    hostPort: hostPort,
    project: project,
    offline: offline,
    buildOnly: buildOnly,
    tls: tls,
    buildOptions: buildOptions,
    sdkPath: sdkPath,
  );

  /// Reads and checks [args]; throws a [UsageException] with [usage] when an
  /// option is invalid.
  factory DeviceRunSettings.parse(
    ArgResults args,
    String usage, {
    ArgResults? globalResults,
    String runTimeoutOption = 'timeout',
  }) {
    Duration? seconds(String option, {bool allowZero = false}) {
      final text = args.option(option);
      if (text == null) return null;
      final value = num.tryParse(text);
      if (value == null ||
          !value.isFinite ||
          value < 0 ||
          (value == 0 && !allowZero) ||
          value > 86400 * 365 ||
          !(value * 1000).isFinite) {
        throw UsageException('--$option must be a number of seconds.', usage);
      }
      return Duration(milliseconds: (value * 1000).round());
    }

    final hostPort = int.tryParse(args.option('host-port')!);
    if (hostPort == null || hostPort < 1 || hostPort > 65535) {
      throw UsageException(
        '--host-port must be a port from 1 to 65535.',
        usage,
      );
    }
    final device =
        DeviceChoice.tryParse(
          args.option('device')!,
          azaharPath: args.option('azahar'),
        ) ??
        (throw UsageException(
          '-d must be "console", "azahar" or a console\'s IPv4 address.',
          usage,
        ));
    final mode = switch (args.option('mode')) {
      final named? => BuildMode.values.byName(named),
      null => switch (device) {
        Azahar() => BuildMode.aot,
        ConsoleAt() || DiscoverConsole() => BuildMode.jit,
      },
    };
    if (device is Azahar && mode == BuildMode.jit) {
      // The JIT VM publishes code with Luma3DS's custom cache SVC, which
      // Azahar's emulated kernel does not provide; the VM aborts at startup.
      throw UsageException(
        'JIT needs Luma3DS, which Azahar does not emulate. Use --mode aot '
        'in Azahar, or run JIT on a console.',
        usage,
      );
    }
    if (args.flag('link') && device is Azahar) {
      throw UsageException('--link needs a console.', usage);
    }
    return DeviceRunSettings(
      paired: args.flag('link'),
      mode: mode,
      device: device,
      wait: seconds('wait', allowZero: true)!,
      timeout: seconds(runTimeoutOption),
      hostPort: hostPort,
      project: Directory(
        args.option('project-directory') ?? Directory.current.path,
      ).resolveSymbolicLinksSync(),
      offline: args.flag('offline'),
      buildOnly: args.flag('build-only'),
      tls: args.flag('tls'),
      buildOptions: parseBuildOptions(args, usage),
      sdkPath: sdkDirectory(args, globalResults),
    );
  }
}

/// What [DeviceRunner.call] built and how the run went.
final class DeviceRun {
  final CtrBuild build;

  /// The directory holding the application and the `work/` build files.
  final Directory output;

  /// The identity the app was started with.
  final RunIdentity identity;
  final RunResult result;

  const DeviceRun(this.build, this.output, this.identity, this.result);

  /// Save the identity and device verdict without mixing them into the
  /// package:test event stream. A clean program exit can include failed tests.
  String writeVerdict({int? testExitCode}) {
    final fields = {
      'outcome': result.verdict.outcome.name,
      'reason': result.verdict.reason,
      if (result.verdict.noTerminal) 'stream_end': result.streamEnd.name,
      'run_id': identity.runId,
      'artifact_sha256': identity.artifactSha256,
      'sdk_manifest_sha256': build.sdkManifestSha256,
      'exit_code': ?result.verdict.exitCode,
      'test_exit_code': ?testExitCode,
    };
    identity.writeRunRecord(output.path);
    final receipt = jsonEncode({...fields, 'cleanup': result.verdict.cleanup});
    File(p.join(output.path, 'verdict.json')).writeAsStringSync('$receipt\n');
    return jsonEncode(fields);
  }
}

/// Builds an entrypoint, starts it on a device and streams its records.
final class DeviceRunner {
  final ProcessStarter start;
  final Map<String, String>? environment;

  /// Creates the network transport that finds consoles and sends apps.
  final DeviceTransport Function() transport;

  /// Creates the transport for paired `--link` runs.
  final DeviceTransport Function() linkTransport;

  /// Where the host listener binds, or null for the default (see
  /// [listenAddressFor]).
  final InternetAddress? listenAddress;

  /// The connect and idle deadlines. Their `timeout` is replaced by
  /// [DeviceRunSettings.timeout].
  final RunDeadlines deadlines;

  /// How long discovery keeps listening after the first console answers.
  final Duration settle;

  /// The environment, operating system and working directory used to find
  /// Azahar and its SD card; the real host by default.
  final AzaharHost? azaharHost;

  /// Opens the program's stdin, such as the terminal's, to send to the app
  /// while it runs (see [runOnDevice]); null sends none. Dart's own `stdin`
  /// can be listened to once, so one runner serves one run with it.
  final Stream<List<int>> Function()? input;

  NativeSdk? _sdk;
  DeviceRunner({
    this.start = startProcess,
    this.environment,
    this.transport = NetloaderClient.new,
    this.linkTransport = PairedLink.new,
    this.listenAddress,
    this.deadlines = const RunDeadlines(),
    this.settle = const Duration(seconds: 1),
    this.azaharHost,
    this.input,
  });

  /// Where the host listener binds for a run with [settings]: [listenAddress]
  /// when given, else loopback for Azahar, which runs on this host, and all
  /// IPv4 interfaces for a console.
  InternetAddress listenAddressFor(DeviceRunSettings settings) =>
      listenAddress ??
      switch (settings.device) {
        Azahar() => InternetAddress.loopbackIPv4,
        ConsoleAt() || DiscoverConsole() => InternetAddress.anyIPv4,
      };

  /// The SDK the latest [call] loaded, or null before any call has.
  NativeSdk? get sdk => _sdk;

  /// Builds [entry] (or reuses its verified incremental cache entry) without
  /// locating a device, binding a listener socket, or launching.
  Future<CtrBuild> build(
    DeviceRunSettings settings, {
    required String entry,
    String? fixture,
    List<String> appArguments = const [],
    VmServiceLaunchOptions? vmService,
    bool enableHybrid = false,
    KernelCompiler? kernelCompiler,
    required StringSink err,
    String buildDirectory = 'run',
    BuildProcesses? buildProcesses,
  }) => BuildProcesses.scoped(start, (scoped) async {
    encodeRunArguments(appArguments);
    final project = settings.project;
    final sdk = _sdk = await NativeSdk.load(settings.sdkPath);
    final mode = settings.mode;
    final name = fixture ?? fixtureFor(project, entry);
    final pairedLink = settings.paired ? linkTransport() : null;
    final splitTransport = pairedLink is SplitKernelTransport
        ? pairedLink
        : null;
    final isSplitJit = splitTransport != null && mode == BuildMode.jit;
    _validateLaunchArguments(
      settings,
      name,
      mode,
      appArguments,
      vmService: vmService,
      enableHybrid: enableHybrid,
      isSplitJit: isSplitJit,
    );
    return _withBuildLock(
      project: project,
      buildDirectory: buildDirectory,
      mode: mode,
      buildProcesses: scoped,
      action: (parent) async {
        final (:build, output: _) = await _prepareAndBuildLocked(
          settings: settings,
          sdk: sdk,
          entry: entry,
          name: name,
          parent: parent,
          allowSplitJit: isSplitJit,
          kernelCompiler: kernelCompiler,
          err: err,
          buildProcesses: scoped,
        );
        return build;
      },
    );
  }, parent: buildProcesses);

  static void _validateLaunchArguments(
    DeviceRunSettings settings,
    String name,
    BuildMode mode,
    List<String> appArguments, {
    VmServiceLaunchOptions? vmService,
    bool enableHybrid = false,
    bool isSplitJit = false,
  }) {
    final placeholder = RunIdentity(
      schema: 2,
      runId: '0' * 32,
      fixture: name,
      mode: mode,
      compatibility: '0' * 64,
      artifactSha256: '0' * 64,
      buildId: '0' * 64,
      environment: RunEnvironment.hardware,
      arguments: appArguments,
      vmService: vmService == null
          ? null
          : VmServiceLaunchOptions(
              port: vmService.port == 0 ? 65535 : vmService.port,
              stayResident: vmService.stayResident,
            ),
      hybrid: enableHybrid
          ? HybridLaunchOptions(
              token: '0' * 64,
              port: 65535,
              tlsFingerprint: settings.tls ? '0' * 64 : null,
            )
          : null,
      hostTlsSha256: settings.tls ? '0' * 64 : null,
    );
    final worstCaseHostPort = (enableHybrid || settings.hostPort == 0)
        ? 65535
        : settings.hostPort;
    final args = placeholder.launcherArguments(
      worstCaseHostPort,
      hybridHost: enableHybrid ? '255.255.255.255' : null,
      isSplitJit: isSplitJit,
    );
    if (settings.paired) {
      validateRosalinaArguments(args);
    } else {
      encodeArgv(['sdmc:/3ds/dartbrew-$name-${mode.name}.3dsx', ...args]);
    }
  }

  Future<T> _withBuildLock<T>({
    required String project,
    required String buildDirectory,
    required BuildMode mode,
    required BuildProcesses buildProcesses,
    required Future<T> Function(List<String> parent) action,
  }) async {
    final parent = ['.dart_tool', 'dartbrew', buildDirectory, 'ctr'];
    // Work files and the uploaded artifact have stable names. Keep the
    // lock outside the directory that gets cleared on each run.
    ensureSafeProjectPath(project, [
      ...parent,
      '${mode.name}.lock',
    ], expectFile: true);
    final projectRoot = p.normalize(p.absolute(project));
    var current = projectRoot;
    for (final segment in parent) {
      current = p.join(current, segment);
      final before = FileSystemEntity.typeSync(current, followLinks: false);
      if (before == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to follow symbolic link or junction in project build path',
          current,
        );
      }
      if (before == FileSystemEntityType.notFound) {
        Directory(current).createSync();
      }
      final after = FileSystemEntity.typeSync(current, followLinks: false);
      if (after != FileSystemEntityType.directory) {
        throw FileSystemException(
          after == FileSystemEntityType.link
              ? 'Refusing to follow symbolic link or junction in project build path'
              : 'Expected a directory in project build path',
          current,
        );
      }
    }
    return withCacheLock(
      Directory(projectRoot),
      [...parent, '${mode.name}.lock'],
      buildProcesses.check,
      await buildProcesses.windowsJobName(),
      () => action(parent),
    );
  }

  Future<({CtrBuild build, Directory output})> _prepareAndBuildLocked({
    required DeviceRunSettings settings,
    required NativeSdk sdk,
    required String entry,
    required String name,
    required List<String> parent,
    required bool allowSplitJit,
    KernelCompiler? kernelCompiler,
    required StringSink err,
    required BuildProcesses buildProcesses,
  }) async {
    final project = settings.project;
    final projectRoot = p.normalize(p.absolute(project));
    final mode = settings.mode;
    final output = Directory(
      ensureSafeProjectPath(project, [...parent, mode.name]),
    );
    final work = Directory(
      ensureSafeProjectPath(project, [...parent, mode.name, 'work']),
    );
    final expectedApp = File(
      p.join(output.path, 'dartbrew-$name-${mode.name}.3dsx'),
    );
    if (output.existsSync()) {
      for (final staleName in const ['run.json', 'verdict.json']) {
        final stale = File(p.join(output.path, staleName));
        final staleType = FileSystemEntity.typeSync(
          stale.path,
          followLinks: false,
        );
        if (staleType == FileSystemEntityType.notFound) continue;
        if (staleType != FileSystemEntityType.file) {
          throw FileSystemException(
            'Refusing non-regular file or symbolic link in build output',
            stale.path,
          );
        }
        stale.deleteSync();
      }
    }
    final validated = validateCtrBuildInputs(
      project: project,
      entry: entry,
      mode: mode,
      work: work,
      buildOptions: settings.buildOptions,
      warnings: err,
    );
    final devkitPro = await DevkitPro.discover(
      environment: environment,
      start: buildProcesses.start,
    );
    final hasPubspec =
        FileSystemEntity.typeSync(
          p.join(projectRoot, 'pubspec.yaml'),
          followLinks: false,
        ) ==
        FileSystemEntityType.file;
    bool packagesFresh() =>
        settings.buildOptions.packagesPath != null ||
        !hasPubspec ||
        isPackageConfigFresh(projectRoot);
    Future<String?> configDigest() => computeCtrBuildConfigSha256(
      sdk: sdk,
      devkitPro: devkitPro,
      mode: mode,
      fixture: name,
      project: projectRoot,
      entry: entry,
      application: expectedApp,
      allowSplitJit: allowSplitJit,
      buildOptions: settings.buildOptions,
      smdh: validated.smdh,
      declaredAssets: validated.declaredAssets,
      nativeConfig: validated.nativeConfig,
      packageConfig: validated.packageConfig,
    );

    if (kernelCompiler == null && packagesFresh()) {
      final preConfigSha = await configDigest();
      if (preConfigSha != null) {
        final cached = await tryLoadCtrBuildCache(
          output: output,
          work: work,
          sdk: sdk,
          mode: mode,
          fixture: name,
          entry: entry,
          projectRoot: projectRoot,
          allowSplitJit: allowSplitJit,
          expectedApplication: expectedApp,
          expectedConfigSha256: preConfigSha,
          environment: environment,
        );
        if (cached != null) {
          for (final entity in output.listSync(followLinks: false)) {
            final base = p.basename(entity.path);
            if (!base.endsWith('.3dsx') && !base.endsWith('.dill')) continue;
            final type = FileSystemEntity.typeSync(
              entity.path,
              followLinks: false,
            );
            if (entity is Link || type != FileSystemEntityType.file) {
              throw FileSystemException(
                'Refusing symbolic link or non-regular artifact in build output',
                entity.path,
              );
            }
            if (!p.equals(
              p.normalize(entity.path),
              p.normalize(cached.application.path),
            )) {
              File(entity.path).deleteSync();
            }
          }
          return (build: cached, output: output);
        }
      }
    }

    if (output.existsSync()) output.deleteSync(recursive: true);
    work.createSync(recursive: true);
    final build = await buildCtrApplication(
      CtrBuildRequest(
        sdk: sdk,
        project: project,
        entry: entry,
        mode: mode,
        fixture: name,
        work: work,
        application: expectedApp,
        offline: settings.offline,
        allowSplitJit: allowSplitJit,
        buildOptions: settings.buildOptions,
        start: start,
        warnings: err,
        environment: environment,
        processes: buildProcesses,
        devkitPro: devkitPro,
        validatedInputs: validated,
        kernelCompiler: kernelCompiler,
      ),
    );
    if (kernelCompiler == null &&
        build.trackedInputs != null &&
        packagesFresh()) {
      final postConfigSha = await configDigest();
      if (postConfigSha != null) {
        await saveCtrBuildCache(
          output: output,
          build: build,
          configSha256: postConfigSha,
          entry: entry,
          projectRoot: projectRoot,
        );
      }
    }
    return (build: build, output: output);
  }

  /// Loads the SDK, builds [entry] (inside [DeviceRunSettings.project])
  /// into `.dart_tool/dartbrew/<buildDirectory>/ctr/<mode>/` of the project
  /// (reusing a verified cache entry when inputs match, else rebuilt cleanly),
  /// binds the host listener, chooses the device, then launches and streams
  /// the app, passing each output record's text to [onOutput]. Each command
  /// passes its own [buildDirectory] (`run`, `test`) so one command's build
  /// never deletes another's. Runs using the same directory and mode serialize
  /// through the end of the launch.
  ///
  /// The application is named `dartbrew-<fixture>-<mode>.3dsx` so repeated
  /// runs overwrite it on the SD card. [fixture] defaults to [fixtureFor].
  /// Prompts and build progress go to [err]. Throws a [DartbrewException]
  /// when no single device can be used, Azahar or its SD card is not found,
  /// the host port is busy, or the upload or Azahar launch fails; build
  /// failures throw as in [buildCtrApplication]. Azahar is closed when the
  /// run ends or fails.
  Future<DeviceRun> call(
    DeviceRunSettings settings, {
    required String entry,
    String? fixture,
    List<String> appArguments = const [],
    VmServiceLaunchOptions? vmService,
    bool enableHybrid = false,
    KernelCompiler? kernelCompiler,
    required void Function(String text) onOutput,
    void Function(String text)? onError,
    void Function(VmServiceUri uri)? onVmService,
    void Function(IsolateLifecycleState state)? onIsolateState,
    required StringSink err,
    String buildDirectory = 'run',
    BuildProcesses? buildProcesses,
    bool forwardInput = true,
  }) async {
    DeviceRun? completedRun;
    try {
      return await BuildProcesses.scoped(start, (scoped) async {
        // Validate per-launch arguments before compiling or uploading.
        encodeRunArguments(appArguments);
        final project = settings.project;
        // Azahar is found before building, so a missing emulator fails fast.
        final emulator = switch (settings.device) {
          Azahar(:final executablePath) => _azahar(
            executablePath,
            scoped.start,
            project: project,
          ),
          ConsoleAt() || DiscoverConsole() => null,
        };
        final sdk = _sdk = await NativeSdk.load(settings.sdkPath);
        final mode = settings.mode;
        final name = fixture ?? fixtureFor(project, entry);
        final pairedLink = settings.paired ? linkTransport() : null;
        final splitTransport = pairedLink is SplitKernelTransport
            ? pairedLink
            : null;
        final isSplitJit = splitTransport != null && mode == BuildMode.jit;
        _validateLaunchArguments(
          settings,
          name,
          mode,
          appArguments,
          vmService: vmService,
          enableHybrid: enableHybrid,
          isSplitJit: isSplitJit,
        );
        return _withBuildLock(
          project: project,
          buildDirectory: buildDirectory,
          mode: mode,
          buildProcesses: scoped,
          action: (parent) async {
            final (:build, :output) = await _prepareAndBuildLocked(
              settings: settings,
              sdk: sdk,
              entry: entry,
              name: name,
              parent: parent,
              allowSplitJit: isSplitJit,
              kernelCompiler: kernelCompiler,
              err: err,
              buildProcesses: scoped,
            );
            scoped.check();

            final RawServerSocket listener;
            try {
              listener = await RawServerSocket.bind(
                listenAddressFor(settings),
                settings.hostPort,
              );
            } on SocketException catch (error) {
              throw DartbrewException(
                1,
                'Could not listen on TCP port ${settings.hostPort} '
                '(${error.osError?.message ?? error.message}). Close the program '
                'using it or choose another port with --host-port.',
              );
            }
            try {
              final appName = p.basename(build.application.path);
              final launchApp = switch (build.launchArtifact) {
                SplitJitArtifact(:final kernel) => kernel,
                EmbeddedAppArtifact() => build.application,
              };
              ConsoleDevice makeConsole(
                DeviceTransport selectedTransport,
                InternetAddress address,
              ) => switch (build.launchArtifact) {
                SplitJitArtifact(:final runner) => ConsoleDevice.splitJit(
                  splitTransport!,
                  address,
                  runner: runner,
                ),
                EmbeddedAppArtifact() => ConsoleDevice(
                  selectedTransport,
                  address,
                ),
              };
              final RunDevice device;
              switch (settings.device) {
                case Azahar():
                  device = emulator!;
                  err.writeln(
                    'Starting $appName in Azahar (${emulator.executable}).',
                  );
                case ConsoleAt(:final address):
                  final selectedTransport = pairedLink ?? transport();
                  device = makeConsole(selectedTransport, address);
                  err.writeln('Sending $appName to ${address.address}.');
                case DiscoverConsole():
                  final selectedTransport = pairedLink ?? transport();
                  final address = await discoverConsole(
                    selectedTransport,
                    wait: settings.wait,
                    settle: settle,
                    prompt: err,
                  );
                  device = makeConsole(selectedTransport, address);
                  err.writeln('Sending $appName to ${address.address}.');
              }
              scoped.check();
              final hybrid = enableHybrid
                  ? HybridTestHost(
                      projectRoot: project,
                      dartExecutable: sdk.tool(SdkTool.dart.key),
                      packageConfigPath: settings.buildOptions.packagesPath,
                      start: start,
                      onDiagnostic: err.writeln,
                    )
                  : null;
              final tlsSession = settings.tls ? TlsSession.generate() : null;
              final identity = RunIdentity.ofBuild(
                build,
                schema: 2,
                environment: device.environment,
                arguments: appArguments,
                vmService: vmService,
                hostTlsSha256: tlsSession?.fingerprintSha256,
                hybrid: hybrid == null
                    ? null
                    : HybridLaunchOptions(
                        token: hybrid.token,
                        port: listener.port,
                        tlsFingerprint: tlsSession?.fingerprintSha256,
                      ),
              );
              final managedDevice = hybrid == null
                  ? device
                  : _wrapDeviceWithCleanup(device, hybrid.dispose);
              final RunResult result;
              try {
                result = await runOnDevice(
                  device: managedDevice,
                  app: launchApp,
                  identity: identity,
                  listener: listener,
                  deadlines: RunDeadlines(
                    connect: deadlines.connect,
                    idle: deadlines.idle,
                    timeout: settings.timeout,
                  ),
                  onOutput: onOutput,
                  onError: onError,
                  onCleanupError: err.writeln,
                  onVmService: onVmService,
                  onIsolateState: onIsolateState,
                  secondaryAcceptor: hybrid,
                  tlsSession: tlsSession,
                  input: forwardInput ? input : null,
                  cancelled: scoped.cancelled,
                );
              } finally {
                await hybrid?.dispose();
              }
              completedRun = DeviceRun(build, output, identity, result);
              return completedRun!;
            } on ProcessException catch (error) {
              throw DartbrewException(
                1,
                'Could not start Azahar at ${error.executable}: ${error.message}',
              );
            } finally {
              await listener.close();
            }
          },
        );
      }, parent: buildProcesses);
    } on DartbrewException {
      if (completedRun != null && !completedRun!.result.returnConfirmed) {
        return completedRun!;
      }
      rethrow;
    }
  }

  /// Azahar at [executablePath], or where it is installed on [azaharHost].
  AzaharDevice _azahar(
    String? executablePath,
    ProcessStarter launch, {
    required String project,
  }) {
    final host = azaharHost ?? AzaharHost.current();
    final executable = locateAzahar(host, path: executablePath);
    return AzaharDevice(
      executable: executable,
      sdmc: azaharSdmc(executable, host, projectDirectory: project),
      start: launch,
      workingDirectory: azaharWorkingDirectory(
        executable,
        host,
        projectDirectory: project,
      ),
    );
  }
}

RunDevice _wrapDeviceWithCleanup(
  RunDevice device,
  Future<void> Function() beforeDispose,
) => device is JournalingDevice
    ? _JournalingDeviceWithCleanup(device, beforeDispose)
    : _RunDeviceWithCleanup(device, beforeDispose);

base class _RunDeviceWithCleanup implements RunDevice {
  final RunDevice _inner;
  final Future<void> Function() _beforeDispose;

  const _RunDeviceWithCleanup(this._inner, this._beforeDispose);

  @override
  RunEnvironment get environment => _inner.environment;

  @override
  bool acceptsPeer(InternetAddress address) => _inner.acceptsPeer(address);

  @override
  Future<void> launch(File app, RunIdentity identity, int hostPort) =>
      _inner.launch(app, identity, hostPort);

  @override
  Future<void> dispose() async {
    try {
      await _beforeDispose();
    } finally {
      await _inner.dispose();
    }
  }
}

final class _JournalingDeviceWithCleanup extends _RunDeviceWithCleanup
    implements JournalingDevice {
  final JournalingDevice _journaling;

  const _JournalingDeviceWithCleanup(
    this._journaling,
    Future<void> Function() beforeDispose,
  ) : super(_journaling, beforeDispose);

  @override
  Stream<List<int>> journal() => _journaling.journal();
}
