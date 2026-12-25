import 'dart:convert';
import 'dart:io';

/// Minimal `package:hooks` v2 build hook compiling `native/dartbrew_channel.c`
/// into a static archive (`.a`) or shared library (`.so`) using the configured
/// C toolchain without external package dependencies.
Future<void> main(List<String> args) async {
  String? configPath;
  for (final arg in args) {
    if (arg.startsWith('--config=')) {
      configPath = arg.substring('--config='.length);
    }
  }
  if (configPath == null || configPath.isEmpty) {
    stderr.writeln('Usage: dart hook/build.dart --config=<input.json>');
    exit(64);
  }
  final input =
      jsonDecode(File(configPath).readAsStringSync()) as Map<String, Object?>;
  final outDirShared = Directory(input['out_dir_shared']! as String)
    ..createSync(recursive: true);
  final outFile = File(input['out_file']! as String);
  final packageRoot = input['package_root']! as String;
  final timestamp = DateTime.now().toUtc().toIso8601String();
  if (const String.fromEnvironment('dartbrew.target') != 'ctr') {
    // A host compiler supplied by Flutter cannot build the libctru bridge.
    // Hosts can still use the codecs and provide their own BinaryMessenger.
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(
      '${jsonEncode({'timestamp': timestamp, 'assets': const <Object?>[], 'dependencies': const <String>[]})}\n',
    );
    return;
  }
  final config = input['config']! as Map<String, Object?>;
  final extensions = config['extensions']! as Map<String, Object?>;
  final codeConfig = extensions['code_assets']! as Map<String, Object?>;
  final linkModePref =
      codeConfig['link_mode_preference'] as String? ?? 'static';
  final cCompiler = codeConfig['c_compiler'] as Map<String, Object?>?;
  if (cCompiler == null) {
    throw StateError(
      'Building dartbrew_channels for CTR requires a C compiler.',
    );
  }
  final cc = cCompiler['cc']! as String;
  final ar = cCompiler['ar']! as String;
  final source = '$packageRoot/native/dartbrew_channel.c';
  final includeDir = '$packageRoot/native';
  final isDynamic = linkModePref == 'dynamic';

  final String artifactPath;
  final Map<String, Object?> linkMode;
  if (isDynamic) {
    artifactPath = '${outDirShared.path}/libdartbrew_channel.so';
    final res = await Process.run(cc, [
      '-fPIC',
      '-O2',
      '-shared',
      '-I$includeDir',
      source,
      '-o',
      artifactPath,
    ]);
    if (res.exitCode != 0) {
      stderr.write(res.stdout);
      stderr.write(res.stderr);
      exit(res.exitCode);
    }
    linkMode = {'type': 'dynamic_loading_bundle'};
  } else {
    final objPath = '${outDirShared.path}/dartbrew_channel.o';
    artifactPath = '${outDirShared.path}/libdartbrew_channel.a';
    final ccRes = await Process.run(cc, [
      '-O2',
      '-ffunction-sections',
      '-fdata-sections',
      '-I$includeDir',
      '-c',
      source,
      '-o',
      objPath,
    ]);
    if (ccRes.exitCode != 0) {
      stderr.write(ccRes.stdout);
      stderr.write(ccRes.stderr);
      exit(ccRes.exitCode);
    }
    final artifactFile = File(artifactPath);
    if (artifactFile.existsSync()) artifactFile.deleteSync();
    final arRes = await Process.run(ar, ['rcs', artifactPath, objPath]);
    if (arRes.exitCode != 0) {
      stderr.write(arRes.stdout);
      stderr.write(arRes.stderr);
      exit(arRes.exitCode);
    }
    linkMode = {'type': 'static'};
  }

  final output = {
    'timestamp': timestamp,
    'assets': [
      {
        'type': 'code_assets/code',
        'encoding': {
          'id': 'package:dartbrew_channels/src/native_bridge.dart',
          'file': artifactPath,
          'link_mode': linkMode,
        },
      },
    ],
    'dependencies': [source, '$packageRoot/native/dartbrew_channel.h'],
  };
  outFile.parent.createSync(recursive: true);
  outFile.writeAsStringSync('${jsonEncode(output)}\n');
}
