import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _tempSegments = ['out', 'test-temp', 'dartbrew'];

final Directory _repoRoot = Directory.fromUri(
  Isolate.resolvePackageUriSync(
    Uri.parse('package:dartbrew/'),
  )!.resolve('../../../'),
);

/// Package scratch root under `<repo-root>/out/test-temp/dartbrew/`.
///
/// Located outside `packages/dartbrew/` so `findOwningProject` never walks up
/// into the package's own `pubspec.yaml` during pubspec-less fixture tests,
/// and git-ignored via `/out/`.
final Directory testTempRoot = Directory(
  p.joinAll([_repoRoot.path, ..._tempSegments]),
);

/// Returns a fresh directory under [testTempRoot] for the current test (or
/// suite when called inside `setUpAll`, where `package:test` scopes
/// `addTearDown` to `tearDownAll`).
///
/// Call before opening handles/servers that register their own `addTearDown`
/// so LIFO teardown closes handles before deleting the directory.
Directory testFolder([String prefix = 'dartbrew-test-']) {
  final folder = _create(prefix);
  addTearDown(() => _delete(folder));
  return folder;
}

void _ensureTempRoot({required bool create}) {
  var current = _repoRoot.path;
  for (final segment in _tempSegments) {
    current = p.join(current, segment);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw StateError('Refusing symlink in test scratch path: $current');
    }
    if (type == FileSystemEntityType.notFound) {
      if (!create) {
        throw StateError('Missing test scratch directory: $current');
      }
      Directory(current).createSync();
      continue;
    }
    if (type != FileSystemEntityType.directory) {
      throw StateError('Expected directory in test scratch path: $current');
    }
  }
}

bool _isStrictlyWithinCanonical(String root, String candidate) {
  final rootParts = p.split(p.normalize(p.absolute(root)));
  final targetParts = p.split(p.normalize(p.absolute(candidate)));
  if (targetParts.length <= rootParts.length) return false;
  final foldCase = Platform.isWindows || Platform.isMacOS;
  for (var i = 0; i < rootParts.length; i++) {
    final a = foldCase ? rootParts[i].toLowerCase() : rootParts[i];
    final b = foldCase ? targetParts[i].toLowerCase() : targetParts[i];
    if (a != b) return false;
  }
  return true;
}

Directory _create(String prefix) {
  if (prefix.contains('/') ||
      prefix.contains(r'\') ||
      prefix.contains('..') ||
      prefix.contains(':') ||
      prefix.contains('\x00')) {
    throw ArgumentError.value(
      prefix,
      'prefix',
      'Must be a single path-component prefix without separators or "..".',
    );
  }
  _ensureTempRoot(create: true);
  return testTempRoot.createTempSync(prefix);
}

/// Retries deletion briefly because Windows can retain handles momentarily
/// after a child process exits.
Future<void> _delete(Directory folder) async {
  final type = FileSystemEntity.typeSync(folder.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type != FileSystemEntityType.directory) {
    throw StateError(
      'Refusing to delete non-directory or symlink test path: ${folder.path}',
    );
  }
  _ensureTempRoot(create: false);
  final root = testTempRoot.resolveSymbolicLinksSync();
  final target = folder.resolveSymbolicLinksSync();
  if (!_isStrictlyWithinCanonical(root, target)) {
    throw StateError('Refusing to delete directory outside $root: $target');
  }
  for (var attempt = 0; ; attempt++) {
    try {
      if (FileSystemEntity.typeSync(folder.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return;
      }
      await folder.delete(recursive: true);
      return;
    } on FileSystemException {
      if (attempt == 19) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
