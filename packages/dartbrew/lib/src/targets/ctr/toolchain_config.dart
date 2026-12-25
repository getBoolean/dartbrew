import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../sdk/devkitpro.dart';
import '../../sdk/sdk.dart';

/// Default ARMv6K hard-float CTR compiler flags matching `toolchain/target-ctr.json`.
const defaultCtrCflags = <String>[
  '-marm',
  '-march=armv6k',
  '-mtune=mpcore',
  '-mfpu=vfp',
  '-mfloat-abi=hard',
  '-mtp=soft',
];

/// Required SDK C/C++ runtime headers exposed to project native builds and
/// `dartbrew ffigen` (verified through `NativeSdk.asset` when present).
const ctrSdkRuntimeHeaders = <String>[
  'sdk/runtime/include/dart_api.h',
  'sdk/runtime/include/dart_api_dl.h',
  'sdk/runtime/include/dart_native_api.h',
  'sdk/runtime/include/dart_version.h',
  'sdk/runtime/include/internal/dart_api_dl_impl.h',
];

/// Single owner of CTR target compiler flags, devkitPro header paths, and
/// verified SDK include directories for project C/C++ builds, hooks, and
/// `dartbrew ffigen`.
final class CtrToolchainConfig {
  final DevkitPro devkitPro;
  final List<String> cflags;
  final String libctruIncludeDir;
  final String? sdkRuntimeIncludeDir;
  final String? armSysrootIncludeDir;

  const CtrToolchainConfig({
    required this.devkitPro,
    required this.cflags,
    required this.libctruIncludeDir,
    this.sdkRuntimeIncludeDir,
    this.armSysrootIncludeDir,
  });

  /// Resolves [CtrToolchainConfig] from [devkitPro] and the sealed [sdk].
  ///
  /// Reads target `cflags` from `compile-plan.json` and verifies any sealed
  /// `dart_api_dl` headers via `sdk.asset(...)` before exposing their directory.
  static CtrToolchainConfig resolve({
    required DevkitPro devkitPro,
    required NativeSdk sdk,
  }) {
    final cflags = _readCompilePlanCflags(sdk);
    final nativeSrc = sdk.manifest.runtime.nativeSrc;
    String? sdkIncludeDir;
    final dlHeaderKey = '$nativeSrc/sdk/runtime/include/dart_api_dl.h';
    if (sdk.manifest.files.containsKey(dlHeaderKey)) {
      for (final rel in ctrSdkRuntimeHeaders) {
        final key = '$nativeSrc/$rel';
        if (sdk.manifest.files.containsKey(key)) {
          sdk.asset(key);
        }
      }
      sdkIncludeDir = p.dirname(sdk.asset(dlHeaderKey));
    }
    final sysrootInc = p.join(devkitPro.armRoot, 'arm-none-eabi', 'include');
    return CtrToolchainConfig(
      devkitPro: devkitPro,
      cflags: List.unmodifiable(cflags),
      libctruIncludeDir: p.join(devkitPro.root, 'libctru', 'include'),
      sdkRuntimeIncludeDir: sdkIncludeDir,
      armSysrootIncludeDir: Directory(sysrootInc).existsSync()
          ? sysrootInc
          : null,
    );
  }

  /// Target compile flags for compiling a project C or C++ translation unit.
  List<String> compileFlags({
    required bool isCpp,
    bool isShared = false,
    List<String> includeDirs = const [],
    Map<String, String?> defines = const {},
  }) => [
    ...cflags,
    if (isShared) '-fPIC',
    '-O2',
    '-ffunction-sections',
    '-fdata-sections',
    if (isCpp) ...['-std=c++20', '-fno-exceptions', '-fno-rtti'],
    '-D__3DS__',
    '-I$libctruIncludeDir',
    if (sdkRuntimeIncludeDir != null) '-I$sdkRuntimeIncludeDir',
    for (final dir in includeDirs) '-I$dir',
    for (final MapEntry(:key, :value) in defines.entries)
      value == null ? '-D$key' : '-D$key=$value',
  ];

  /// Link flags for producing a CTR loadable ELF32 shared library (`.so`).
  List<String> get sharedLibraryLinkFlags => [
    ...cflags,
    '-fPIC',
    '-shared',
    '-nostdlib',
    '-Wl,-Bsymbolic',
    '-Wl,--hash-style=sysv',
    '-Wl,-z,max-page-size=0x1000',
  ];

  /// Clang compiler options for `dartbrew ffigen` parsing libctru and project
  /// headers under the CTR ARMv6K hard-float ABI.
  List<String> ffigenCompilerOpts() => [
    '--target=armv6k-none-eabihf',
    '-mfloat-abi=hard',
    '-mfpu=vfp',
    // Match devkitARM's smallest fitting enum type in by-value structs.
    '-fshort-enums',
    '-D__3DS__',
    '-DARM11',
    if (armSysrootIncludeDir != null) ...['-isystem', armSysrootIncludeDir!],
    '-I$libctruIncludeDir',
    if (sdkRuntimeIncludeDir != null) '-I$sdkRuntimeIncludeDir',
  ];
}

List<String> _readCompilePlanCflags(NativeSdk sdk) {
  final planPath = sdk.manifest.runtime.compilePlan;
  if (!sdk.manifest.files.containsKey(planPath)) return defaultCtrCflags;
  // Keep integrity and symlink failures from sdk.asset outside the fallback.
  final planFile = File(sdk.asset(planPath));
  try {
    final decoded = jsonDecode(planFile.readAsStringSync());
    if (decoded case {
      'cflags': final List<Object?> flags,
    } when flags.isNotEmpty && flags.every((f) => f is String)) {
      return flags.cast<String>();
    }
  } on FormatException {
    // Fall back to canonical target flags if a test fixture uses a minimal stub.
  }
  return defaultCtrCflags;
}
