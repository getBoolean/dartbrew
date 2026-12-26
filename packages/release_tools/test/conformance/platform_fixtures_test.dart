import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/batch_harness.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/platform_fixtures.dart';
import 'package:release_tools/src/conformance/runner.dart';
import 'package:test/test.dart';

void main() {
  const id =
      'co19/LanguageFeatures/FinalizationRegistry/ffi/Finalizer/attach_A01_t01';
  const relative =
      'tests/co19/src/LanguageFeatures/FinalizationRegistry/ffi/Finalizer/attach_A01_t01.dart';
  TestCase sample(String name, String path, {String suite = 'co19'}) =>
      TestCase(
        id: name,
        suite: suite,
        relativePath: path,
        absolutePath: p.join(
          Directory.current.path,
          p.joinAll(path.split('/')),
        ),
        disposition: TestDisposition.runnable,
      );
  final gc = sample(id, relative);

  test('only CTR stages the FFI library naming helper', () {
    const path = 'tests/ffi/dylib_open_test.dart';
    final test = sample('ffi/dylib_open_test', path, suite: 'ffi');
    final host = generateBatchEntrypoint([test], batchToken: 'host');
    final ctr = generateBatchEntrypoint(
      [test],
      batchToken: 'target',
      ctrFixtures: true,
    );
    expect(host, contains(Uri.file(test.absolutePath).toString()));
    expect(ctr, contains('import "$path" as t0;'));
    expect(ctr, isNot(contains(Uri.file(test.absolutePath).toString())));
    expect(usesDylibHelper(sample(test.id, path)), isFalse);
    expect(usesDylibHelper(sample(test.id, '../$path', suite: 'ffi')), isFalse);
    expect(usesDylibHelper(sample('ffi/other', path, suite: 'ffi')), isFalse);
  });

  test('a changed FFI helper fails before staging the test', () async {
    final sdk = await Directory.systemTemp.createTemp('ffi-sdk-');
    final work = await Directory.systemTemp.createTemp('ffi-work-');
    addTearDown(() => sdk.delete(recursive: true));
    addTearDown(() => work.delete(recursive: true));
    final helper = File.fromUri(sdk.uri.resolve('tests/ffi/dylib_utils.dart'));
    await helper.parent.create(recursive: true);
    await helper.writeAsString('if (Platform.isLinux) return ".so";');
    await expectLater(stageDylibOpen(sdk, work), throwsFormatException);
    expect(work.listSync(), isEmpty);
  });

  test('only the co19 GC group needs the native test library', () {
    final other = sample(
      'co19/LibTest/core/Foo',
      'tests/co19/src/LibTest/core/Foo.dart',
    );
    final batches = conformanceBatches([other, gc], 100).toList();
    expect(batches, [
      [other],
      [gc],
    ]);
  });

  test('host runs keep the original SDK import', () {
    final source = generateBatchEntrypoint([gc], batchToken: 'host');
    expect(source, contains(Uri.file(gc.absolutePath).toString()));
  });

  test(
    'device batches import the unchanged staged test with a relative URI',
    () {
      final source = generateBatchEntrypoint(
        [gc],
        batchToken: 'target',
        ctrFixtures: true,
      );
      expect(source, contains(relative));
      expect(source, isNot(contains(Uri.file(gc.absolutePath).toString())));
    },
  );

  test(
    'unrelated or escaping inventory paths cannot select a native fixture',
    () {
      expect(usesCo19Gc(sample('other', relative)), isFalse);
      expect(usesCo19Gc(sample(id, '../$relative')), isFalse);
      expect(
        usesCo19Gc(
          sample(
            '$id/../case',
            relative.replaceFirst('.dart', '/../case.dart'),
          ),
        ),
        isFalse,
      );
    },
  );

  test('a changed SDK helper fails before writing fixture sources', () async {
    final sdk = await Directory.systemTemp.createTemp('co19-sdk-');
    final work = await Directory.systemTemp.createTemp('co19-work-');
    addTearDown(() => sdk.delete(recursive: true));
    addTearDown(() => work.delete(recursive: true));
    final helper = File.fromUri(
      sdk.uri.resolve(
        'tests/co19/src/LanguageFeatures/FinalizationRegistry/gc_utils_lib.dart',
      ),
    );
    await helper.parent.create(recursive: true);
    await helper.writeAsString('Future<void> triggerGcWithDelay() async {}');
    await expectLater(stageCo19Gc(sdk, work, [gc]), throwsFormatException);
    expect(work.listSync(), isEmpty);
  });
}
