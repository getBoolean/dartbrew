import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/sdk_manifest.dart';
import 'package:path/path.dart' as p;

import 'elf_fixture.dart';
import 'fake_sdk.dart';

final _stubProgramIdentities = <String, Map<String, String>>{};

/// Returns the `ctr_fixture`/`ctr_mode`/`ctr_compatibility`/`ctr_build_id`
/// fields parsed from the `program.S` built alongside stub [appName].
Map<String, String> stubProgramIdentity(String appName) =>
    _stubProgramIdentities[appName] ?? const {};

Map<String, String> _parseProgramIdentity(File programAsm) {
  final source = programAsm.readAsStringSync();
  String? readLabel(String label) {
    final match = RegExp(
      '$label:\\r?\\n\\.asciz ("(?:[^"\\\\]|\\\\.)*")',
    ).firstMatch(source);
    if (match == null) return null;
    return jsonDecode(match.group(1)!) as String;
  }

  return {
    'fixture': ?readLabel('ctr_fixture'),
    'mode': ?readLabel('ctr_mode'),
    'compatibility': ?readLabel('ctr_compatibility'),
    'build_id': ?readLabel('ctr_build_id'),
  };
}

/// Wraps a stub process and writes the tool's output files once it exits,
/// so later stages and the 3DSX encoder find them.
class _Materializing implements Process {
  final Process _p;
  @override
  final Future<int> exitCode;
  _Materializing(this._p, this.exitCode);
  @override
  Stream<List<int>> get stdout => _p.stdout;
  @override
  Stream<List<int>> get stderr => _p.stderr;
  @override
  IOSink get stdin => _p.stdin;
  @override
  int get pid => _p.pid;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => _p.kill(signal);
}

/// A process starter for [ctrBuildSdk] stubs that also writes each tool's
/// output: the package config for `dart`, the kernel, the AOT assembly,
/// objects, and a linked ELF for `ld`.
Future<Process> startBuildStub(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  ProcessStartMode mode = ProcessStartMode.normal,
}) async {
  final tool = p
      .basenameWithoutExtension(executable)
      .replaceFirst('arm-none-eabi-', '');
  if (arguments.length == 1 && arguments.single.startsWith('@')) {
    final words = File(arguments.single.substring(1))
        .readAsLinesSync()
        .map(
          (line) => line.substring(1, line.length - 1).replaceAll(r'\\', r'\'),
        )
        .toList();
    final output = tool == 'ar' ? words[1] : words[words.indexOf('-o') + 1];
    File(output).writeAsStringSync('native $tool output');
    return _QueryResult('');
  }
  if ((tool == 'gcc' || tool == 'g++') &&
      arguments.last.startsWith('-print-file-name=')) {
    final arm = p.dirname(p.dirname(executable));
    return _QueryResult(p.join(arm, 'lib', arguments.last.split('=').last));
  }
  if (tool.endsWith('pacman')) {
    return _QueryResult('devkitARM r68-1\nlibctru 2.7.1-1');
  }
  if (tool == 'nm') {
    if (arguments.contains('-u')) return _QueryResult(' U __aeabi_dadd');
    if (arguments.contains('-D') && arguments.contains('--defined-only')) {
      return _QueryResult('');
    }
    final symbols = arguments.last.endsWith('.a')
        ? ['__ieee754_pow', 'sin', '__ieee754_log']
        : [
            'Pow',
            'Atan2',
            'Sin',
            'Cos',
            'Tan',
            'Asin',
            'Acos',
            'Atan',
            'Exp',
            'Log',
            'Floor',
            'Ceil',
            'Trunc',
            'Round',
          ].map((name) => 'CtrLibm$name');
    return _QueryResult(symbols.map((s) => '$s T 0').join('\n'));
  }
  if (tool == 'readelf') {
    if (arguments.first.startsWith('-d')) return _QueryResult('');
    return _QueryResult(
      arguments.first == '-A'
          ? 'Tag_CPU_arch: v6K\nTag_FP_arch: VFPv2\nTag_ABI_VFP_args: VFP registers'
          : 'ELF Header:\n  Class: ELF32\n  Data: little endian\n  Machine: ARM',
    );
  }
  if (tool == 'objdump') return _QueryResult(' 0: e12fff1e bx lr');
  if (tool == 'objcopy' ||
      tool == 'g++' ||
      (tool == 'ld' && arguments.contains('-r'))) {
    final output = tool == 'objcopy'
        ? arguments.last
        : arguments[arguments.indexOf('-o') + 1];
    File(output).writeAsStringSync('soft math output');
    return _QueryResult('');
  }
  if (tool == 'as' || tool == 'ld') {
    final arm = p.dirname(p.dirname(executable));
    executable = p.join(p.dirname(p.dirname(arm)), 'tools', '$tool.dart');
  }
  final process = await startStub(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
  );

  String after(String flag) => arguments[arguments.indexOf(flag) + 1];
  String prefixed(String prefix) => arguments
      .firstWhere((a) => a.startsWith(prefix))
      .substring(prefix.length);
  return _Materializing(
    process,
    process.exitCode.then((code) {
      switch (tool) {
        case 'dart':
          File(p.join(workingDirectory!, '.dart_tool/package_config.json'))
            ..createSync(recursive: true)
            ..writeAsStringSync('{}');
        case 'kernel':
          File(prefixed('--output=')).writeAsStringSync('kernel bytes');
        case 'snapshot':
          File(prefixed('--assembly=')).writeAsStringSync('aot assembly');
          if (arguments.any((s) => s.startsWith('--save-debugging-info='))) {
            File(
              prefixed('--save-debugging-info='),
            ).writeAsStringSync('debug data');
          }
        case 'as':
          File(after('-o')).writeAsStringSync('object');
        case 'ld':
          final outPath = after('-o');
          final programAsm = File(p.join(p.dirname(outPath), 'program.S'));
          if (programAsm.existsSync()) {
            final identity = _parseProgramIdentity(programAsm);
            _stubProgramIdentities[p.basename(outPath)] = identity;
            _stubProgramIdentities[p.setExtension(
                  p.basename(outPath),
                  '.3dsx',
                )] =
                identity;
            final fixture = identity['fixture'];
            final mode = identity['mode'];
            if (fixture != null && mode != null) {
              _stubProgramIdentities['dartbrew-$fixture-$mode.3dsx'] = identity;
            }
          }
          File(outPath).writeAsBytesSync(linkedElfFixture());
      }
      return code;
    }),
  );
}

/// A fake SDK with stub build tools and every [fakeRuntime] file sealed.
FakeSdk ctrBuildSdk({bool includeCcWrapper = false}) {
  final units = [
    for (final group in ['runtime', 'io', 'launcher', 'check'])
      {
        'compiler': 'g++',
        'source': '$group.cc',
        'flags': <String>[],
        'group': group,
      },
  ];
  final wrapperRel = 'bin/ctr-cc-wrapper${Platform.isWindows ? '.exe' : ''}';
  final sdk = fakeSdk(
    tools: {for (final tool in SdkTool.values) tool.key: 0, 'as': 0, 'ld': 0},
    assets: {
      for (final name in [
        fakeRuntime.platform,
        for (final source in ['runtime', 'io', 'launcher', 'check', 'math'])
          'native-src/$source.cc',
        'notices/LICENSE.txt',
      ])
        name: name,
      if (includeCcWrapper) wrapperRel: 'stub-wrapper',
      fakeRuntime.compilePlan: jsonEncode({
        'schema': 1,
        'cflags': ['-marm', '-march=armv6k', '-mfloat-abi=hard'],
        'soft_math_source': 'math.cc',
        'modes': {'aot': units, 'jit': units},
      }),
    },
  );
  final root = sdk.environment['DEVKITPRO']!;
  for (final relative in [
    for (final tool in [
      'gcc',
      'g++',
      'as',
      'ld',
      'ar',
      'nm',
      'objdump',
      'readelf',
      'objcopy',
    ])
      'devkitARM/bin/arm-none-eabi-$tool${Platform.isWindows ? '.exe' : ''}',
    for (final name in [
      '3dsx.ld',
      '3dsx_crt0.o',
      'crti.o',
      'crtbegin.o',
      'crtend.o',
      'crtn.o',
      'libstdc++.a',
      'libm.a',
      'libgcc.a',
      'libc.a',
      'libsysbase.a',
    ])
      'devkitARM/lib/$name',
    'libctru/lib/libctru.a',
  ]) {
    File(p.join(root, relative)).createSync(recursive: true);
  }
  return sdk;
}

/// Writes a fresh `pubspec.lock` and `.dart_tool/package_config.json` for
/// [project] so incremental build tests start with up-to-date packages.
void writeFreshPackageManifests(
  String project, {
  required String packageName,
  Map<String, String> extraPackages = const {},
  String? lockContents,
}) {
  final lock = StringBuffer('packages:\n');
  if (extraPackages.isEmpty) {
    lock.writeln('  $packageName:\n    version: "0.0.0"');
  } else {
    for (final name in extraPackages.keys) {
      lock.writeln('  $name:\n    version: "1.0.0"');
    }
  }
  File(
    p.join(project, 'pubspec.lock'),
  ).writeAsStringSync(lockContents ?? lock.toString());
  final pkgConfig = File(p.join(project, '.dart_tool', 'package_config.json'))
    ..createSync(recursive: true);
  pkgConfig.writeAsStringSync(
    jsonEncode({
      'configVersion': 2,
      'packages': [
        {
          'name': packageName,
          'rootUri': Directory(project).uri.toString(),
          'packageUri': 'lib/',
        },
        for (final MapEntry(:key, :value) in extraPackages.entries)
          {
            'name': key,
            'rootUri': Directory(value).uri.toString(),
            'packageUri': 'lib/',
          },
      ],
    }),
  );
}

/// Extends [startBuildStub] with synthetic `pacman`, hook, `pub get`,
/// `ctr-kernel --depfile`, `--write-native-symbols`, and `gcc`/`g++ -MMD -MF`
/// behavior plus per-tool invocation [counts].
Future<Process> startDepfileBuildStub(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  ProcessStartMode mode = ProcessStartMode.normal,
  List<String> Function()? kernelDeps,
  List<String> Function()? nativeDeps,
  bool emitKernelDepfile = true,
  bool emitNativeDepfile = true,
  void Function(String? workingDirectory)? onPubGet,
  String? pacmanOutput,
  void Function(String outFile, String packageRoot)? onHook,
  Map<String, int>? counts,
}) async {
  String escapeDep(String path) =>
      path.replaceAll(r'\', r'\\').replaceAll(' ', r'\ ');

  final tool = p
      .basenameWithoutExtension(executable)
      .replaceFirst('arm-none-eabi-', '');
  if (counts != null) {
    counts[tool] = (counts[tool] ?? 0) + 1;
  }
  if (tool.endsWith('pacman') && pacmanOutput != null) {
    return _ImmediateProcess(0, stdoutText: pacmanOutput);
  }
  if (tool == 'dart' && arguments.any((a) => a.startsWith('--config='))) {
    if (counts != null) counts['hook'] = (counts['hook'] ?? 0) + 1;
    final cfgPath = arguments
        .firstWhere((a) => a.startsWith('--config='))
        .substring('--config='.length);
    final input =
        jsonDecode(File(cfgPath).readAsStringSync()) as Map<String, Object?>;
    final outFile = input['out_file']! as String;
    final pkgRoot = input['package_root']! as String;
    onHook?.call(outFile, pkgRoot);
    return _ImmediateProcess(0);
  }
  if (tool == 'dart' && arguments.isNotEmpty && arguments.first == 'pub') {
    if (counts != null) counts['pub_get'] = (counts['pub_get'] ?? 0) + 1;
    if (onPubGet != null) {
      onPubGet(workingDirectory);
      return _ImmediateProcess(0);
    }
  }
  if (tool == 'kernel' && emitKernelDepfile) {
    final depFlag = arguments.where((a) => a.startsWith('--depfile='));
    final outFlag = arguments.where((a) => a.startsWith('--output='));
    if (depFlag.isNotEmpty && outFlag.isNotEmpty) {
      final depPath = depFlag.first.substring('--depfile='.length);
      final outPath = outFlag.first.substring('--output='.length);
      final entryPath = arguments.last;
      final deps = [entryPath, ...?kernelDeps?.call()];
      File(depPath).writeAsStringSync(
        '${escapeDep(outPath)}: ${deps.map(escapeDep).join(' ')}\n',
      );
    }
  }
  if ((tool == 'gcc' || tool == 'g++') &&
      arguments.contains('-MMD') &&
      arguments.contains('-MF')) {
    final mfPath = arguments[arguments.indexOf('-MF') + 1];
    final objPath = arguments[arguments.indexOf('-o') + 1];
    final srcPath = arguments[arguments.indexOf('-c') + 1];
    File(objPath).writeAsStringSync('native obj');
    if (emitNativeDepfile) {
      final deps = [srcPath, ...?nativeDeps?.call()];
      File(mfPath).writeAsStringSync(
        '${escapeDep(objPath)}: \\\n  ${deps.map(escapeDep).join(' ')}\n',
      );
    }
    return _ImmediateProcess(0);
  }
  if (tool == 'kernel' &&
      arguments.any((a) => a.startsWith('--write-native-symbols='))) {
    final symPath = arguments
        .firstWhere((a) => a.startsWith('--write-native-symbols='))
        .substring('--write-native-symbols='.length);
    File(symPath).writeAsStringSync(jsonEncode({'symbols': <String>[]}));
  }
  return startBuildStub(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    mode: mode,
  );
}

final class _ImmediateProcess implements Process {
  @override
  final Future<int> exitCode;
  final String stdoutText;
  _ImmediateProcess(int code, {this.stdoutText = ''})
    : exitCode = Future.value(code);
  @override
  Stream<List<int>> get stdout => stdoutText.isEmpty
      ? const Stream.empty()
      : Stream.value(utf8.encode(stdoutText));
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}

class _QueryResult implements Process {
  final String result;
  _QueryResult(this.result);
  @override
  int get pid => throw UnsupportedError('No operating system process');
  @override
  IOSink get stdin => throw UnsupportedError('No input');
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
  @override
  Stream<List<int>> get stdout => Stream.value(utf8.encode(result));
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  Future<int> get exitCode async => 0;
}
