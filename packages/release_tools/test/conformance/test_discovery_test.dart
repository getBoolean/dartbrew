import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/test_discovery.dart';
import 'package:test/test.dart';

void main() {
  group('discoverConformanceTests and directive classification', () {
    test(
      'discovers *_test.dart deterministically with explicit dispositions',
      () async {
        final tmp = await Directory.systemTemp.createTemp('conformance-disc-');
        addTearDown(() => tmp.delete(recursive: true));

        final mathDir = Directory(p.join(tmp.path, 'tests', 'lib', 'math'));
        await mathDir.create(recursive: true);

        await File(
          p.join(mathDir.path, 'helper.dart'),
        ).writeAsString('void helper() {}');
        await File(p.join(mathDir.path, 'plain_test.dart')).writeAsString('''
// VMOptions=--optimization-counter-threshold=10
void main() {}
''');
        await File(p.join(mathDir.path, 'asserts_test.dart')).writeAsString('''
// VMOptions=--enable-asserts
void main() { assert(true); }
''');
        await File(
          p.join(mathDir.path, 'default_and_asserts_test.dart'),
        ).writeAsString('''
// VMOptions=
// VMOptions=--enable-asserts
void main() {}
''');
        await File(
          p.join(mathDir.path, 'tuning_and_asserts_test.dart'),
        ).writeAsString('''
// VMOptions=--optimization-counter-threshold=10
// VMOptions=--enable-asserts
void main() {}
''');
        await File(
          p.join(mathDir.path, 'web_marker_ok_test.dart'),
        ).writeAsString('''
// [web] JS-only static error marker should not skip VM runs.
void main() {}
''');
        await File(p.join(mathDir.path, 'column_err_test.dart')).writeAsString(
          '''
void main() {
  // [error column 3]
}
''',
        );
        await File(p.join(mathDir.path, 'multi_test.dart')).writeAsString('''
void main() {
  int x = 1; //# 01: ok
}
''');
        await File(p.join(mathDir.path, 'static_err_test.dart')).writeAsString(
          '''
void main() {
  int x = 'nope';
  //      ^^^^^^
  // [cfe] A value of type 'String' can't be assigned to a variable of type 'int'.
}
''',
        );
        await File(p.join(mathDir.path, 'res_test.dart')).writeAsString('''
// OtherResources=data.bin
void main() {}
''');

        final tests = await discoverConformanceTests(
          dartSdk: tmp,
          suites: const ['lib/math'],
        );

        expect(tests.map((t) => t.id), [
          'lib/math/asserts_test',
          'lib/math/column_err_test',
          'lib/math/default_and_asserts_test',
          'lib/math/multi_test',
          'lib/math/plain_test',
          'lib/math/res_test',
          'lib/math/static_err_test',
          'lib/math/tuning_and_asserts_test',
          'lib/math/web_marker_ok_test',
        ]);

        final byId = {for (final t in tests) t.id: t};
        expect(
          byId['lib/math/plain_test']!.disposition,
          TestDisposition.runnable,
        );
        expect(
          byId['lib/math/default_and_asserts_test']!.disposition,
          TestDisposition.runnable,
        );
        expect(
          byId['lib/math/tuning_and_asserts_test']!.disposition,
          TestDisposition.runnable,
        );
        expect(
          byId['lib/math/web_marker_ok_test']!.disposition,
          TestDisposition.runnable,
        );
        expect(
          byId['lib/math/asserts_test']!.disposition,
          TestDisposition.unsupportedDirective,
        );
        expect(
          byId['lib/math/column_err_test']!.disposition,
          TestDisposition.staticErrorTest,
        );
        expect(
          byId['lib/math/multi_test']!.disposition,
          TestDisposition.multitest,
        );
        expect(
          byId['lib/math/static_err_test']!.disposition,
          TestDisposition.staticErrorTest,
        );
        expect(
          byId['lib/math/res_test']!.disposition,
          TestDisposition.unsupportedDirective,
        );
      },
    );

    test('rejects suite path traversal', () async {
      final tmp = await Directory.systemTemp.createTemp('conformance-trav-');
      addTearDown(() => tmp.delete(recursive: true));
      await Directory(p.join(tmp.path, 'tests')).create(recursive: true);

      await expectLater(
        discoverConformanceTests(dartSdk: tmp, suites: const ['../pkg']),
        throwsFormatException,
      );
      await expectLater(
        discoverConformanceTests(dartSdk: tmp, suites: const ['/etc']),
        throwsFormatException,
      );
      await expectLater(
        discoverConformanceTests(dartSdk: tmp, suites: const ['C:/Windows']),
        throwsFormatException,
      );
      await expectLater(
        discoverConformanceTests(dartSdk: tmp, suites: const ['lib/math\n']),
        throwsFormatException,
      );
    });
  });
}
