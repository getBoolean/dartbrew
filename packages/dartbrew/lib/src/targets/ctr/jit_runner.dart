import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../cache/cache.dart';
import '../../errors.dart';
import '../../process/process.dart';
import '../../sdk/devkitpro.dart';
import '../../sdk/sdk.dart';
import 'link_template.dart';
import 'native_build.dart';
import 'native_elf.dart' show encode3dsx;
import 'pipeline.dart'
    show ctrAssembleArguments, kernelPayloadAssembly, programAssembly;
import 'smdh.dart';

/// A cached split-JIT runner `.3dsx` embedding `platform.dill`.
final class SplitJitRunner {
  final File runner;
  final String sha256;

  const SplitJitRunner({required this.runner, required this.sha256});
}

/// Builds and caches the shared `platform.dill`-embedded CTR JIT runner `.3dsx`
/// used for split-JIT `--link` launches.
final class SplitJitRunnerCache {
  final NativeSdk sdk;
  final DevkitPro devkitPro;
  final NativeCache _cache;
  final ProcessStarter start;

  SplitJitRunnerCache({
    required this.sdk,
    required this.devkitPro,
    Directory? cacheDirectory,
    Map<String, String>? environment,
    this.start = startProcess,
  }) : _cache = cacheDirectory == null
           ? NativeCache.forUser(environment: environment)
           : NativeCache(cacheDirectory);

  /// Returns the cached runner `.3dsx` for [native], [enableAsserts], and
  /// [vmOptions], building and sealing it atomically on a cache miss.
  Future<SplitJitRunner> getOrBuild({
    required NativeArtifacts native,
    required bool enableAsserts,
    required List<String> vmOptions,
    BuildProcesses? processes,
  }) => BuildProcesses.scoped(start, (scoped) async {
    final runtime = sdk.manifest.runtime;
    final platformPath = sdk.asset(runtime.platform);
    final platformSha256 = sdk.manifest.files[runtime.platform]!;
    final runnerKey = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'jit-runner-v1',
              native.cacheKey,
              platformSha256,
              runtime.jit.compatibility,
              enableAsserts,
              vmOptions,
            ]),
          ),
        )
        .toString();
    final advice = devkitPro.mismatchAdvice(runtime.devkitPro);
    final Directory dir;
    try {
      dir = await _cache.getOrBuild(
        runnerKey,
        (entryDir) async {
          final scratch = Directory(p.join(entryDir.path, 'work'))
            ..createSync();
          final platformCopy = File(p.join(scratch.path, 'platform.dill'));
          await File(platformPath).copy(platformCopy.path);
          final platformSize = platformCopy.lengthSync();
          final payload = File(p.join(scratch.path, 'payload.S'))
            ..writeAsStringSync(kernelPayloadAssembly('platform.dill'));
          final program = File(p.join(scratch.path, 'program.S'))
            ..writeAsStringSync(
              programAssembly(
                'jit',
                'split_jit_runner',
                runtime.jit.compatibility,
                runnerKey,
                platformSize,
                enableAsserts: enableAsserts,
                externalKernel: true,
                vmOptions: vmOptions,
              ),
            );
          for (final source in [payload, program]) {
            await scoped.run(
              devkitPro.tool('as'),
              ctrAssembleArguments(
                source.path,
                p.setExtension(source.path, '.o'),
              ),
              workingDirectory: scratch.path,
            );
          }
          final elf = File(p.join(scratch.path, 'runner.elf'));
          final linkArguments = await ctrLinkArguments(
            runtime.linkTemplate,
            launcher: native.launcherObjects,
            outputs: {
              'map': p.join(scratch.path, 'link.map'),
              'elf': elf.path,
              'program': p.join(scratch.path, 'program.o'),
              'payload': p.join(scratch.path, 'payload.o'),
              'soft_math': native.softMath,
              'io': native.ioArchive,
              'runtime': native.runtimeArchive,
            },
            targetFile: devkitPro.targetFile,
          );
          await scoped.run(
            devkitPro.tool('ld'),
            linkArguments,
            workingDirectory: scratch.path,
          );
          scoped.check();
          final smdh = encodeSmdh(
            const AppMetadata(
              title: 'dartbrew-jit-runner',
              description: 'dartbrew split JIT runner',
              author: 'dartbrew',
              icon: null,
            ),
          );
          final bytes = encode3dsx(elf.readAsBytesSync(), smdh: smdh);
          File(p.join(entryDir.path, 'runner.3dsx')).writeAsBytesSync(bytes);
          await scratch.delete(recursive: true);
        },
        checkCancelled: scoped.check,
        windowsJobName: scoped.windowsJobName,
      );
    } on DartbrewException catch (error) {
      if (error.exitCode == 130) rethrow;
      throw DartbrewException(error.exitCode, '${error.message}\n$advice');
    } on ProcessException catch (error) {
      throw DartbrewException(
        error.errorCode > 0 ? error.errorCode : 1,
        '$error\n$advice',
      );
    }
    final runnerFile = File(p.join(dir.path, 'runner.3dsx'));
    return SplitJitRunner(
      runner: runnerFile,
      sha256: await fileDigest(runnerFile),
    );
  }, parent: processes);
}
