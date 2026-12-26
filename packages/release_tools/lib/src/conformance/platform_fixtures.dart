import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'bounded_file.dart';
import 'models.dart';

/// Every library in a device batch must accept the same compiler options
/// and native helpers. Keep generated variants separate from ordinary tests.
String batchProfile(TestCase test) => jsonEncode([
  test.enableAsserts,
  test.vmOptions,
  test.sharedOptions,
  test.isMultitest,
  usesCo19Gc(test),
]);

Future<File> _source(Directory sdk, String path) async {
  final file = File.fromUri(sdk.uri.resolve(path));
  if (!isWithinDirectory(
    await sdk.resolveSymbolicLinks(),
    await file.resolveSymbolicLinks(),
  )) {
    throw FormatException('Test fixture escaped the SDK: $path');
  }
  return file;
}

Future<void> _copy(Directory sdk, Directory workspace, String path) async {
  final source = await _source(sdk, path);
  final file = File.fromUri(workspace.uri.resolve(path));
  await file.parent.create(recursive: true);
  await source.copy(file.path);
}

// The upstream helper throws before reaching DynamicLibrary.open on any
// platform outside its desktop/mobile list. CTR uses the ELF name lib*.so.
const _openTest = 'tests/ffi/dylib_open_test.dart';
const _dylibHelper = 'tests/ffi/dylib_utils.dart';
const _dylibDigest =
    '2d79b1d90ebd678d4928dd0c7451216b2ddc387878d11490d50b33930bf3ddfa';
const _ctrElf = "Platform.operatingSystem == 'ctr' || Platform.isLinux";

bool usesDylibHelper(TestCase test) =>
    test.suite == 'ffi' &&
    test.id == 'ffi/dylib_open_test' &&
    test.relativePath == _openTest;

final dylibHelperFingerprint = sha256
    .convert(utf8.encode('$_dylibDigest\n$_ctrElf'))
    .toString();

/// Preserve the test, including its expected exception, and extend only the
/// suffix selection in the pinned SDK helper.
Future<void> stageDylibOpen(Directory sdk, Directory workspace) async {
  final original = await readBoundedTextFile(await _source(sdk, _dylibHelper));
  if (sha256.convert(utf8.encode(original)).toString() != _dylibDigest) {
    throw const FormatException(
      'Review the changed FFI library naming helper before running it.',
    );
  }
  await _copy(sdk, workspace, _openTest);
  await File.fromUri(
    workspace.uri.resolve(_dylibHelper),
  ).writeAsString(original.replaceFirst('Platform.isLinux', _ctrElf));
}

// The upstream helper chooses a host shared library by desktop OS name.
// Its TriggerGC entry in runtime/bin/ffi_test/ffi_test_functions_vmspecific.cc
// uses this exact VM command. Link it only into the test app that needs it.
const _native = '''
#include <stddef.h>
#include "dart_native_api.h"
void ctrCo19TriggerGc(void) {
  Dart_ExecuteInternalCommand("gc-now", NULL);
}
''';
const _binding = '''
import 'dart:ffi';
@Native<Void Function()>(symbol: 'ctrCo19TriggerGc')
external void triggerGc();

''';
const _helperDigest =
    '3d3fd7bcd808339d91ef012d336449d50371eb9b6ed59e0da2e4eb92d7cd7942';
const _root = 'tests/co19/src/';
const _group = 'LanguageFeatures/FinalizationRegistry/';
final _case = RegExp(
  '^$_root$_group'
  r'ffi/(Finalizer|WeakReference)/[a-zA-Z0-9_]+\.dart$',
);

bool usesCo19Gc(TestCase test) =>
    test.suite == 'co19' &&
    test.id.startsWith('co19/') &&
    _case.hasMatch(test.relativePath) &&
    test.relativePath == '$_root${test.id.substring(5)}.dart';

/// A change in the native helper also invalidates resumable device receipts.
final co19GcFingerprint = sha256
    .convert(utf8.encode('$_helperDigest\n$_binding\n$_native'))
    .toString();

/// Stage byte-identical tests beside a CTR version of their platform helper.
/// Relative imports keep working. The SDK checkout is never modified.
Future<void> stageCo19Gc(
  Directory sdk,
  Directory workspace,
  Iterable<TestCase> tests,
) async {
  const helper = '$_root${_group}gc_utils_lib.dart';
  final original = await readBoundedTextFile(await _source(sdk, helper));
  final delay = original.indexOf('Future<void> triggerGcWithDelay');
  if (delay < 0 ||
      sha256.convert(utf8.encode(original)).toString() != _helperDigest) {
    throw const FormatException(
      'Review the changed co19 GC helper before running it.',
    );
  }
  final paths = <String>[
    for (final name in [
      'expect',
      'expect_common',
      'async_utils',
      'lang_feature_check',
    ])
      '${_root}Utils/$name.dart',
  ];
  for (final test in tests) {
    if (!usesCo19Gc(test)) throw ArgumentError.value(test.id);
    paths.add(test.relativePath);
  }
  for (final path in paths) {
    await _copy(sdk, workspace, path);
  }
  await File.fromUri(
    workspace.uri.resolve(helper),
  ).writeAsString('$_binding${original.substring(delay)}');
  await File(p.join(workspace.path, 'trigger_gc.c')).writeAsString(_native);
}
