import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../process/stage_runner.dart';
import '../../sdk/devkitpro.dart';
import '../../sdk/sdk.dart' show fileDigest;
import 'elf_audit.dart';
import 'native_config.dart' show ctrSymbolNamePattern;
import 'native_sources.dart' show StagedSharedLibrary;

/// Fixed process C runtime symbols exported unconditionally by
/// `ResolveProcessSymbol` in `runtime/ctr/source/loader.cc`.
const ctrBaselineProcessSymbols = <String>{
  'calloc',
  'fflush',
  'free',
  'malloc',
  'printf',
  'putchar',
  'puts',
  'realloc',
};

/// Fixed C runtime and ARMv6K libgcc helper baseline exported whenever an
/// application packages one or more loadable `.so` libraries.
const ctrSharedObjectBaselineSymbols = <String>{
  'malloc',
  'calloc',
  'realloc',
  'free',
  'memcpy',
  'memmove',
  'memset',
  'memcmp',
  'memchr',
  'strlen',
  'strnlen',
  'strcmp',
  'strncmp',
  'strcpy',
  'strncpy',
  'strchr',
  'strrchr',
  'strstr',
  'snprintf',
  'vsnprintf',
  'sprintf',
  'qsort',
  'bsearch',
  'abort',
  '__errno',
  '__getreent',
  '__aeabi_idiv',
  '__aeabi_uidiv',
  '__aeabi_idivmod',
  '__aeabi_uidivmod',
  '__aeabi_ldivmod',
  '__aeabi_uldivmod',
};

/// Linker/startup/internal symbols never exported automatically from object
/// scans.
const _excludedAutoSymbols = <String>{
  'main',
  '_start',
  '_init',
  '_fini',
  'ctr_program',
  'ctr_exported_symbols',
  'ctr_exported_symbol_count',
};

/// Computes the deterministic sorted list of C/C++ symbol names to emit into
/// `exports.S`.
///
/// - [projectDefinedSymbols]: global symbols defined in project `.o` and
///   statically linked hook `.a` files (always exported except CRT internals).
/// - [explicitExports]: developer-declared `dartbrew.native.exports` (always
///   included unfiltered so typos fail loudly at link time).
/// - [kernelNativeSymbols]: `@Native` symbol names extracted from the compiled
///   `.dill`; filtered against [availableLinkSymbols] so dead platform branches
///   or negative lookup tests do not break linking.
/// - [sharedLibraryImports]: undefined symbols of staged `.so` files; filtered
///   against [availableLinkSymbols] so negative unresolved-import tests fail
///   at `DynamicLibrary.open` rather than at link time.
/// - [includeBaseline]: when true (the app ships `.so` libraries), includes
///   [ctrSharedObjectBaselineSymbols] intersected with [availableLinkSymbols].
List<String> computeExportedSymbols({
  required Set<String> projectDefinedSymbols,
  required List<String> explicitExports,
  required Set<String> kernelNativeSymbols,
  required Set<String> sharedLibraryImports,
  required Set<String> availableLinkSymbols,
  required bool includeBaseline,
}) {
  final selected = <String>{};

  void addSafe(String sym) {
    if (_excludedAutoSymbols.contains(sym)) return;
    if (!ctrSymbolNamePattern.hasMatch(sym)) return;
    selected.add(sym);
  }

  for (final sym in projectDefinedSymbols) {
    addSafe(sym);
  }
  for (final sym in explicitExports) {
    if (!ctrSymbolNamePattern.hasMatch(sym)) {
      throw FormatException('Invalid export symbol name: "$sym"');
    }
    selected.add(sym);
  }
  for (final sym in kernelNativeSymbols) {
    if (availableLinkSymbols.contains(sym)) addSafe(sym);
  }
  for (final sym in sharedLibraryImports) {
    if (availableLinkSymbols.contains(sym)) addSafe(sym);
  }
  if (includeBaseline) {
    for (final sym in ctrSharedObjectBaselineSymbols) {
      if (availableLinkSymbols.contains(sym)) addSafe(sym);
    }
  }

  final sorted = selected.toList()..sort();
  return List.unmodifiable(sorted);
}

/// Generates ARMv6K assembly defining the sorted `ctr_exported_symbols` table
/// and `ctr_exported_symbol_count`, overriding the weak empty defaults in
/// `loader.cc`.
///
/// Every symbol name is validated against [ctrSymbolNamePattern] before
/// emitting `.word <symbol>` to prevent assembly injection.
String generateExportTableAssembly(List<String> symbols) {
  final sorted = symbols.toSet().toList()..sort();
  for (final sym in sorted) {
    if (!ctrSymbolNamePattern.hasMatch(sym)) {
      throw FormatException('Refusing unsafe assembly symbol: "$sym"');
    }
  }
  final out = StringBuffer()
    ..writeln('.section .rodata.ctr_exports,"a",%progbits')
    ..writeln('.balign 4')
    ..writeln('.global ctr_exported_symbols')
    ..writeln('.type ctr_exported_symbols,%object')
    ..writeln('ctr_exported_symbols:');
  for (var i = 0; i < sorted.length; i++) {
    out.writeln('.word .Lctr_exp_name_$i, ${sorted[i]}');
  }
  out
    ..writeln('.word 0, 0')
    ..writeln('.size ctr_exported_symbols, ${(sorted.length + 1) * 8}')
    ..writeln('.balign 4')
    ..writeln('.global ctr_exported_symbol_count')
    ..writeln('.type ctr_exported_symbol_count,%object')
    ..writeln('ctr_exported_symbol_count:')
    ..writeln('.word ${sorted.length}')
    ..writeln('.size ctr_exported_symbol_count, 4');
  for (var i = 0; i < sorted.length; i++) {
    out
      ..writeln('.Lctr_exp_name_$i:')
      ..writeln('.asciz ${jsonEncode(sorted[i])}');
  }
  out.writeln('.section .note.GNU-stack,"",%progbits');
  return out.toString();
}

/// Queries `arm-none-eabi-nm` for the defined global symbols of [elfPaths].
Future<Set<String>> collectDefinedSymbols(
  Iterable<String> elfPaths,
  Future<String> Function(String toolName, List<String> arguments) runTool,
) async {
  final symbols = <String>{};
  for (final path in elfPaths) {
    final output = await runTool('nm', [
      '-g',
      '--defined-only',
      '--format=posix',
      path,
    ]);
    symbols.addAll(parseDefinedElfSymbols(output));
  }
  return symbols;
}

/// Queries `arm-none-eabi-nm` for dynamic global symbols defined by [path].
Future<Set<String>> collectDynamicDefinedSymbols(
  String path,
  Future<String> Function(String toolName, List<String> arguments) runTool,
) async {
  final output = await runTool('nm', [
    '-D',
    '-g',
    '--defined-only',
    '--format=posix',
    path,
  ]);
  return parseDefinedElfSymbols(output);
}

/// Queries `arm-none-eabi-nm` for dynamic undefined symbols of [path].
Future<Set<String>> collectDynamicUndefinedSymbols(
  String path,
  Future<String> Function(String toolName, List<String> arguments) runTool,
) async {
  final output = await runTool('nm', ['-D', '-u', path]);
  return parseUndefinedElfSymbols(output);
}

/// Builds the CTR exported symbol table (`exports.S` -> `exports.o`) when
/// [projectAndHookElfs], [explicitExports], [kernelNativeSymbols], or
/// [sharedLibraries] require native symbol resolution.
///
/// Subtracts symbols provided by transitive `DT_NEEDED` companion `.so`s from
/// each shared library's dynamic undefined imports so companion-to-companion
/// symbols are not unnecessarily exported from the application binary.
///
/// Reuses [projectDefined] inside `availableLinkSymbols` to avoid scanning
/// project objects and hook archives twice.
Future<({String? objectPath, String? assemblySha256})> buildCtrExportTable({
  required List<String> projectAndHookElfs,
  required List<String> explicitExports,
  required Set<String> kernelNativeSymbols,
  required List<StagedSharedLibrary> sharedLibraries,
  Map<String, List<String>> sharedLibraryDeps = const {},
  required String runtimeArchive,
  required String ioArchive,
  required DevkitPro devkitPro,
  required Directory work,
  required SdkStageRunner run,
  required Future<String> Function(String toolName, List<String> arguments)
  runToolOutput,
  String? failureAdvice,
}) async {
  final projectDefined = await collectDefinedSymbols(
    projectAndHookElfs,
    runToolOutput,
  );
  final byName = {for (final lib in sharedLibraries) lib.fileName: lib};
  final dynamicDefinedCache = <String, Set<String>>{};
  Future<Set<String>> dynamicDefinedFor(String fileName) async {
    final cached = dynamicDefinedCache[fileName];
    if (cached != null) return cached;
    final lib = byName[fileName];
    if (lib == null) return const {};
    final defined = await collectDynamicDefinedSymbols(
      lib.file.path,
      runToolOutput,
    );
    dynamicDefinedCache[fileName] = defined;
    return defined;
  }

  final shlibImports = <String>{};
  for (final lib in sharedLibraries) {
    final undefs = await collectDynamicUndefinedSymbols(
      lib.file.path,
      runToolOutput,
    );
    final providedByDeps = <String>{};
    final visited = <String>{lib.fileName};
    final pending = <String>[...?sharedLibraryDeps[lib.fileName]];
    while (pending.isNotEmpty) {
      final dep = pending.removeLast();
      if (!visited.add(dep)) continue;
      providedByDeps.addAll(await dynamicDefinedFor(dep));
      pending.addAll(sharedLibraryDeps[dep] ?? const []);
    }
    shlibImports.addAll(undefs.difference(providedByDeps));
  }
  final systemArchives = <String>[
    runtimeArchive,
    ioArchive,
    await devkitPro.targetFile('libctru.a'),
    await devkitPro.targetFile('libstdc++.a'),
    await devkitPro.targetFile('libm.a'),
    await devkitPro.targetFile('libgcc.a'),
    await devkitPro.targetFile('libc.a'),
    await devkitPro.targetFile('libsysbase.a'),
  ];
  final availableSymbols = <String>{
    ...projectDefined,
    ...await collectDefinedSymbols(systemArchives, runToolOutput),
  };
  final exportedSymbols = computeExportedSymbols(
    projectDefinedSymbols: projectDefined,
    explicitExports: explicitExports,
    kernelNativeSymbols: kernelNativeSymbols,
    sharedLibraryImports: shlibImports,
    availableLinkSymbols: availableSymbols,
    includeBaseline: sharedLibraries.isNotEmpty,
  );
  if (exportedSymbols.isEmpty) {
    return (objectPath: null, assemblySha256: null);
  }
  final exportsAsm = File(p.join(work.path, 'exports.S'))
    ..writeAsStringSync(generateExportTableAssembly(exportedSymbols));
  final exportsHash = await fileDigest(exportsAsm);
  final exportsObj = p.setExtension(exportsAsm.path, '.o');
  await run(
    'as',
    [
      '-march=armv6k',
      '-mfpu=vfp',
      '-mfloat-abi=hard',
      exportsAsm.path,
      '-o',
      exportsObj,
    ],
    'assemble-exports',
    executable: devkitPro.tool('as'),
    failureAdvice: failureAdvice,
  );
  return (objectPath: exportsObj, assemblySha256: exportsHash);
}
