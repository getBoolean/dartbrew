// Producer compiles this driver into the SDK's native ctr-kernel executable.
import 'dart:convert';
import 'dart:io';

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart';
import 'package:vm/kernel_front_end.dart'
    show createCompilerArgParser, runCompiler;

const _writeNativeSymbolsFlag = '--write-native-symbols=';

/// Loads [outputPath] into a [Component], optionally reading [platformPath]
/// first so `--no-link-platform` kernels have bound `dart:*` references.
Component loadKernelComponent(String outputPath, {String? platformPath}) {
  final component = Component();
  if (platformPath != null) {
    BinaryBuilder(File(platformPath).readAsBytesSync())
        .readComponent(component);
  }
  BinaryBuilder(File(outputPath).readAsBytesSync()).readComponent(component);
  return component;
}

Future<void> main(List<String> arguments) async {
  String? nativeSymbolsOutput;
  final compilerArgs = <String>['--target=ctr'];
  for (final arg in arguments) {
    if (arg.startsWith(_writeNativeSymbolsFlag)) {
      nativeSymbolsOutput = arg.substring(_writeNativeSymbolsFlag.length);
    } else {
      compilerArgs.add(arg);
    }
  }
  final parser = createCompilerArgParser();
  final options = parser.parse(compilerArgs);
  exitCode = await runCompiler(
    options,
    'ctr-kernel --platform <SDK platform> --output <kernel> <entrypoint>',
  );
  if (exitCode != 0) return;
  final output = options.option('output');
  if (output == null) return;
  final linkPlatform = options.flag('link-platform');
  String? platformPath;
  if (!linkPlatform) {
    final platform = options.option('platform');
    if (platform == null || platform.isEmpty) {
      throw StateError('--no-link-platform requires --platform <SDK platform>');
    }
    platformPath = platform;
  }
  final component = loadKernelComponent(output, platformPath: platformPath);
  verifyRetainedHooks(component);
  if (nativeSymbolsOutput != null && nativeSymbolsOutput.isNotEmpty) {
    final extracted = extractNativeSymbols(component);
    File(nativeSymbolsOutput).writeAsStringSync('${jsonEncode(extracted)}\n');
  }
}

/// Verifies the private SDK entry points called from the CTR embedder.
void verifyRetainedHooks(Component component) {
  Library library(String uri) => component.libraries.singleWhere(
    (library) => library.importUri.toString() == uri,
  );
  final hooks = library('dart:_ctr');
  final names = hooks.procedures
      .map((procedure) => procedure.name.text)
      .toSet();
  for (final name in ['_getPrintClosure', '_print', '_localKernelPath']) {
    if (!names.contains(name)) throw StateError('Missing retained hook $name');
  }
  // dart:io members the launcher reaches through the SDK's SetupDartIoLibrary.
  final io = library('dart:io');
  if (!io.procedures.any((procedure) => procedure.name.text == '_setupHooks')) {
    throw StateError('Missing retained dart:io hook _setupHooks');
  }
  // Uri.base comes from dart:io's own closure (launcher embedder.cc).
  if (!io.procedures.any(
    (procedure) => procedure.name.text == '_getUriBaseClosure',
  )) {
    throw StateError('Missing retained dart:io hook _getUriBaseClosure');
  }
  // Platform.script (DartIoSettings.script_uri).
  final platform = io.classes.singleWhere((c) => c.name == '_Platform');
  if (!platform.procedures.any(
    (procedure) => procedure.name.text == '_nativeScript' && procedure.isSetter,
  )) {
    throw StateError('Missing retained dart:io setter _Platform._nativeScript');
  }
}

/// Extracts `@Native` (`@pragma('vm:ffi:native', Native(...))`) symbol names
/// and their asset IDs from non-SDK libraries in [component].
Map<String, Object> extractNativeSymbols(Component component) {
  final symbols = <String>{};
  final byAsset = <String, Set<String>>{};

  void inspectAnnotations(List<Expression> annotations) {
    for (final expr in annotations) {
      if (expr is! ConstantExpression) continue;
      final constant = expr.constant;
      if (constant is! InstanceConstant) continue;
      if (constant.classNode.name != 'pragma') continue;
      String? pragmaName;
      Constant? pragmaOptions;
      for (final entry in constant.fieldValues.entries) {
        final fieldName = entry.key.asField.name.text;
        if (fieldName == 'name' && entry.value is StringConstant) {
          pragmaName = (entry.value as StringConstant).value;
        } else if (fieldName == 'options') {
          pragmaOptions = entry.value;
        }
      }
      if (pragmaName != 'vm:ffi:native' || pragmaOptions is! InstanceConstant) {
        continue;
      }
      String? symbol;
      String? assetId;
      for (final entry in pragmaOptions.fieldValues.entries) {
        final fieldName = entry.key.asField.name.text;
        if (fieldName == 'symbol' && entry.value is StringConstant) {
          symbol = (entry.value as StringConstant).value;
        } else if (fieldName == 'assetId' && entry.value is StringConstant) {
          assetId = (entry.value as StringConstant).value;
        }
      }
      if (symbol != null && symbol.isNotEmpty) {
        symbols.add(symbol);
        if (assetId != null && assetId.isNotEmpty) {
          byAsset.putIfAbsent(assetId, () => <String>{}).add(symbol);
        }
      }
    }
  }

  for (final library in component.libraries) {
    if (library.importUri.isScheme('dart')) continue;
    for (final proc in library.procedures) {
      inspectAnnotations(proc.annotations);
    }
    for (final cls in library.classes) {
      for (final proc in cls.procedures) {
        inspectAnnotations(proc.annotations);
      }
    }
  }

  final sortedSymbols = symbols.toList()..sort();
  final sortedAssets = <String, List<String>>{};
  for (final key in byAsset.keys.toList()..sort()) {
    sortedAssets[key] = byAsset[key]!.toList()..sort();
  }
  return {'symbols': sortedSymbols, 'assets': sortedAssets};
}
