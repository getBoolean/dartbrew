import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../device/device.dart';
import '../../device/run_identity.dart';
import '../../errors.dart';
import '../../process/process.dart';

/// The launcher's cfg file and journal names on the SD card.
const _configName = 'ctr-runtime-run.cfg';
const _journalName = 'ctr-runtime.log';

/// Azahar at [executable], with its emulated SD card at [sdmc].
///
/// [launch] writes the run's cfg to the card and starts Azahar on the app;
/// the launcher reads the cfg and connects back over Azahar's host sockets.
/// Its journal on the card is the fallback when it does not. Only loopback
/// peers are accepted, since Azahar runs on this host. Azahar returns
/// to its game list when a program ends, so [dispose] closes it.
final class AzaharDevice implements JournalingDevice {
  final String executable;
  final String sdmc;
  final ProcessStarter start;

  /// The directory Azahar is started in, where Linux and macOS look for a
  /// portable `user/` directory.
  final String? workingDirectory;

  /// How often [journal] checks the journal for new bytes.
  final Duration pollInterval;

  Process? _process;
  int _journalStart = 0;

  AzaharDevice({
    required this.executable,
    required this.sdmc,
    this.start = startProcess,
    this.workingDirectory,
    this.pollInterval = const Duration(milliseconds: 200),
  });

  @override
  RunEnvironment get environment => RunEnvironment.azahar;

  @override
  bool acceptsPeer(InternetAddress address) => address.isLoopback;

  String get _sdmcRoot => p.normalize(sdmc);

  File get _journalFile => File(p.join(_sdmcRoot, _journalName));

  @override
  Future<void> launch(File app, RunIdentity identity, int hostPort) async {
    final sdmcRoot = _sdmcRoot;
    final sdmcType = FileSystemEntity.typeSync(sdmcRoot, followLinks: false);
    if (sdmcType == FileSystemEntityType.link) {
      throw DartbrewException(
        1,
        'Refusing to use symbolic link as Azahar SD card directory: $sdmcRoot',
      );
    }
    final configPath = p.join(sdmcRoot, _configName);
    final configType = FileSystemEntity.typeSync(
      configPath,
      followLinks: false,
    );
    if (configType == FileSystemEntityType.link ||
        (configType != FileSystemEntityType.notFound &&
            configType != FileSystemEntityType.file)) {
      throw DartbrewException(
        1,
        'Refusing to overwrite non-regular file or symbolic link: $configPath',
      );
    }
    // The launcher connects back to the host listener over Azahar's host
    // sockets, so on loopback.
    File(configPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        identity.runConfig(
          host: (address: InternetAddress.loopbackIPv4, port: hostPort),
        ),
      );
    final journal = _journalFile;
    final journalType = FileSystemEntity.typeSync(
      journal.path,
      followLinks: false,
    );
    if (journalType == FileSystemEntityType.link) {
      throw DartbrewException(
        1,
        'Refusing to read symbolic link as Azahar journal: ${journal.path}',
      );
    }
    _journalStart = journalType == FileSystemEntityType.file
        ? journal.lengthSync()
        : 0;
    final process = await start(executable, [
      app.absolute.path,
    ], workingDirectory: workingDirectory);
    _process = process;
    process.stdout.drain<void>().ignore();
    process.stderr.drain<void>().ignore();
  }

  @override
  Stream<List<int>> journal() {
    final process = _process;
    if (process == null) throw StateError('Azahar has not been launched.');
    var offset = _journalStart;
    Timer? poll;
    late final StreamController<List<int>> controller;

    void read() {
      if (controller.isClosed) return;
      try {
        final file = _journalFile;
        if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          return;
        }
        final length = file.lengthSync();
        if (length < offset) offset = 0; // Replaced since launch.
        if (length == offset) return;
        final handle = file.openSync();
        try {
          handle.setPositionSync(offset);
          final bytes = handle.readSync(length - offset);
          offset += bytes.length;
          if (bytes.isNotEmpty) controller.add(bytes);
        } finally {
          handle.closeSync();
        }
      } on FileSystemException {
        // Mid-write or briefly locked; the next poll retries.
      }
    }

    controller = StreamController<List<int>>(
      onListen: () {
        read();
        poll = Timer.periodic(pollInterval, (_) => read());
        process.exitCode.then((_) {
          if (controller.isClosed) return;
          poll?.cancel();
          read();
          controller.close();
        });
      },
      onCancel: () {
        poll?.cancel();
        if (!controller.isClosed) controller.close();
      },
    );
    return controller.stream;
  }

  /// Closes Azahar if it is running.
  @override
  Future<void> dispose() async {
    final process = _process;
    if (process == null) return;
    _process = null;
    process.kill();
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () => -1,
      );
    }
  }
}
