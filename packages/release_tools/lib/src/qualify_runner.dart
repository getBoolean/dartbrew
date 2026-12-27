import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'conformance/bounded_file.dart'
    show defaultMaxTextFileBytes, isWithinDirectory, readBoundedBytesSync;
import 'fixture_receipt.dart' show snakeEntryPoint;

const _maxAzaharConfigBytes = 1024 * 1024;
final _fixtureNamePattern = RegExp(r'^[A-Za-z0-9_-]+$');
final _quotedUriPattern = RegExp(r'''['"]([^'"]+)['"]''');
final _identCharPattern = RegExp(r'[A-Za-z0-9_$]');

/// Prebuild command metadata for 1-ahead console qualification pipelining.
final class FixturePrebuildSpec {
  final String verb;
  final String project;
  final List<String> trailingArgs;

  const FixturePrebuildSpec({
    required this.verb,
    required this.project,
    required this.trailingArgs,
  });
}

/// Stages standalone fixture `<name>.dart` and all transitively referenced
/// local relative `import`/`export`/`part` files into `<standaloneRoot>/<name>/`.
///
/// Rejects invalid fixture names, escaping relative paths, non-file URIs, and
/// symbolic links in either [programsRoot] or [standaloneRoot].
Directory stageStandaloneFixture({
  required String programsRoot,
  required String standaloneRoot,
  required String name,
}) {
  if (!_fixtureNamePattern.hasMatch(name)) {
    throw FormatException('Invalid standalone fixture name: "$name".');
  }
  final canonicalPrograms = Directory(programsRoot).resolveSymbolicLinksSync();
  final entryPath = p.join(canonicalPrograms, '$name.dart');
  _verifyNoSymlinksWithin(canonicalPrograms, entryPath, expectFile: true);

  final normalizedStandalone = p.normalize(p.absolute(standaloneRoot));
  _ensureSafeDirectoryPath(normalizedStandalone);
  final destRoot = Directory(p.join(normalizedStandalone, name));
  _ensureSafeDirectoryPath(destRoot.path);

  final visited = <String>{};
  final queue = Queue<String>()..add(entryPath);
  while (queue.isNotEmpty) {
    final current = p.normalize(queue.removeFirst());
    if (!visited.add(current)) continue;
    final relative = p.relative(current, from: canonicalPrograms);
    final destination = File(p.join(destRoot.path, relative));
    _ensureSafeDestinationParent(destRoot.path, destination.path);
    File(current).copySync(destination.path);

    final sourceText = utf8.decode(
      readBoundedBytesSync(File(current), maxBytes: defaultMaxTextFileBytes),
    );
    for (final rawUri in _extractLocalDirectiveUris(sourceText)) {
      final resolved = _resolveLocalUri(canonicalPrograms, current, rawUri);
      if (resolved == null) continue;
      if (!visited.contains(resolved)) {
        queue.add(resolved);
      }
    }
  }
  return destRoot;
}

void _ensureSafeDirectoryPath(String dirPath) {
  final normalized = p.normalize(p.absolute(dirPath));
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.link) {
    throw FormatException('Unexpected symlink in staging path: $normalized');
  }
  if (type == FileSystemEntityType.notFound) {
    Directory(normalized).createSync(recursive: true);
    return;
  }
  if (type != FileSystemEntityType.directory) {
    throw FormatException('Expected directory in staging path: $normalized');
  }
}

void _ensureSafeDestinationParent(String root, String filePath) {
  if (!isWithinDirectory(root, filePath)) {
    throw FormatException('Destination escapes $root: $filePath');
  }
  final rel = p.relative(filePath, from: root);
  final parts = p.split(rel);
  var current = root;
  for (var i = 0; i < parts.length; i++) {
    current = p.join(current, parts[i]);
    final isLeaf = i == parts.length - 1;
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FormatException('Unexpected symlink in staging path: $current');
    }
    if (isLeaf) {
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw FormatException('Expected regular file destination: $current');
      }
    } else if (type == FileSystemEntityType.notFound) {
      Directory(current).createSync();
    } else if (type != FileSystemEntityType.directory) {
      throw FormatException('Expected directory in staging path: $current');
    }
  }
}

String? _resolveLocalUri(
  String canonicalPrograms,
  String currentFile,
  String rawUri,
) {
  if (rawUri.isEmpty ||
      rawUri.contains('\x00') ||
      rawUri.startsWith('dart:') ||
      rawUri.startsWith('package:')) {
    return null;
  }
  final Uri parsed;
  try {
    parsed = Uri.parse(rawUri);
  } on FormatException {
    throw FormatException('Invalid directive URI "$rawUri" in $currentFile.');
  }
  if (parsed.hasScheme || parsed.hasAuthority) {
    throw FormatException(
      'Unsupported directive URI "$rawUri" in $currentFile.',
    );
  }
  if (parsed.hasQuery || parsed.hasFragment) {
    throw FormatException(
      'Unsupported query or fragment in directive URI "$rawUri" in $currentFile.',
    );
  }
  final resolvedUri = Uri.file(currentFile).resolveUri(parsed);
  final String rawDecoded;
  try {
    rawDecoded = resolvedUri.toFilePath();
  } on UnsupportedError catch (error) {
    throw FormatException(
      'Invalid directive URI "$rawUri" in $currentFile: ${error.message}',
    );
  } on ArgumentError catch (error) {
    throw FormatException(
      'Invalid directive URI "$rawUri" in $currentFile: ${error.message}',
    );
  }
  if (rawDecoded.contains('\x00')) {
    throw FormatException('Invalid directive URI "$rawUri" in $currentFile.');
  }
  final resolvedPath = p.normalize(rawDecoded);
  if (!isWithinDirectory(canonicalPrograms, resolvedPath)) {
    throw FormatException(
      'Directive URI "$rawUri" in $currentFile escapes $canonicalPrograms.',
    );
  }
  _verifyNoSymlinksWithin(canonicalPrograms, resolvedPath, expectFile: true);
  return resolvedPath;
}

void _verifyNoSymlinksWithin(
  String root,
  String target, {
  required bool expectFile,
}) {
  if (!isWithinDirectory(root, target)) {
    throw FormatException('Fixture path escapes $root: $target');
  }
  final rel = p.relative(target, from: root);
  final parts = p.split(rel);
  var current = root;
  for (var i = 0; i < parts.length; i++) {
    current = p.join(current, parts[i]);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FormatException('Unexpected symlink in fixture sources: $current');
    }
    final isLeaf = i == parts.length - 1;
    if (isLeaf && expectFile && type != FileSystemEntityType.file) {
      throw FormatException('Missing or non-regular fixture file: $current');
    }
    if (!isLeaf && type != FileSystemEntityType.directory) {
      throw FormatException('Expected directory in fixture path: $current');
    }
  }
}

List<String> _extractLocalDirectiveUris(String source) {
  final stripped = _stripComments(source);
  final uris = <String>[];
  final len = stripped.length;
  var i = 0;

  void skipWhitespace() {
    while (i < len) {
      final c = stripped.codeUnitAt(i);
      if (c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A || c == 0xFEFF) {
        i++;
      } else {
        break;
      }
    }
  }

  String readIdentifier() {
    final start = i;
    while (i < len && _identCharPattern.hasMatch(stripped[i])) {
      i++;
    }
    return stripped.substring(start, i);
  }

  void skipStringLiteral() {
    final isRaw = stripped[i] == 'r';
    if (isRaw) i++;
    final quote = stripped.codeUnitAt(i);
    final triple =
        i + 2 < len &&
        stripped.codeUnitAt(i + 1) == quote &&
        stripped.codeUnitAt(i + 2) == quote;
    i += triple ? 3 : 1;
    while (i < len) {
      final c = stripped.codeUnitAt(i);
      if (!isRaw && c == 0x5C && i + 1 < len) {
        i += 2;
        continue;
      }
      if (c == quote) {
        if (!triple) {
          i++;
          return;
        }
        if (i + 2 < len &&
            stripped.codeUnitAt(i + 1) == quote &&
            stripped.codeUnitAt(i + 2) == quote) {
          i += 3;
          return;
        }
      }
      i++;
    }
  }

  void skipBalanced(int openCode, int closeCode) {
    var depth = 0;
    while (i < len) {
      final c = stripped.codeUnitAt(i);
      if (c == 0x27 || c == 0x22) {
        skipStringLiteral();
        continue;
      }
      if (c == 0x72 &&
          i + 1 < len &&
          (stripped.codeUnitAt(i + 1) == 0x27 ||
              stripped.codeUnitAt(i + 1) == 0x22)) {
        skipStringLiteral();
        continue;
      }
      if (c == openCode) {
        depth++;
      } else if (c == closeCode) {
        depth--;
        i++;
        if (depth == 0) return;
        continue;
      }
      i++;
    }
  }

  String readStatementBody() {
    final start = i;
    while (i < len) {
      final c = stripped.codeUnitAt(i);
      if (c == 0x27 || c == 0x22) {
        skipStringLiteral();
        continue;
      }
      if (c == 0x72 &&
          i + 1 < len &&
          (stripped.codeUnitAt(i + 1) == 0x27 ||
              stripped.codeUnitAt(i + 1) == 0x22)) {
        skipStringLiteral();
        continue;
      }
      if (c == 0x3B) {
        final body = stripped.substring(start, i);
        i++;
        return body;
      }
      i++;
    }
    return stripped.substring(start);
  }

  void skipMetadata() {
    i++; // Skip '@'.
    readIdentifier();
    skipWhitespace();
    while (i < len && stripped.codeUnitAt(i) == 0x2E) {
      i++;
      skipWhitespace();
      readIdentifier();
      skipWhitespace();
    }
    if (i < len && stripped.codeUnitAt(i) == 0x28) {
      skipBalanced(0x28, 0x29);
    }
  }

  while (i < len) {
    skipWhitespace();
    if (i >= len) break;
    if (stripped.codeUnitAt(i) == 0x40) {
      skipMetadata();
      continue;
    }
    final keywordStart = i;
    final keyword = readIdentifier();
    if (keyword == 'library') {
      readStatementBody();
      continue;
    }
    if (keyword == 'import' || keyword == 'export' || keyword == 'part') {
      final body = readStatementBody();
      final trimmed = body.trimLeft();
      if (keyword == 'part' && RegExp(r'^of\b').hasMatch(trimmed)) {
        final afterOf = trimmed.substring(2).trimLeft();
        if (afterOf.startsWith("'") ||
            afterOf.startsWith('"') ||
            afterOf.startsWith("r'") ||
            afterOf.startsWith('r"')) {
          for (final match in _quotedUriPattern.allMatches(afterOf)) {
            uris.add(match.group(1)!);
          }
        }
        continue;
      }
      for (final match in _quotedUriPattern.allMatches(body)) {
        uris.add(match.group(1)!);
      }
      continue;
    }
    // Reached the first non-directive declaration.
    i = keywordStart;
    break;
  }
  return uris;
}

String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  final len = source.length;

  void copyString() {
    final isRaw = source.codeUnitAt(i) == 0x72;
    if (isRaw) {
      out.writeCharCode(source.codeUnitAt(i++));
    }
    final quote = source.codeUnitAt(i);
    final triple =
        i + 2 < len &&
        source.codeUnitAt(i + 1) == quote &&
        source.codeUnitAt(i + 2) == quote;
    if (triple) {
      out.write(source.substring(i, i + 3));
      i += 3;
    } else {
      out.writeCharCode(source.codeUnitAt(i++));
    }
    while (i < len) {
      final c = source.codeUnitAt(i);
      if (!isRaw && c == 0x5C && i + 1 < len) {
        out.writeCharCode(c);
        out.writeCharCode(source.codeUnitAt(i + 1));
        i += 2;
        continue;
      }
      if (c == quote) {
        if (!triple) {
          out.writeCharCode(source.codeUnitAt(i++));
          return;
        }
        if (i + 2 < len &&
            source.codeUnitAt(i + 1) == quote &&
            source.codeUnitAt(i + 2) == quote) {
          out.write(source.substring(i, i + 3));
          i += 3;
          return;
        }
      }
      out.writeCharCode(source.codeUnitAt(i++));
    }
  }

  while (i < len) {
    final c = source.codeUnitAt(i);
    final next = i + 1 < len ? source.codeUnitAt(i + 1) : -1;
    if (c == 0x27 || c == 0x22) {
      copyString();
      continue;
    }
    if (c == 0x72 && (next == 0x27 || next == 0x22)) {
      copyString();
      continue;
    }
    if (c == 0x2F && next == 0x2F) {
      i += 2;
      while (i < len && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }
    if (c == 0x2F && next == 0x2A) {
      var depth = 1;
      i += 2;
      while (i < len && depth > 0) {
        final cc = source.codeUnitAt(i);
        final cn = i + 1 < len ? source.codeUnitAt(i + 1) : -1;
        if (cc == 0x2F && cn == 0x2A) {
          depth++;
          i += 2;
        } else if (cc == 0x2A && cn == 0x2F) {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      out.writeCharCode(0x20);
      continue;
    }
    out.writeCharCode(c);
    i++;
  }
  return out.toString();
}

/// Prepares per-worker Azahar isolation environment overrides for parallel
/// `--jobs > 1` runs, failing loudly if host isolation cannot be guaranteed.
Map<String, String> prepareAzaharWorkerEnv({
  required Directory output,
  required int workerIndex,
  required int jobs,
  required String? azaharOption,
  Map<String, String>? hostEnvironment,
  String? operatingSystem,
}) {
  if (jobs <= 1) return const {};
  final env = hostEnvironment ?? Platform.environment;
  if ((env['DARTBREW_AZAHAR_SDMC'] ?? '').isNotEmpty) {
    throw const FormatException(
      'DARTBREW_AZAHAR_SDMC pins a single shared SD card; unset it or use '
      '--jobs 1.',
    );
  }
  final os = operatingSystem ?? Platform.operatingSystem;
  if (os != 'linux' && os != 'windows') {
    throw const FormatException(
      'macOS Azahar shares ~/Library/Application Support/Azahar across '
      'processes; use --jobs 1.',
    );
  }

  final exe = _findAzahar(azaharOption, env, operatingSystem: os);
  if (exe == null) {
    throw const FormatException(
      'Cannot verify Azahar isolation for --jobs > 1 because the Azahar '
      'executable was not found. Pass --azahar <path> or use --jobs 1.',
    );
  }
  final resolvedExe = File(exe).resolveSymbolicLinksSync();
  for (final portableDir in <String>{
    p.join(p.dirname(exe), 'user'),
    p.join(p.dirname(resolvedExe), 'user'),
  }) {
    if (FileSystemEntity.typeSync(portableDir, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FormatException(
        'Portable Azahar shares $portableDir across processes; remove it or '
        'use --jobs 1.',
      );
    }
  }

  final absOutput = p.normalize(p.absolute(output.path));
  final workerDir = Directory(
    p.join(absOutput, 'azahar-workers', 'worker-$workerIndex'),
  );
  if (os == 'linux') {
    final data = Directory(p.join(workerDir.path, 'data'));
    final config = Directory(p.join(workerDir.path, 'config'))
      ..createSync(recursive: true);
    final sdmc = Directory(p.join(data.path, 'azahar-emu', 'sdmc'))
      ..createSync(recursive: true);
    final hostXdg = env['XDG_DATA_HOME'];
    final hostHome = env['HOME'];
    final hostConfig = hostXdg != null && hostXdg.isNotEmpty
        ? Directory(p.join(hostXdg, 'azahar-emu', 'config'))
        : (hostHome != null && hostHome.isNotEmpty
              ? Directory(
                  p.join(hostHome, '.local', 'share', 'azahar-emu', 'config'),
                )
              : null);
    if (hostConfig != null &&
        FileSystemEntity.typeSync(hostConfig.path, followLinks: false) ==
            FileSystemEntityType.directory) {
      _verifyNoCustomStorage(hostConfig);
      _copyDirectoryRegular(
        hostConfig,
        Directory(p.join(data.path, 'azahar-emu', 'config')),
      );
    }
    // Leave XDG_CACHE_HOME untouched so parallel workers share NativeCache.
    return {
      'XDG_DATA_HOME': data.path,
      'XDG_CONFIG_HOME': config.path,
      'DARTBREW_AZAHAR_SDMC': sdmc.path,
    };
  }

  final appData = Directory(p.join(workerDir.path, 'AppData', 'Roaming'));
  final sdmc = Directory(p.join(appData.path, 'Azahar', 'sdmc'))
    ..createSync(recursive: true);
  final hostAppData = env['APPDATA'];
  if (hostAppData != null && hostAppData.isNotEmpty) {
    final hostConfig = Directory(p.join(hostAppData, 'Azahar', 'config'));
    if (FileSystemEntity.typeSync(hostConfig.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      _verifyNoCustomStorage(hostConfig);
      _copyDirectoryRegular(
        hostConfig,
        Directory(p.join(appData.path, 'Azahar', 'config')),
      );
    }
  }
  return {'APPDATA': appData.path, 'DARTBREW_AZAHAR_SDMC': sdmc.path};
}

String? _findAzahar(
  String? explicit,
  Map<String, String> env, {
  required String operatingSystem,
}) {
  if (explicit != null && explicit.isNotEmpty) {
    final abs = p.normalize(p.absolute(explicit));
    return FileSystemEntity.typeSync(abs) == FileSystemEntityType.file
        ? abs
        : null;
  }
  final envPath = env['DARTBREW_AZAHAR'];
  if (envPath != null && envPath.isNotEmpty) {
    final abs = p.normalize(p.absolute(envPath));
    return FileSystemEntity.typeSync(abs) == FileSystemEntityType.file
        ? abs
        : null;
  }
  final isWindows = operatingSystem == 'windows';
  final separator = isWindows ? ';' : ':';
  final names = isWindows
      ? const ['azahar.exe']
      : const ['azahar', 'azahar.AppImage'];
  final pathVar = env['PATH'] ?? env['Path'] ?? '';
  for (var dir in pathVar.split(separator)) {
    dir = dir.trim();
    if (dir.length >= 2 && dir.startsWith('"') && dir.endsWith('"')) {
      dir = dir.substring(1, dir.length - 1);
    }
    if (dir.isEmpty) continue;
    for (final name in names) {
      final candidate = p.join(dir, name);
      if (FileSystemEntity.typeSync(candidate) == FileSystemEntityType.file) {
        return p.normalize(p.absolute(candidate));
      }
    }
  }
  return null;
}

void _verifyNoCustomStorage(Directory configDir) {
  for (final name in const ['qt-config.ini', 'emu.ini']) {
    final file = File(p.join(configDir.path, name));
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      continue;
    }
    final text = utf8.decode(
      readBoundedBytesSync(file, maxBytes: _maxAzaharConfigBytes),
      allowMalformed: true,
    );
    String? section;
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.startsWith('[') && line.endsWith(']')) {
        section = line
            .substring(1, line.length - 1)
            .trim()
            .replaceAll('%20', ' ')
            .toLowerCase();
        continue;
      }
      if (section != 'data storage') continue;
      final eq = line.indexOf('=');
      if (eq < 0) continue;
      final key = line.substring(0, eq).trim().toLowerCase();
      var value = line.substring(eq + 1).trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      if (key == 'use_custom_storage' &&
          !const {
            'false',
            '0',
            'no',
            'off',
            '',
          }.contains(value.toLowerCase())) {
        throw FormatException(
          'Host Azahar config (${file.path}) enables use_custom_storage=$value, '
          'which overrides per-worker SDMC isolation; disable custom storage '
          'or use --jobs 1.',
        );
      }
    }
  }
}

void _copyDirectoryRegular(Directory from, Directory to) {
  to.createSync(recursive: true);
  for (final entry in from.listSync(followLinks: false)) {
    final type = FileSystemEntity.typeSync(entry.path, followLinks: false);
    final dest = p.join(to.path, p.basename(entry.path));
    if (type == FileSystemEntityType.directory) {
      _copyDirectoryRegular(Directory(entry.path), Directory(dest));
    } else if (type == FileSystemEntityType.file) {
      File(entry.path).copySync(dest);
    }
  }
}

/// Leases a free loopback TCP port not currently present in [leasedPorts].
Future<int> leaseLoopbackPort(Set<int> leasedPorts) async {
  final skipped = <ServerSocket>[];
  try {
    for (var attempt = 0; attempt < 32; attempt++) {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      if (leasedPorts.add(port)) {
        await socket.close();
        return port;
      }
      skipped.add(socket);
    }
    throw StateError('Unable to lease a unique loopback TCP port.');
  } finally {
    for (final socket in skipped) {
      await socket.close();
    }
  }
}

/// Returns the `--build-only` specification for [name] when it supports clean
/// 1-ahead host prebuilding during console qualification, or `null` otherwise.
FixturePrebuildSpec? prebuildSpecFor({
  required String name,
  required String work,
  required String programs,
  required bool standalone,
  required bool azahar,
}) {
  if (const {
    'created_project_test',
    'kernel_uri',
    'ffigen_libctru',
    'package_entry',
  }.contains(name)) {
    return null;
  }
  if (standalone) {
    return FixturePrebuildSpec(
      verb: 'run',
      project: p.join(work, 'standalone', name),
      trailingArgs: ['$name.dart'],
    );
  }
  if (name == 'snake') {
    return FixturePrebuildSpec(
      verb: 'test',
      project: p.join(work, 'test', 'projects', 'snake'),
      trailingArgs: [snakeEntryPoint(console: !azahar)],
    );
  }
  if (name == 'dartbrew_test') {
    return FixturePrebuildSpec(
      verb: 'test',
      project: p.join(programs, 'dartbrew_test'),
      trailingArgs: const [],
    );
  }
  return FixturePrebuildSpec(
    verb: 'run',
    project: p.join(programs, name),
    trailingArgs: const ['bin/main.dart'],
  );
}

/// Atomically writes [contents] to [path] via an exclusive random sibling temp
/// file and rename, rejecting symlinked parents or non-regular targets.
void writeFileAtomic(String path, String contents) {
  final normalized = p.normalize(p.absolute(path));
  final parentDir = p.dirname(normalized);
  if (FileSystemEntity.typeSync(parentDir, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException(
      'Refusing to write into missing or symlinked directory',
      parentDir,
    );
  }
  final existingType = FileSystemEntity.typeSync(
    normalized,
    followLinks: false,
  );
  if (existingType != FileSystemEntityType.notFound &&
      existingType != FileSystemEntityType.file) {
    throw FileSystemException(
      'Refusing to overwrite non-regular file or symbolic link',
      normalized,
    );
  }
  final random = Random.secure();
  final nonce = List.generate(
    8,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final temp = File('$normalized.tmp.$pid.$nonce');
  try {
    temp.createSync(exclusive: true);
    temp.writeAsStringSync(contents);
    temp.renameSync(normalized);
  } on Object {
    if (temp.existsSync()) {
      try {
        temp.deleteSync();
      } on Object {
        // Preserve original error.
      }
    }
    rethrow;
  }
}
