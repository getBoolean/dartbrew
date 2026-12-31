// Producer compiles this driver into the SDK's native ctr-kernel executable.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:frontend_server/starter.dart' as frontend_server;
import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart';
import 'package:vm/kernel_front_end.dart'
    show createCompilerArgParser, runCompiler;
import 'package:vm/modular/target/install.dart' show installAdditionalTargets;

const _frontendServerFlag = '--frontend-server';
const _inspectKernelFlag = '--inspect-kernel=';
const _platformFlag = '--platform=';
const _writeNativeSymbolsFlag = '--write-native-symbols=';
const _maxDepfileBytes = 4 * 1024 * 1024;
const _depfileReadChunkBytes = 64 * 1024;

/// Loads [outputPath] into a [Component], optionally reading [platformPath]
/// first so `--no-link-platform` kernels have bound `dart:*` references.
Component loadKernelComponent(String outputPath, {String? platformPath}) =>
    _loadKernelWithPlatformUris(
      outputPath,
      platformPath: platformPath,
    ).component;

({Component component, Set<Uri> platformUris}) _loadKernelWithPlatformUris(
  String outputPath, {
  String? platformPath,
}) {
  final component = Component();
  var platformUris = const <Uri>{};
  if (platformPath != null) {
    BinaryBuilder(File(platformPath).readAsBytesSync())
        .readComponent(component);
    platformUris = component.uriToSource.keys.toSet();
  }
  BinaryBuilder(File(outputPath).readAsBytesSync()).readComponent(component);
  return (component: component, platformUris: platformUris);
}

/// Removes dependency entries originating from [platformUris] out of the
/// Ninja depfile written by `kernel_front_end.dart`.
///
/// Preserves the target prefix before `:` and every non-platform dependency
/// token verbatim. Leaves [depfile] untouched when it is not a regular file,
/// exceeds [_maxDepfileBytes], contains invalid UTF-8, when [platformUris] has
/// no `file:` URIs, or when the depfile has no valid single rule separator so
/// downstream parsing fails closed.
void stripPlatformDepfileEntries(File depfile, Set<Uri> platformUris) {
  if (FileSystemEntity.typeSync(depfile.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return;
  }
  final platformPaths = <String>{
    for (final uri in platformUris)
      if (uri.isScheme('file')) _depfilePathKey(uri.toFilePath()),
  };
  if (platformPaths.isEmpty) return;

  final bytes = _readRegularFileBounded(depfile, _maxDepfileBytes);
  if (bytes == null || bytes.isEmpty) return;
  final String raw;
  try {
    raw = utf8.decode(bytes);
  } on FormatException {
    return;
  }
  if (raw.isEmpty || raw.contains('\x00')) return;

  final joined = raw.replaceAll(RegExp(r'\\\r?\n'), ' ');
  final nonEmpty = [
    for (final line in joined.split('\n'))
      if (line.trim().isNotEmpty) line,
  ];
  if (nonEmpty.isEmpty) return;
  for (var idx = 1; idx < nonEmpty.length; idx++) {
    if (_findDepfileSeparator(nonEmpty[idx]) >= 0) return;
  }

  final ruleText = nonEmpty.join(' ');
  final separator = _findDepfileSeparator(ruleText);
  if (separator < 0) return;

  final targetPrefix = ruleText.substring(0, separator + 1);
  final depsText = ruleText.substring(separator + 1);
  final kept = <String>[];
  var removedAny = false;
  var i = 0;
  final len = depsText.length;
  bool isWs(int c) => c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A;

  while (i < len) {
    while (i < len && isWs(depsText.codeUnitAt(i))) {
      i++;
    }
    if (i >= len) break;
    final tokenStart = i;
    final buf = StringBuffer();
    while (i < len && !isWs(depsText.codeUnitAt(i))) {
      final c = depsText.codeUnitAt(i);
      if (c == 0x5C && i + 1 < len) {
        final next = depsText.codeUnitAt(i + 1);
        if (next == 0x5C ||
            next == 0x20 ||
            next == 0x3A ||
            next == 0x23 ||
            next == 0x09) {
          buf.writeCharCode(next);
          i += 2;
          continue;
        }
        buf.writeCharCode(c);
        i++;
        continue;
      }
      if (c == 0x24 && i + 1 < len && depsText.codeUnitAt(i + 1) == 0x24) {
        buf.writeCharCode(0x24);
        i += 2;
        continue;
      }
      buf.writeCharCode(c);
      i++;
    }
    final rawToken = depsText.substring(tokenStart, i);
    final key = _depfilePathKey(buf.toString());
    if (platformPaths.contains(key)) {
      removedAny = true;
    } else {
      kept.add(rawToken);
    }
  }
  if (!removedAny) return;
  final content = '$targetPrefix${kept.isEmpty ? '' : ' ${kept.join(' ')}'}\n';
  _writeRegularFileAtomically(depfile, content);
}

Uint8List? _readRegularFileBounded(File file, int maxBytes) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  RandomAccessFile? raf;
  try {
    raf = file.openSync();
    final builder = BytesBuilder(copy: false);
    var total = 0;
    while (true) {
      final remaining = maxBytes - total;
      final toRead = remaining < _depfileReadChunkBytes
          ? remaining + 1
          : _depfileReadChunkBytes;
      final chunk = raf.readSync(toRead);
      if (chunk.isEmpty) break;
      total += chunk.length;
      if (total > maxBytes) return null;
      builder.add(chunk);
    }
    return builder.takeBytes();
  } on FileSystemException {
    return null;
  } finally {
    try {
      raf?.closeSync();
    } on FileSystemException {
      // Ignore close errors after reading finishes or fails.
    }
  }
}

void _writeRegularFileAtomically(File target, String content) {
  final random = Random.secure();
  final nonce = List<String>.generate(
    8,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final tempFile = File('${target.path}.tmp.$pid.$nonce');
  var created = false;
  var renamed = false;
  try {
    tempFile.createSync(exclusive: true);
    created = true;
    tempFile.writeAsStringSync(content);
    if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    tempFile.renameSync(target.path);
    renamed = true;
  } finally {
    if (created && !renamed) {
      try {
        tempFile.deleteSync();
      } on FileSystemException {
        // Best-effort cleanup of temp file created by this call.
      }
    }
  }
}

String _depfilePathKey(String path) {
  final normalized = Platform.isWindows ? path.replaceAll(r'\', '/') : path;
  return (Platform.isWindows || Platform.isMacOS)
      ? normalized.toLowerCase()
      : normalized;
}

int _findDepfileSeparator(String text) {
  final len = text.length;
  var i = 0;
  while (i < len) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C && i + 1 < len) {
      final next = text.codeUnitAt(i + 1);
      if (next == 0x5C || next == 0x20 || next == 0x3A || next == 0x23) {
        i += 2;
        continue;
      }
    }
    if (c == 0x3A) {
      final next = i + 1 < len ? text.codeUnitAt(i + 1) : -1;
      if (next == -1 ||
          next == 0x20 ||
          next == 0x09 ||
          next == 0x0D ||
          next == 0x0A) {
        return i;
      }
    }
    i++;
  }
  return -1;
}

int _inspectKernel(List<String> arguments) {
  String? kernelPath;
  String? platformPath;
  String? nativeSymbolsOutput;
  for (final arg in arguments) {
    if (arg.startsWith(_inspectKernelFlag)) {
      if (kernelPath != null) {
        stderr.writeln('Duplicate --inspect-kernel argument.');
        return 64;
      }
      kernelPath = arg.substring(_inspectKernelFlag.length);
    } else if (arg.startsWith(_platformFlag)) {
      if (platformPath != null) {
        stderr.writeln('Duplicate --platform argument.');
        return 64;
      }
      platformPath = arg.substring(_platformFlag.length);
    } else if (arg.startsWith(_writeNativeSymbolsFlag)) {
      if (nativeSymbolsOutput != null) {
        stderr.writeln('Duplicate --write-native-symbols argument.');
        return 64;
      }
      nativeSymbolsOutput = arg.substring(_writeNativeSymbolsFlag.length);
    } else {
      stderr.writeln('Unknown --inspect-kernel argument: $arg');
      return 64;
    }
  }
  if (kernelPath == null ||
      kernelPath.isEmpty ||
      platformPath == null ||
      platformPath.isEmpty) {
    stderr.writeln(
      'Usage: ctr-kernel --inspect-kernel=<kernel> --platform=<platform.dill> '
      '[--write-native-symbols=<json>]',
    );
    return 64;
  }
  if (nativeSymbolsOutput != null && nativeSymbolsOutput.isEmpty) {
    stderr.writeln('--write-native-symbols requires a non-empty path.');
    return 64;
  }
  if (FileSystemEntity.typeSync(kernelPath, followLinks: false) !=
      FileSystemEntityType.file) {
    stderr.writeln('Kernel file is missing or not a regular file: $kernelPath');
    return 1;
  }
  if (FileSystemEntity.typeSync(platformPath, followLinks: false) !=
      FileSystemEntityType.file) {
    stderr.writeln(
      'Platform kernel is missing or not a regular file: $platformPath',
    );
    return 1;
  }
  try {
    final loaded = _loadKernelWithPlatformUris(
      kernelPath,
      platformPath: platformPath,
    );
    verifyRetainedHooks(loaded.component);
    if (nativeSymbolsOutput != null) {
      final outType = FileSystemEntity.typeSync(
        nativeSymbolsOutput,
        followLinks: false,
      );
      if (outType != FileSystemEntityType.notFound &&
          outType != FileSystemEntityType.file) {
        stderr.writeln(
          'Native symbols output is not a regular file: $nativeSymbolsOutput',
        );
        return 1;
      }
      final extracted = extractNativeSymbols(loaded.component);
      File(nativeSymbolsOutput).writeAsStringSync('${jsonEncode(extracted)}\n');
    }
    return 0;
  } on Object catch (error) {
    stderr.writeln('Kernel inspection failed: $error');
    return 1;
  }
}

Future<void> main(List<String> arguments) async {
  if (arguments.isNotEmpty && arguments.first == _frontendServerFlag) {
    installAdditionalTargets();
    exitCode = await frontend_server.starter(arguments.sublist(1));
    return;
  }
  if (arguments.any((arg) => arg.startsWith(_inspectKernelFlag))) {
    exitCode = _inspectKernel(arguments);
    return;
  }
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
  final depfile = options.option('depfile');
  final platform = options.option('platform');
  final linkPlatform = options.flag('link-platform');
  final depfileFile = (depfile != null && depfile.isNotEmpty)
      ? File(depfile)
      : null;
  final hasPlatform = platform != null && platform.isNotEmpty;
  String? platformPath;
  if (!linkPlatform) {
    if (!hasPlatform) {
      throw StateError('--no-link-platform requires --platform <SDK platform>');
    }
    platformPath = platform;
  }
  final loaded = _loadKernelWithPlatformUris(
    output,
    platformPath: platformPath,
  );
  final component = loaded.component;
  if (depfileFile != null &&
      hasPlatform &&
      FileSystemEntity.typeSync(depfileFile.path, followLinks: false) ==
          FileSystemEntityType.file) {
    final Set<Uri> uris;
    if (platformPath != null) {
      uris = loaded.platformUris;
    } else {
      final platformComponent = Component();
      BinaryBuilder(File(platform).readAsBytesSync())
          .readComponent(platformComponent);
      uris = platformComponent.uriToSource.keys.toSet();
    }
    stripPlatformDepfileEntries(depfileFile, uris);
  }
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
  for (final name in [
    '_getPrintClosure',
    '_print',
    '_localKernelPath',
    '_configurePackageConfig',
  ]) {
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
