import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/status_file.dart';
import 'package:test/test.dart';

void main() {
  group('StatusFile.parse and evaluation', () {
    test('parses sections, conditions, and R19 categories', () {
      final status = StatusFile.parse('''
# Comment line
lib/isolate/*spawn_uri*: Skip # [unsupported-by-design] No spawnUri on CTR.

[ \$mode == aot && \$environment == azahar ]
corelib/slow_test: Pass, Timeout # [azahar-limitation] Slow under emulation.

[ \$mode == jit || \$environment == hardware ]
corelib/jit_only_test: Fail # [out-of-scope] Needs JIT hook.
''');

      expect(status.rules, hasLength(3));
      final spawnRule = status.match(
        'lib/isolate/simple_spawn_uri_test',
        mode: ConformanceMode.aot,
        environment: ConformanceEnvironment.azahar,
      );
      expect(spawnRule, isNotNull);
      expect(spawnRule!.expectedOutcomes, [ExpectedOutcome.skip]);
      expect(spawnRule.r19Category, R19Category.unsupportedByDesign);

      final slowAzahar = status.match(
        'corelib/slow_test',
        mode: ConformanceMode.aot,
        environment: ConformanceEnvironment.azahar,
      );
      expect(slowAzahar?.expectedOutcomes, [
        ExpectedOutcome.pass,
        ExpectedOutcome.timeout,
      ]);

      final slowHw = status.match(
        'corelib/slow_test',
        mode: ConformanceMode.aot,
        environment: ConformanceEnvironment.hardware,
      );
      expect(slowHw, isNull);

      final jitHw = status.match(
        'corelib/jit_only_test',
        mode: ConformanceMode.aot,
        environment: ConformanceEnvironment.hardware,
      );
      expect(jitHw?.expectedOutcomes, [ExpectedOutcome.fail]);
    });

    test('rejects non-Pass rules missing R19 category or reason', () {
      expect(
        () => StatusFile.parse('corelib/foo_test: Skip'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse('corelib/foo_test: Fail # missing tag'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse('corelib/foo_test: Skip # [unknown-tag] reason'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse('corelib/foo_test: Skip # [out-of-scope]'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse(
          'corelib/foo_test: Pass, Skip # [out-of-scope] conflicting skip',
        ),
        throwsFormatException,
      );
    });

    test('rejects path traversal and invalid condition expressions', () {
      expect(
        () => StatusFile.parse('../escape: Skip # [out-of-scope] bad'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse('/abs/path: Skip # [out-of-scope] bad'),
        throwsFormatException,
      );
      expect(
        () => StatusFile.parse(
          '[ \$mode == aot || \$unknown == x ]\ncorelib/a: Pass',
        ),
        throwsFormatException,
      );
    });

    test('globMatches supports * and ** without backtracking issues', () {
      expect(
        globMatches('lib/isolate/*spawn_uri*', 'lib/isolate/a_spawn_uri_test'),
        isTrue,
      );
      expect(
        globMatches('lib/isolate/*', 'lib/isolate/nested/foo_test'),
        isFalse,
      );
      expect(
        globMatches('lib/isolate/**', 'lib/isolate/nested/foo_test'),
        isTrue,
      );
      expect(globMatches('lib/mirrors/**', 'lib/mirrors/a/b/c_test'), isTrue);
      expect(globMatches('corelib/list_test', 'corelib/list_test'), isTrue);
      expect(globMatches('corelib/list_test', 'corelib/list_test2'), isFalse);
    });

    test(
      'findStaleRules flags unmatched rules including wildcards within requested suites',
      () {
        final status = StatusFile.parse('''
lib/math/missing_test: Skip # [out-of-scope] Stale math test.
lib/math*: Skip # [out-of-scope] Stale wildcard matching suite.
**/nonexistent_test: Skip # [out-of-scope] Stale recursive wildcard.
lib/math/min_max_test: Skip # [out-of-scope] Active math test.
corelib/other_test: Skip # [out-of-scope] Unrelated suite.
''');
        final stale = status.findStaleRules(
          discoveredTestIds: const ['lib/math/min_max_test'],
          mode: ConformanceMode.aot,
          environment: ConformanceEnvironment.azahar,
          suites: const ['lib/math'],
        );
        expect(stale.map((r) => r.pattern), [
          'lib/math/missing_test',
          'lib/math*',
          '**/nonexistent_test',
        ]);
      },
    );

    test('repository test/conformance/ctr.status parses cleanly', () {
      final repoRoot = p.normalize(p.join(Directory.current.path, '..', '..'));
      final file = File(p.join(repoRoot, 'test', 'conformance', 'ctr.status'));
      expect(file.existsSync(), isTrue);
      final parsed = StatusFile.parse(file.readAsStringSync());
      expect(parsed.rules, isNotEmpty);
    });
  });
}
