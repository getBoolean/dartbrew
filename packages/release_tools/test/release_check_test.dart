import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:dartbrew/sdk_manifest.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/compatibility_evidence.dart';
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/library_probes.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/public_api_inventory.dart';
import 'package:release_tools/src/conformance/qualification.dart';
import 'package:release_tools/src/conformance/status_file.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:release_tools/src/fixture_receipt.dart';
import 'package:release_tools/src/release_check.dart';
import 'package:release_tools/src/upstream.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

const version = '0.1.0-preview.5';
const supportedHosts = ['windows-x64', 'linux-x64', 'macos-arm64'];
const azaharNoJit =
    'Azahar cannot run the JIT VM (needs Luma3DS custom SVC 0x80)';

String digestOf(String text) => sha256.convert(utf8.encode(text)).toString();

Map<String, Object?> feature(
  String name, [
  Map<String, Object?> results = const {},
]) => {
  'name': name,
  'covers': 'U6, R1',
  'results': {
    'console_aot': 'pass',
    'console_jit': 'pass',
    'azahar_aot': 'pass',
    ...results,
  },
};

Map<String, Object?> hostEntry(String host, {String? archive}) => {
  'host': host,
  'sdk_archive': archive ?? 'dartbrew-$version-$host.zip',
  'sdk_sha256': digestOf('qualified $host'),
  'result': 'pass',
};

/// A results document shaped like preview.5 that qualifies every archive
/// written by [Fixture.archive].
Map<String, Object?> qualifiedResults() => {
  'version': version,
  'devkitpro': {'devkitARM': 'r68-1', 'libctru': '2.7.0-1'},
  'hosts': [for (final host in supportedHosts) hostEntry(host)],
  'features': [feature('files')],
};

final class Fixture {
  final Directory root;
  Fixture._(this.root);

  factory Fixture() {
    final root = testFolder('release-check-test-');
    return Fixture._(root);
  }

  File results(Object? document) =>
      File(p.join(root.path, 'results.json'))
        ..writeAsStringSync(jsonEncode(document));

  /// Writes `dartbrew-<version>-<host>.zip` holding the bytes its
  /// [hostEntry] qualified, or [contents] instead.
  File archive(String host, {String? name, String? contents}) =>
      File(p.join(root.path, name ?? 'dartbrew-$version-$host.zip'))
        ..writeAsStringSync(contents ?? 'qualified $host');

  List<File> allArchives() => [
    for (final host in supportedHosts) archive(host),
  ];
}

Matcher refusedWith(List<Object> problems) => throwsA(
  isA<ReleaseRefused>().having((e) => e.problems, 'problems', problems),
);

Map<String, Object?> withHosts(
  Map<String, Object?> results,
  List<Map<String, Object?>> Function(List<Map<String, Object?>> hosts) edit,
) => {
  ...results,
  'hosts': edit([
    for (final host in results['hosts']! as List<Object?>)
      Map<String, Object?>.of(host! as Map<String, Object?>),
  ]),
};

void main() {
  late Fixture fixture;

  setUp(() => fixture = Fixture());

  Future<List<String>> check(Object? results, List<File> archives) =>
      checkRelease(
        results: fixture.results(results),
        archives: archives,
        version: version,
      );

  test('a release whose archives match passing host records passes', () async {
    final archives = fixture.allArchives();
    expect(await check(qualifiedResults(), archives), [
      for (final host in supportedHosts) 'dartbrew-$version-$host.zip',
    ]);
  });

  test(
    'a partial release reports missing archives and failed host records',
    () async {
      final results = withHosts(
        qualifiedResults(),
        (hosts) => [
          for (final host in hosts)
            {...host, if (host['host'] == 'macos-arm64') 'result': 'fail'},
        ],
      );
      await expectLater(
        check(results, [fixture.archive('linux-x64')]),
        refusedWith([
          'dartbrew-$version-macos-arm64.zip did not pass qualification',
          'missing archive dartbrew-$version-windows-x64.zip',
          'missing archive dartbrew-$version-macos-arm64.zip',
        ]),
      );
    },
  );

  test('duplicate archives and host records are refused', () async {
    final results = withHosts(
      qualifiedResults(),
      (hosts) => [...hosts, hosts.first],
    );
    final archives = fixture.allArchives();
    await expectLater(
      check(results, [...archives, archives.first]),
      refusedWith([
        'duplicate qualification record for host windows-x64',
        'duplicate archive dartbrew-$version-windows-x64.zip',
      ]),
    );
  });

  group('archives are refused', () {
    test('when the results are for another version', () async {
      await expectLater(
        check({
          ...qualifiedResults(),
          'version': '0.0.1',
        }, fixture.allArchives()),
        refusedWith([contains('for 0.0.1, not $version')]),
      );
    });

    test('when the bytes differ, naming the archive', () async {
      final archives = fixture.allArchives();
      fixture.archive('linux-x64', contents: 'rebuilt');
      await expectLater(
        check(qualifiedResults(), archives),
        refusedWith([
          'dartbrew-$version-linux-x64.zip differs from the qualified bytes',
        ]),
      );
    });

    test('when the host failed qualification', () async {
      final results = withHosts(
        qualifiedResults(),
        (hosts) => [
          for (final host in hosts)
            {...host, if (host['host'] == 'linux-x64') 'result': 'fail'},
        ],
      );
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'dartbrew-$version-linux-x64.zip did not pass qualification',
        ]),
      );
    });

    for (final (label, name) in [
      ('an older version', 'dartbrew-0.0.1-linux-x64.zip'),
      ('the pre-dartbrew name', 'ctr-dart-$version-linux-x64.zip'),
      ('an unsupported host', 'dartbrew-$version-macos-x64.zip'),
    ]) {
      test('when named for $label', () async {
        final archive = fixture.archive('linux-x64', name: name);
        await expectLater(
          check(qualifiedResults(), [...fixture.allArchives(), archive]),
          refusedWith(['$name has no qualification record for $version']),
        );
      });
    }

    test('when none are given', () async {
      await expectLater(
        check(qualifiedResults(), []),
        refusedWith([
          'no archives given',
          for (final host in supportedHosts)
            'missing archive dartbrew-$version-$host.zip',
        ]),
      );
    });
  });

  group('host records', () {
    test('missing a supported host are refused, naming the host', () async {
      final results = withHosts(
        qualifiedResults(),
        (hosts) => [
          for (final host in hosts)
            if (host['host'] != 'windows-x64') host,
        ],
      );
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'qualification results have no record for host windows-x64',
          'dartbrew-$version-windows-x64.zip has no qualification record for $version',
        ]),
      );
    });

    test('for macos-x64 are refused as an unsupported host', () async {
      final results = withHosts(
        qualifiedResults(),
        (hosts) => [...hosts, hostEntry('macos-x64')],
      );
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'qualification results record unsupported host macos-x64 '
              '(supported: windows-x64, linux-x64, macos-arm64)',
        ]),
      );
    });

    test('naming an archive other than the host\'s are refused', () async {
      const stale = 'dartbrew-0.0.1-linux-x64.zip';
      final results = withHosts(
        qualifiedResults(),
        (hosts) => [
          for (final host in hosts)
            {...host, if (host['host'] == 'linux-x64') 'sdk_archive': stale},
        ],
      );
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'the linux-x64 record names $stale, '
              'not dartbrew-$version-linux-x64.zip',
        ]),
      );
    });
  });

  group('qualified devkitPro versions', () {
    for (final field in ['devkitARM', 'libctru']) {
      test('missing $field are refused, naming the field', () async {
        final results = {
          ...qualifiedResults(),
          'devkitpro': {'devkitARM': 'r68-1', 'libctru': '2.7.0-1'}
            ..remove(field),
        };
        await expectLater(
          check(results, fixture.allArchives()),
          refusedWith([
            'qualification results have no devkitpro.$field version',
          ]),
        );
      });
    }

    test('missing entirely are refused, naming both fields', () async {
      final results = {...qualifiedResults()}..remove('devkitpro');
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'qualification results have no devkitpro.devkitARM version',
          'qualification results have no devkitpro.libctru version',
        ]),
      );
    });

    test('blank are refused', () async {
      final results = {
        ...qualifiedResults(),
        'devkitpro': {'devkitARM': ' ', 'libctru': '2.7.0-1'},
      };
      await expectLater(
        check(results, fixture.allArchives()),
        refusedWith([
          'qualification results have no devkitpro.devkitARM version',
        ]),
      );
    });
  });

  group('features', () {
    test('passing or not applicable with a reason are accepted', () async {
      final results = {
        ...qualifiedResults(),
        'features': [
          feature('files'),
          feature('runtime loader', {
            'azahar_aot': {
              'result': 'not_applicable',
              'reason': 'Azahar cannot run the runtime .so loader',
            },
          }),
          feature('ffi callbacks', {
            'azahar_aot': {
              'result': 'not_applicable',
              'reason': 'Azahar cannot run Luma3DS executable memory SVCs',
            },
          }),
          feature('jit-only', {
            'azahar_aot': {'result': 'not_applicable', 'reason': azaharNoJit},
          }),
        ],
      };
      expect(await check(results, fixture.allArchives()), hasLength(3));
    });

    final notApplicable = {'result': 'not_applicable'};
    for (final (label, features, problem) in <(String, Object?, String)>[
      (
        'failed console JIT',
        [
          feature('stdio', {'console_jit': 'fail'}),
        ],
        'feature stdio did not pass on console_jit: "fail"',
      ),
      (
        'failed console AOT',
        [
          feature('romfs', {'console_aot': 'fail'}),
        ],
        'feature romfs did not pass on console_aot: "fail"',
      ),
      (
        'missing environment',
        [
          {
            'name': 'exit',
            'covers': 'U7',
            'results': {'console_aot': 'pass', 'console_jit': 'pass'},
          },
        ],
        'feature exit did not pass on azahar_aot: null',
      ),
      (
        'not applicable without reason',
        [
          feature('runtime loader', {'azahar_aot': notApplicable}),
        ],
        'feature runtime loader did not pass on azahar_aot: '
            '{"result":"not_applicable"}',
      ),
      (
        'not applicable with blank reason',
        [
          feature('runtime loader', {
            'azahar_aot': {...notApplicable, 'reason': ' '},
          }),
        ],
        'feature runtime loader did not pass on azahar_aot: '
            '{"result":"not_applicable","reason":" "}',
      ),
      (
        'bare not applicable string',
        [
          feature('runtime loader', {'azahar_aot': 'not_applicable'}),
        ],
        'feature runtime loader did not pass on azahar_aot: "not_applicable"',
      ),
      (
        'second feature fails',
        [
          feature('files'),
          feature('platform', {'console_jit': 'fail'}),
        ],
        'feature platform did not pass on console_jit: "fail"',
      ),
      for (final environment in ['console_aot', 'console_jit', 'azahar_aot'])
        (
          'pending files on $environment',
          [
            feature('files', {
              environment: {...notApplicable, 'reason': 'pending'},
            }),
          ],
          'feature files did not pass on $environment: {"result":"not_applicable","reason":"pending"}',
        ),
      ('no features section', null, 'qualification results have no features'),
      ('empty features section', [], 'qualification results have no features'),
      (
        'non-object feature row',
        ['not-an-object'],
        'qualification feature record must be a JSON object',
      ),
    ]) {
      test('are refused for $label', () async {
        final results = {...qualifiedResults(), 'features': features};
        await expectLater(
          check(results, fixture.allArchives()),
          refusedWith([problem]),
        );
      });
    }

    test(
      'refuses non-list hosts and non-object root without TypeError',
      () async {
        final badRoot = File(p.join(fixture.root.path, 'bad-root.json'))
          ..writeAsStringSync('[]');
        await expectLater(
          checkRelease(
            results: badRoot,
            archives: fixture.allArchives(),
            version: version,
          ),
          refusedWith(['qualification results must be a JSON object']),
        );

        final badHosts = {...qualifiedResults(), 'hosts': 'invalid'};
        await expectLater(
          check(badHosts, fixture.allArchives()),
          throwsA(
            isA<ReleaseRefused>().having(
              (e) => e.problems,
              'problems',
              contains('qualification results hosts must be a list'),
            ),
          ),
        );
      },
    );
  });

  group('versioned device fixtures', () {
    const release = '9.9.9-test';
    late Directory repo;
    late FeatureInventory inventory;
    late List<Map<String, Object?>> rows;

    setUp(() async {
      repo = testFolder('release-repo-test-');
      final names = [
        for (final file in Directory(
          '../../test/expected',
        ).listSync().whereType<File>())
          if (p.extension(file.path) == '.txt')
            p.basenameWithoutExtension(file.path),
        ...projectFixtures,
      ]..sort();
      final contractFile = File(
        p.join(repo.path, 'release', 'qualification', '$release.json'),
      )..parent.createSync(recursive: true);
      contractFile.writeAsStringSync(
        jsonEncode({'version': release, 'features': names}),
      );
      inventory = await FeatureInventory.load(release, repository: repo);
      rows = [for (final id in inventory.features) feature(id)];
    });

    List<String> validate({FeatureInventory? contract}) => releaseProblems(
      {
        ...qualifiedResults(),
        'version': release,
        'hosts': [
          for (final host in supportedHosts)
            hostEntry(host, archive: 'dartbrew-$release-$host.zip'),
        ],
        'features': rows,
      },
      version: release,
      inventory: contract ?? inventory,
      archives: [
        for (final host in supportedHosts)
          (
            name: 'dartbrew-$release-$host.zip',
            sha256: digestOf('qualified $host'),
          ),
      ],
    );

    test('every golden and independent project is required', () {
      expect(inventory.features, {
        for (final file in Directory(
          '../../test/expected',
        ).listSync().whereType<File>())
          if (p.extension(file.path) == '.txt')
            p.basenameWithoutExtension(file.path),
        'created_project_test',
        'dartbrew_test',
        'hooks_sqlite',
        'network_stack',
        'package_entry',
        'snake',
        'standard_input',
      });
      expect(validate(), isEmpty);
    });

    test('all other rows green cannot conceal a missing RomFS row', () {
      rows.removeWhere((row) => row['name'] == 'romfs');
      expect(validate(), ['Missing device fixtures: romfs']);
    });

    test('repeated rows fail even with identical outcomes', () {
      rows.add(feature('romfs'));
      expect(validate(), ['duplicate qualification feature romfs']);
    });

    test('a typo reports both the missing and unexpected feature', () {
      rows.singleWhere((row) => row['name'] == 'romfs')['name'] = 'romsf';
      expect(validate(), [
        'Missing device fixtures: romfs',
        'Unexpected qualification feature romsf',
      ]);
    });

    test('feature IDs are never silently normalized', () {
      rows.add(feature(' romfs'));
      expect(validate(), [contains('Malformed qualification feature ID')]);
    });

    test('a missing mode and an extra mode both fail', () {
      final result =
          rows.singleWhere((row) => row['name'] == 'files')['results']!
              as Map<String, Object?>;
      result.remove('console_jit');
      result['console_ji'] = 'pass';
      expect(validate(), [
        'Unexpected qualification environment console_ji for files',
        'feature files did not pass on console_jit: null',
      ]);
    });

    test('only the runtime loader can be waived on Azahar', () {
      const waiver = {'result': 'not_applicable', 'reason': azaharNoJit};
      rows.removeWhere((row) => row['name'] == 'hooks_sqlite');
      rows.add(feature('hooks_sqlite', {'azahar_aot': waiver}));
      expect(validate(), isEmpty);
      rows.removeWhere((row) => row['name'] == 'romfs');
      rows.add(feature('romfs', {'azahar_aot': waiver}));
      expect(validate(), [
        contains('feature romfs did not pass on azahar_aot'),
      ]);
    });

    test('wrong inventory version is rejected even if all IDs match', () {
      final other = FeatureInventory.parse(
        jsonEncode({
          'version': version,
          'features': inventory.features.toList(),
        }),
        version: version,
      );
      expect(validate(contract: other), [
        'Feature inventory is for $version, not $release',
      ]);
    });

    test('malformed, wrong-version, duplicate and empty contracts fail', () {
      for (final bad in [
        'not JSON',
        '[]',
        '{}',
        jsonEncode({
          'version': version,
          'features': ['files'],
        }),
        jsonEncode({
          'version': release,
          'features': ['files'],
          'path': 'untrusted',
        }),
        for (final list in [
          null,
          'romfs',
          [],
          [''],
          ['a', 'a'],
          ['romfs', 2],
          [' files'],
          ['../files'],
        ])
          jsonEncode({'version': release, 'features': list}),
      ]) {
        expect(
          () => FeatureInventory.parse(bad, version: release),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test(
      'unknown releases and paths cannot fall back to legacy checks',
      () async {
        for (final selected in ['1.2.3-unknown', '../$release']) {
          await expectLater(
            checkRelease(
              results: fixture.results(qualifiedResults()),
              archives: fixture.allArchives(),
              version: selected,
            ),
            throwsA(
              isA<ReleaseRefused>().having((e) => e.problems, 'problems', [
                contains('feature inventory for $selected'),
              ]),
            ),
          );
        }
      },
    );
  });

  test('the version defaults to release/preview.json', () async {
    final preview =
        jsonDecode(File('../../release/preview.json').readAsStringSync())
            as Map<String, Object?>;
    final current = preview['version']! as String;
    final mismatched = {...qualifiedResults(), 'version': '0.0.0-other'};
    await expectLater(
      checkRelease(
        results: fixture.results(mismatched),
        archives: [fixture.archive('linux-x64')],
      ),
      throwsA(
        isA<ReleaseRefused>().having(
          (e) => e.problems,
          'problems',
          contains('qualification results are for 0.0.0-other, not $current'),
        ),
      ),
    );
  });

  test('the committed preview.4 results are refused, naming every problem '
      'except the hashes of the supported hosts', () async {
    const preview4 = '0.1.0-preview.4';
    final committed =
        jsonDecode(
              File(
                '../../docs/qualification/$preview4/results.json',
              ).readAsStringSync(),
            )
            as Map<String, Object?>;
    final results = withHosts(
      committed,
      (hosts) => [
        for (final host in hosts)
          {...host, 'sdk_sha256': digestOf('qualified ${host['host']}')},
      ],
    );
    final archives = [
      for (final host in supportedHosts)
        fixture.archive(host, name: 'dartbrew-$preview4-$host.zip'),
    ];
    await expectLater(
      checkRelease(
        results: fixture.results(results),
        archives: archives,
        version: preview4,
      ),
      refusedWith([
        'qualification results have no devkitpro.devkitARM version',
        'qualification results have no devkitpro.libctru version',
        'qualification results record unsupported host macos-x64 '
            '(supported: windows-x64, linux-x64, macos-arm64)',
        'qualification results have no features',
      ]),
    );
  });

  group('the check_release executable', () {
    final preview =
        jsonDecode(File('../../release/preview.json').readAsStringSync())
            as Map<String, Object?>;
    final current = preview['version']! as String;
    late _StrictReleaseFixture strict;

    setUp(() {
      strict = _StrictReleaseFixture(
        version: current,
        repository: Directory('../..'),
        outputRoot: fixture.root,
      );
    });

    Future<ProcessResult> runWith(List<String> arguments) => Process.run(
      Platform.resolvedExecutable,
      ['run', 'bin/check_release.dart', ...arguments],
    );

    List<File> orderedArchives(List<File> zips) => [
      zips.singleWhere((z) => p.basename(z.path).contains('linux-x64')),
      zips.singleWhere((z) => p.basename(z.path).contains('windows-x64')),
      zips.singleWhere((z) => p.basename(z.path).contains('macos-arm64')),
    ];

    test(
      'passes strict current release without .json.gz dumps and exits 0',
      () async {
        final valid = strict.buildValidStrict();
        final zips = orderedArchives(valid.zips);
        final result = await runWith([
          '--results',
          fixture.results(valid.doc).path,
          for (final zip in zips) zip.path,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(
          result.stdout,
          startsWith(
            'qualified: dartbrew-$current-linux-x64.zip, '
            'dartbrew-$current-windows-x64.zip, '
            'dartbrew-$current-macos-arm64.zip\n'
            'conformance: summary-only compiler checks',
          ),
        );
      },
    );

    test(
      'prints usage for --help and rejects invalid --conformance-dir',
      () async {
        final valid = strict.buildValidStrict();
        final resultsFile = fixture.results(valid.doc);

        final help = await runWith(['--help']);
        expect(help.exitCode, 0);
        expect(help.stdout, contains('--conformance-dir'));

        final empty = await runWith([
          '--results',
          resultsFile.path,
          '--conformance-dir',
          '   ',
        ]);
        expect(empty.exitCode, 64);

        final missing = await runWith([
          '--results',
          resultsFile.path,
          '--conformance-dir',
          p.join(fixture.root.path, 'does-not-exist'),
        ]);
        expect(missing.exitCode, 1);
        expect(missing.stderr, contains('not a directory'));

        final emptyConformance = Directory(
          p.join(fixture.root.path, 'empty-conformance'),
        )..createSync();
        final badCorpus = await runWith([
          '--results',
          resultsFile.path,
          '--conformance-dir',
          emptyConformance.path,
          for (final zip in orderedArchives(valid.zips)) zip.path,
        ]);
        expect(badCorpus.exitCode, 1);
        expect(badCorpus.stderr, contains('refusing to publish:'));
      },
    );

    test('prints each problem and exits 1 when refusing', () async {
      final valid = strict.buildValidStrict();
      final zips = orderedArchives(valid.zips);
      zips.first.writeAsStringSync('rebuilt');
      final doc = Map<String, Object?>.of(valid.doc);
      final updatedFeatures = [
        for (final row in doc['features']! as List<Map<String, Object?>>)
          if (row['name'] == 'files')
            {
              ...row,
              'results': {
                ...(row['results']! as Map<String, Object?>),
                'console_jit': 'fail',
              },
            }
          else
            row,
      ];
      doc['features'] = updatedFeatures;
      final result = await runWith([
        '--results',
        fixture.results(doc).path,
        for (final zip in zips) zip.path,
      ]);
      expect(result.stdout, isEmpty);
      expect(
        result.stderr,
        allOf(
          contains(
            'refusing to publish: dartbrew-$current-linux-x64.zip differs from the qualified bytes',
          ),
          contains(
            'refusing to publish: feature files did not pass on console_jit: "fail"',
          ),
        ),
      );
      expect(result.exitCode, 1);
    });

    test('prints usage and exits 64 without --results', () async {
      final archive = fixture.archive('linux-x64');
      final result = await runWith([archive.path]);
      expect(result.stdout, isEmpty);
      expect(result.stderr, startsWith('Missing --results.'));
      expect(result.stderr, contains('Usage: check_release'));
      expect(result.exitCode, 64);
    });
  });

  group('malformed feature names', () {
    test(
      'rejects missing, blank, non-string, and duplicate feature names',
      () async {
        final passing = {
          for (final env in QualificationEnvironment.values) env.key: 'pass',
        };
        final results = {
          ...qualifiedResults(),
          'features': [
            {'results': passing},
            {'name': '   ', 'results': passing},
            {'name': 42, 'results': passing},
            feature('stdio'),
            feature('stdio'),
          ],
        };
        await expectLater(
          check(results, fixture.allArchives()),
          refusedWith([
            'qualification feature record must have a non-empty string name',
            'qualification feature record must have a non-empty string name',
            'qualification feature record must have a non-empty string name',
            'duplicate qualification feature stdio',
          ]),
        );
      },
    );
  });

  group('public API inventory pin check', () {
    test(
      'refuses release when inventory pin differs from versions.json',
      () async {
        final inventory = PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0-315.3.beta',
            'dart_revision': 'aaa',
            'libraries': [
              {
                'library': 'dart:core',
                'status': 'supported',
                'failure_mode': 'none',
                'notes': 'Core.',
              },
            ],
          }),
        );
        const pins = Pins(
          container: ContainerPin(
            digest: 'sha256:0',
            devkitArm: 'r68-1',
            libctru: '2.7.0-1',
            gcc: '16.1.0',
          ),
          dartVersion: '3.15.0',
          dartRevision: 'bbb',
        );
        await expectLater(
          checkRelease(
            results: fixture.results(qualifiedResults()),
            archives: fixture.allArchives(),
            version: version,
            apiInventoryCheck: (inventory: inventory, pins: pins),
          ),
          refusedWith([contains('dart_version'), contains('dart_revision')]),
        );
      },
    );
  });

  group('strict recalibrated compatibility gate', () {
    const strictVersion = '9.9.9-test';
    late Directory repo;
    late _StrictReleaseFixture strict;

    setUp(() {
      repo = testFolder('strict-release-repo-');
      void copyInto(String relative) {
        final target = File(p.join(repo.path, relative))
          ..parent.createSync(recursive: true);
        File(p.join('../..', relative)).copySync(target.path);
      }

      copyInto('toolchain/versions.json');
      copyInto('test/conformance/public_api_inventory.json');
      copyInto('test/conformance/ctr.status');
      final featureNames = <String>[];
      for (final file in Directory(
        '../../test/expected',
      ).listSync().whereType<File>()) {
        if (p.extension(file.path) != '.txt') continue;
        final name = p.basenameWithoutExtension(file.path);
        copyInto('test/expected/$name.txt');
        featureNames.add(name);
      }
      featureNames
        ..addAll(projectFixtures)
        ..sort();
      File(p.join(repo.path, 'release', 'qualification', '$strictVersion.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({'version': strictVersion, 'features': featureNames}),
        );
      strict = _StrictReleaseFixture(
        version: strictVersion,
        repository: repo,
        outputRoot: fixture.root,
      );
    });

    test('passes full recalibrated gate without .json.gz dumps', () async {
      final valid = strict.buildValidStrict(
        includeRootDirectory: true,
        negativeOverride: {
          'mode': 'aot',
          'inventory_sha256': pinnedSuiteDigests[ConformanceMode.aot],
          'kernel_sha256': _StrictReleaseFixture.kernelDigest,
          'platform_sha256': _StrictReleaseFixture.platformDigest,
          'report_sha256': _StrictReleaseFixture.reportDigest,
          'matched': 10245,
          'excluded': 296,
          'mismatches': 271,
          'total': 10812,
        },
      );
      expect(
        await checkRelease(
          results: fixture.results(valid.doc),
          archives: valid.zips,
          version: strictVersion,
          repository: repo,
        ),
        [
          for (final host in supportedHosts)
            'dartbrew-$strictVersion-$host.zip',
        ],
      );
    });

    test('refuses missing FeatureInventory for non-legacy versions', () async {
      final valid = strict.buildValidStrict();
      await expectLater(
        checkRelease(
          results: fixture.results(valid.doc),
          archives: valid.zips,
          version: '9.9.9-missing',
          repository: repo,
        ),
        refusedWith([contains('Unreadable feature inventory')]),
      );
    });

    test(
      'refuses cross-host runtime, plan, snapshot, devkitPro, and ZIP defects',
      () async {
        const winRuntime = 'Different runtime in the windows-x64 SDK';
        const unsafePath = 'Unsafe ZIP entry path in';
        const dupPath = 'Duplicate or colliding ZIP entry path in';
        const invalidType = 'Invalid ZIP entry type in';
        const unicodeField = 'Unsupported Unicode Path extra field in';
        for (final scenario in [
          (
            'platform',
            () => strict.buildValidStrict(winPlatform: 'f' * 64),
            winRuntime,
          ),
          (
            'compilePlan',
            () => strict.buildValidStrict(winPlan: 'f' * 64),
            winRuntime,
          ),
          (
            'snapshot',
            () => strict.buildValidStrict(winSnap: 'f' * 64),
            winRuntime,
          ),
          (
            'devkitPro',
            () => strict.buildValidStrict(winDevkit: 'r67-1'),
            winRuntime,
          ),
          (
            'aotCompat',
            () => strict.buildValidStrict(winAotCompat: 'other-aot'),
            winRuntime,
          ),
          (
            'jitCompat',
            () => strict.buildValidStrict(winJitCompat: 'other-jit'),
            winRuntime,
          ),
          (
            'duplicate',
            () => strict.buildValidStrict(duplicateManifest: true),
            dupPath,
          ),
          (
            'symlink',
            () => strict.buildValidStrict(symlinkManifest: true),
            invalidType,
          ),
          (
            'nonCanonical',
            () => strict.buildValidStrict(nonCanonicalManifest: true),
            unsafePath,
          ),
          (
            'caseCollision',
            () => strict.buildValidStrict(caseCollisionManifest: true),
            dupPath,
          ),
          (
            'unicodeExtra',
            () => strict.buildValidStrict(unicodePathExtraField: true),
            unicodeField,
          ),
          (
            'manifestDirSymlink',
            () => strict.buildValidStrict(manifestDirSymlink: true),
            invalidType,
          ),
          (
            'manifestReparsePoint',
            () => strict.buildValidStrict(manifestReparsePoint: true),
            invalidType,
          ),
          (
            'aliasDirIndexAlloc',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64::\$INDEX_ALLOCATION/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDirI30',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64:\$I30:\$INDEX_ALLOCATION/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDriveAfterSlash',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  '/C:/dartbrew-$strictVersion-linux-x64/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasLongPrefix',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  '${'a:/' * 15000}dartbrew-$strictVersion-linux-x64/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasExtendedDrive',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  r'\\?\C:\dartbrew-'
                  '$strictVersion-linux-x64\\sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasLeadingDotDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  '../dartbrew-$strictVersion-linux-x64/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasLeadingNestedDotDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'a/../../dartbrew-$strictVersion-linux-x64/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasAdsDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/sdk.json::\$DATA/.',
            ),
            unsafePath,
          ),
          (
            'aliasDotDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/foo/../sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDotDotRoot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'other/../dartbrew-$strictVersion-linux-x64/sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDoubleDotDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/a/b/../../sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDotDotSpace',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/foo/.. /sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasDirDot',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64./sdk.json',
            ),
            unsafePath,
          ),
          (
            'aliasTrailingSpace',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/sdk.json/ ',
            ),
            unsafePath,
          ),
          (
            'aliasNulByte',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/sdk.json\x00x',
            ),
            unsafePath,
          ),
          (
            'aliasAds',
            () => strict.buildValidStrict(
              aliasedManifestEntry:
                  'dartbrew-$strictVersion-linux-x64/sdk.json::\$DATA',
            ),
            unsafePath,
          ),
          (
            'nativeFile',
            () => strict.buildValidStrict(customNativeFile: true),
            winRuntime,
          ),
          (
            'channelFile',
            () => strict.buildValidStrict(customChannelFile: true),
            winRuntime,
          ),
          (
            'emptyNativeSrc',
            () => strict.buildValidStrict(omitNativeSrcFiles: true),
            'Missing native_src files in linux-x64 SDK',
          ),
          (
            'nativeSrc',
            () => strict.buildValidStrict(nativeSrcOverride: 'other_src'),
            winRuntime,
          ),
          (
            'linkTemplate',
            () => strict.buildValidStrict(linkTemplateOverride: ['other']),
            winRuntime,
          ),
        ]) {
          final built = scenario.$2();
          await expectLater(
            checkRelease(
              results: fixture.results(built.doc),
              archives: built.zips,
              version: strictVersion,
              repository: repo,
            ),
            throwsA(
              isA<ReleaseRefused>().having(
                (e) => e.problems.join('\n'),
                'problems',
                contains(scenario.$3),
              ),
            ),
            reason: scenario.$1,
          );
        }
      },
    );

    test(
      'refuses zip-bomb, encrypted, unsupported-method, tampered local header, and manifest identity mismatches',
      () async {
        final cases =
            <
              (
                String,
                ({Map<String, Object?> doc, List<File> zips}) Function(),
                String,
              )
            >[
              (
                'zipBomb',
                () => strict.buildValidStrict(zipBombManifest: true),
                'larger than the $defaultMaxTextFileBytes bytes allowed',
              ),
              (
                'cdEncrypted',
                () => strict.buildValidStrict(cdFlagsOverride: 0x0001),
                'Invalid SDK manifest entry in',
              ),
              (
                'cdStrongEncrypted',
                () => strict.buildValidStrict(cdFlagsOverride: 0x0040),
                'Invalid SDK manifest entry in',
              ),
              (
                'cdMaskedHeader',
                () => strict.buildValidStrict(cdFlagsOverride: 0x2000),
                'Invalid SDK manifest entry in',
              ),
              (
                'cdUnsupportedMethod',
                () => strict.buildValidStrict(cdMethodOverride: 12),
                'Invalid SDK manifest entry in',
              ),
              (
                'localUnicodeExtra',
                () => strict.buildValidStrict(localUnicodePathExtraField: true),
                'Invalid SDK manifest in',
              ),
              (
                'localMethodMismatch',
                () => strict.buildValidStrict(localMethodOverride: 0),
                'Invalid SDK manifest in',
              ),
              (
                'localFlagsMismatch',
                () => strict.buildValidStrict(localFlagsOverride: 0x0001),
                'Invalid SDK manifest in',
              ),
              (
                'localHeaderOffsetOutOfBounds',
                () =>
                    strict.buildValidStrict(localHeaderOffsetOverride: 999999),
                'Invalid local ZIP header in',
              ),
              (
                'manifestDigestMismatch',
                () => strict.buildValidStrict(manifestDigestMismatch: true),
                'Unqualified SDK manifest in',
              ),
              (
                'manifestHostMismatch',
                () => strict.buildValidStrict(winManifestHost: 'linux-x64'),
                'Unqualified SDK manifest in',
              ),
              (
                'manifestVersionMismatch',
                () =>
                    strict.buildValidStrict(winManifestVersion: '0.0.0-wrong'),
                'Unqualified SDK manifest in',
              ),
            ];
        for (final (label, build, expectedProblem) in cases) {
          final built = build();
          await expectLater(
            checkRelease(
              results: fixture.results(built.doc),
              archives: built.zips,
              version: strictVersion,
              repository: repo,
            ),
            throwsA(
              isA<ReleaseRefused>().having(
                (e) => e.problems.join('\n'),
                'problems',
                contains(expectedProblem),
              ),
            ),
            reason: label,
          );
        }
      },
    );

    test(
      'refuses hooks_sqlite marked pass on azahar_aot and rejects tampered conformance corpus',
      () async {
        final valid = strict.buildValidStrict();
        final badFeatures = [
          for (final row
              in (valid.doc['features']! as List<Map<String, Object?>>))
            if (row['name'] == 'hooks_sqlite')
              feature('hooks_sqlite', {'azahar_aot': 'pass'})
            else
              row,
        ];
        final badDoc = {...valid.doc, 'features': badFeatures};
        final inventory = await FeatureInventory.load(
          strictVersion,
          repository: repo,
        );
        final pins = Pins.parse(
          await readBoundedTextFile(await pinTable(repository: repo)),
        );
        final problems = await compatibilityProblems(
          results: badDoc,
          features: inventory.features,
          repository: repo,
          archives: const [],
          pins: pins,
          apiText: strict.apiText,
          statusText: strict.statusText,
        );
        expect(
          problems,
          contains('Azahar cannot qualify the Luma3DS runtime loader'),
        );

        final conformance = Directory(
          p.join(fixture.root.path, 'conformance-bad'),
        )..createSync();
        File(
          p.join(conformance.path, 'corpus-aot.json.gz'),
        ).writeAsBytesSync(gzip.encode(utf8.encode('{"tampered":true}')));
        await expectLater(
          checkRelease(
            results: fixture.results(valid.doc),
            archives: valid.zips,
            version: strictVersion,
            repository: repo,
            conformanceDirectory: conformance,
          ),
          refusedWith([contains('Unexpected aot upstream inventory digest')]),
        );
      },
    );

    test(
      'detects IL/negative summary mismatches and cross-report seenRunIds replay',
      () {
        final ilReport = <String, Object?>{
          'schema': 1,
          'mode': 'aot',
          'inventorySha256': pinnedSuiteDigests[ConformanceMode.aot],
          'kernelSha256': _StrictReleaseFixture.kernelDigest,
          'snapshotSha256': _StrictReleaseFixture.snapshotDigest,
          'platformSha256': _StrictReleaseFixture.platformDigest,
          'results': [
            {
              'id': 'vm/dart/il_a',
              'outcome': 'pass',
              'matches': 1,
              'graphSha256': 'a' * 64,
            },
          ],
        };
        final ilSummary = summarizeIlReport(
          ilReport,
          reportSha256: _StrictReleaseFixture.reportDigest,
        );
        expect(ilSummary['passed'], 1);
        expect(ilSummary['total'], 1);

        final negReport = <String, Object?>{
          'schema': 1,
          'mode': 'jit',
          'inventorySha256': pinnedSuiteDigests[ConformanceMode.jit],
          'kernelSha256': _StrictReleaseFixture.kernelDigest,
          'platformSha256': _StrictReleaseFixture.platformDigest,
          'results': [
            {
              'id': 'language/neg_a',
              'outcome': 'compile-error',
              'exitCode': 254,
            },
            {'id': 'language/neg_b', 'outcome': 'mismatch', 'exitCode': 255},
          ],
        };
        final negSummary = summarizeNegativeReport(
          negReport,
          reportSha256: _StrictReleaseFixture.reportDigest,
        );
        expect(negSummary['matched'], 1);
        expect(negSummary['mismatches'], 1);
        expect(negSummary['total'], 2);
        expect(
          negativeReportProblems(
            cases: [
              UpstreamCase({
                'id': 'language/neg_a',
                'suite': 'language',
                'path': 'tests/language/neg_a.dart',
                'kind': 'compileError',
              }),
              UpstreamCase({
                'id': 'language/neg_b',
                'suite': 'language',
                'path': 'tests/language/neg_b.dart',
                'kind': 'compileError',
              }),
            ],
            mode: ConformanceMode.jit,
            report: negReport,
            kernelSha256: _StrictReleaseFixture.kernelDigest,
            platformSha256: _StrictReleaseFixture.platformDigest,
            allowMismatches: false,
          ),
          contains(contains('language/neg_b')),
        );

        final sharedRunIds = <String>{};
        final valid = strict.buildValidStrict();
        final compat = valid.doc['compatibility']! as Map<String, Object?>;
        final linuxManifestSha =
            (valid.doc['hosts']! as List<Map<String, Object?>>).singleWhere(
                  (h) => h['host'] == 'linux-x64',
                )['sdk_manifest_sha256']!
                as String;
        expect(
          deviceEvidenceProblems(
            compat,
            {linuxManifestSha},
            goldens: strict.goldens,
            seenRunIds: sharedRunIds,
          ),
          isEmpty,
        );
        final replayedRunId = sharedRunIds.first;
        final cases = [
          for (final suite in requiredSuites)
            UpstreamCase({
              'id': '$suite/example_test',
              'suite': suite,
              'kind': 'pass',
              'path': 'tests/$suite/example_test.dart',
              'expected': ['Pass'],
            }),
        ];
        final runtimeReport = <String, Object?>{
          'schema': 1,
          'mode': 'aot',
          'environment': 'hardware',
          'inventorySha256': pinnedSuiteDigests[ConformanceMode.aot],
          'suites': requiredSuites.toList(),
          'shard': {'index': 1, 'count': 1},
          'summary': {
            'discovered': cases.length,
            'runnable': cases.length,
            'executed': cases.length,
            'passed': cases.length,
            'expected_failures': 0,
            'unexpected_failures': 0,
            'skipped': 0,
            'stale_rules': 0,
          },
          'stale_rules': <Object?>[],
          'outcomes': [
            for (final test in cases)
              {
                'id': test.id,
                'suite': test.suite,
                'actual': 'pass',
                'disposition': 'runnable',
                'expected': ['Pass'],
                'matched': true,
                'batch': {
                  'run_id': replayedRunId,
                  'artifact_sha256': 'b' * 64,
                  'sdk_manifest_sha256': linuxManifestSha,
                  'count': cases.length,
                },
              },
          ],
        };
        expect(
          runtimeProblems(
            cases: cases,
            status: StatusFile.parse(''),
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.hardware,
            report: runtimeReport,
            sdkManifestDigests: {linuxManifestSha},
            seenRunIds: sharedRunIds,
          ),
          contains(contains('Reused run_id $replayedRunId')),
        );
      },
    );

    test(
      'refuses missing/bad inline libraries and short IL or bad negative counts',
      () async {
        final badLib = strict.buildValidStrict(
          librariesOverride: {'schema': 1},
        );
        await expectLater(
          checkRelease(
            results: fixture.results(badLib.doc),
            archives: badLib.zips,
            version: strictVersion,
            repository: repo,
          ),
          throwsA(
            isA<ReleaseRefused>().having(
              (e) => e.problems,
              'problems',
              contains(contains('Library probes')),
            ),
          ),
        );

        final shortIl = strict.buildValidStrict(
          ilOverride: {
            'mode': 'aot',
            'inventory_sha256': pinnedSuiteDigests[ConformanceMode.aot],
            'kernel_sha256': _StrictReleaseFixture.kernelDigest,
            'snapshot_sha256': _StrictReleaseFixture.snapshotDigest,
            'platform_sha256': _StrictReleaseFixture.platformDigest,
            'report_sha256': _StrictReleaseFixture.reportDigest,
            'passed': pinnedIlCaseCount - 1,
            'total': pinnedIlCaseCount,
          },
        );
        await expectLater(
          checkRelease(
            results: fixture.results(shortIl.doc),
            archives: shortIl.zips,
            version: strictVersion,
            repository: repo,
          ),
          refusedWith([contains('compiler_checks.il_aot')]),
        );

        final overflowNeg = strict.buildValidStrict(
          negativeOverride: {
            'mode': 'aot',
            'inventory_sha256': pinnedSuiteDigests[ConformanceMode.aot],
            'kernel_sha256': _StrictReleaseFixture.kernelDigest,
            'platform_sha256': _StrictReleaseFixture.platformDigest,
            'report_sha256': _StrictReleaseFixture.reportDigest,
            'matched': 9223372036854775807,
            'excluded': 9223372036854775807,
            'mismatches': 3,
            'total': 1,
          },
        );
        await expectLater(
          checkRelease(
            results: fixture.results(overflowNeg.doc),
            archives: overflowNeg.zips,
            version: strictVersion,
            repository: repo,
          ),
          refusedWith([contains('compiler_checks.negative_aot')]),
        );

        final badNeg = strict.buildValidStrict(
          negativeOverride: {
            'mode': 'aot',
            'inventory_sha256': pinnedSuiteDigests[ConformanceMode.aot],
            'kernel_sha256': _StrictReleaseFixture.kernelDigest,
            'platform_sha256': _StrictReleaseFixture.platformDigest,
            'report_sha256': _StrictReleaseFixture.reportDigest,
            'matched': 10,
            'excluded': 1,
            'mismatches': 1,
            'total': 99,
          },
        );
        await expectLater(
          checkRelease(
            results: fixture.results(badNeg.doc),
            archives: badNeg.zips,
            version: strictVersion,
            repository: repo,
          ),
          refusedWith([contains('compiler_checks.negative_aot')]),
        );
      },
    );

    test('refuses symlinked conformanceDir reports', () async {
      final valid = strict.buildValidStrict();
      final conformance = Directory(p.join(fixture.root.path, 'conformance'))
        ..createSync();
      final outside = File(p.join(fixture.root.path, 'outside.gz'))
        ..writeAsBytesSync(gzip.encode(utf8.encode('{}')));
      try {
        Link(
          p.join(conformance.path, 'corpus-aot.json.gz'),
        ).createSync(outside.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        markTestSkipped('Host does not permit creating symbolic links.');
        return;
      }
      await expectLater(
        checkRelease(
          results: fixture.results(valid.doc),
          archives: valid.zips,
          version: strictVersion,
          repository: repo,
          conformanceDirectory: conformance,
        ),
        refusedWith([contains('Expected regular evidence file')]),
      );
    });

    test('refuses symlinked archive files', () async {
      final valid = strict.buildValidStrict();
      final linkPath = p.join(
        fixture.root.path,
        'linked-${p.basename(valid.zips.first.path)}',
      );
      try {
        Link(linkPath).createSync(valid.zips.first.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        markTestSkipped('Host does not permit creating symbolic links.');
        return;
      }
      await expectLater(
        checkRelease(
          results: fixture.results(valid.doc),
          archives: [File(linkPath), ...valid.zips.skip(1)],
          version: strictVersion,
          repository: repo,
        ),
        refusedWith([contains('expected a regular archive file')]),
      );
    });

    test('refuses reused run_id via shared seenRunIds set', () {
      final seen = <String>{'00000000000000000000000000000001'};
      final valid = strict.buildValidStrict();
      final compat = valid.doc['compatibility']! as Map<String, Object?>;
      expect(
        deviceEvidenceProblems(
          compat,
          {
            (valid.doc['hosts']! as List<Map<String, Object?>>).singleWhere(
                  (h) => h['host'] == 'linux-x64',
                )['sdk_manifest_sha256']!
                as String,
          },
          goldens: strict.goldens,
          seenRunIds: seen,
        ),
        isNotEmpty,
      );
    });
  });

  for (final qualifiedVersion in const ['0.1.0-preview.6', '0.1.0-preview.7']) {
    test(
      'checked-in $qualifiedVersion qualification record matches repo contracts',
      () async {
        final repo = Directory(await repositoryRoot());
        final qualificationDir = Directory(
          p.join(repo.path, 'docs', 'qualification', qualifiedVersion),
        );
        final doc =
            jsonDecode(
                  await readBoundedTextFile(
                    File(p.join(qualificationDir.path, 'results.json')),
                  ),
                )
                as JsonObject;
        final hosts = (doc['hosts']! as List<Object?>).cast<JsonObject>();
        for (final host in hosts) {
          final file = File(
            p.join(qualificationDir.path, host['verification']! as String),
          );
          expect(sha256RegularFileSync(file), host['verification_sha256']);
        }
        final runtime = doc['runtime_component']! as JsonObject;
        final proof = File(
          p.join(qualificationDir.path, runtime['proof']! as String),
        );
        final runtimeDigests = runtime['sha256']! as JsonObject;
        expect(sha256RegularFileSync(proof), runtimeDigests['probe.json']);

        // Live contracts (ctr.status, public API inventory, toolchain pins, and
        // pinned suite digests) only match the currently targeted preview version.
        final preview =
            jsonDecode(
                  await readBoundedTextFile(
                    File(p.join(repo.path, 'release', 'preview.json')),
                  ),
                )
                as JsonObject;
        if (preview['version'] != qualifiedVersion) return;

        final inventory = await FeatureInventory.load(
          qualifiedVersion,
          repository: repo,
        );
        final pins = Pins.parse(
          await readBoundedTextFile(await pinTable(repository: repo)),
        );
        final apiText = await readBoundedTextFile(
          await publicApiInventoryFile(repository: repo),
        );
        final statusText = await readBoundedTextFile(
          File(p.join(repo.path, 'test', 'conformance', 'ctr.status')),
        );
        expect(
          releaseProblems(
            doc,
            version: qualifiedVersion,
            inventory: inventory,
            archives: [
              for (final host in hosts)
                (
                  name: host['sdk_archive']! as String,
                  sha256: host['sdk_sha256']! as String,
                ),
            ],
            apiInventoryCheck: (
              inventory: PublicApiInventory.parse(apiText),
              pins: pins,
            ),
          ),
          isEmpty,
        );
        expect(
          await compatibilityProblems(
            results: doc,
            features: inventory.features,
            repository: repo,
            archives: const [],
            pins: pins,
            apiText: apiText,
            statusText: statusText,
          ),
          isEmpty,
        );
        final compat = doc['compatibility']! as JsonObject;
        final checks = compat['compiler_checks']! as JsonObject;
        final il = checks['il_aot']! as JsonObject;
        final negAot = checks['negative_aot']! as JsonObject;
        final negJit = checks['negative_jit']! as JsonObject;
        expect(
          libraryProblems(
            inventory: apiText,
            report: compat['libraries']! as JsonObject,
            kernelSha256: il['kernel_sha256']! as String,
            platformSha256: il['platform_sha256']! as String,
          ),
          isEmpty,
        );
        expect(il['inventory_sha256'], pinnedSuiteDigests[ConformanceMode.aot]);
        expect(il['passed'], pinnedIlCaseCount);
        expect(il['total'], pinnedIlCaseCount);
        expect(
          negAot['inventory_sha256'],
          pinnedSuiteDigests[ConformanceMode.aot],
        );
        expect(
          negJit['inventory_sha256'],
          pinnedSuiteDigests[ConformanceMode.jit],
        );
      },
    );
  }
}

final class _StrictReleaseFixture {
  static final String sdkHead = '1' * 40;
  static final String platformDigest = '2' * 64;
  static final String planDigest = '3' * 64;
  static final String kernelDigest = '4' * 64;
  static final String snapshotDigest = '5' * 64;
  static final String dartToolDigest = '6' * 64;
  static final String reportDigest = '7' * 64;
  static final String compileDigest = '8' * 64;

  final String version;
  final Directory repository;
  final Directory outputRoot;
  final String apiText;
  final String statusText;
  final Map<String, List<String>> goldens;
  final List<String> featureNames;

  _StrictReleaseFixture._({
    required this.version,
    required this.repository,
    required this.outputRoot,
    required this.apiText,
    required this.statusText,
    required this.goldens,
    required this.featureNames,
  });

  factory _StrictReleaseFixture({
    required String version,
    required Directory repository,
    required Directory outputRoot,
  }) {
    final goldens = <String, List<String>>{};
    final expectedDir = Directory(p.join(repository.path, 'test', 'expected'));
    for (final file in expectedDir.listSync().whereType<File>()) {
      if (p.extension(file.path) != '.txt') continue;
      final name = p.basenameWithoutExtension(file.path);
      goldens[name] = const LineSplitter().convert(file.readAsStringSync());
    }
    final featureNames = [...goldens.keys, ...projectFixtures]..sort();
    final apiText = File(
      p.join(
        repository.path,
        'test',
        'conformance',
        'public_api_inventory.json',
      ),
    ).readAsStringSync();
    final statusText = File(
      p.join(repository.path, 'test', 'conformance', 'ctr.status'),
    ).readAsStringSync();
    return _StrictReleaseFixture._(
      version: version,
      repository: repository,
      outputRoot: outputRoot,
      apiText: apiText,
      statusText: statusText,
      goldens: goldens,
      featureNames: featureNames,
    );
  }

  ({File file, String archiveSha, String manifestSha}) writeSdkZip(
    String host, {
    String? platform,
    String? compilePlan,
    String? snapshotHash,
    String? manifestHost,
    String? manifestVersion,
    String? aotCompat,
    String? jitCompat,
    String devkitArm = 'r68-1',
    String libctru = '2.7.0-1',
    bool duplicateManifest = false,
    bool symlinkManifest = false,
    bool nonCanonicalManifest = false,
    bool caseCollisionManifest = false,
    bool unicodePathExtraField = false,
    bool localUnicodePathExtraField = false,
    bool manifestDirSymlink = false,
    bool manifestReparsePoint = false,
    bool includeRootDirectory = false,
    bool zipBombManifest = false,
    int? cdFlagsOverride,
    int? localFlagsOverride,
    int? cdMethodOverride,
    int? localMethodOverride,
    int? localHeaderOffsetOverride,
    String? aliasedManifestEntry,
    bool customNativeFile = false,
    bool customChannelFile = false,
    bool omitNativeSrcFiles = false,
    String? nativeSrcOverride,
    List<String>? linkTemplateOverride,
  }) {
    final manifestMap = {
      'version': manifestVersion ?? version,
      if (zipBombManifest) 'padding': 'a' * (defaultMaxTextFileBytes + 1024),
      ...SdkManifest(
        host: manifestHost ?? host,
        tools: const {
          SdkTool.kernel: 'kernel',
          SdkTool.snapshot: 'snapshot',
          SdkTool.dart: 'dart',
        },
        runtime: SdkRuntime(
          sdkHead: sdkHead,
          platform: 'platform.dill',
          aot: RuntimeMode(compatibility: aotCompat ?? 'aot-compat'),
          jit: RuntimeMode(compatibility: jitCompat ?? 'jit-compat'),
          snapshotHash: snapshotHash ?? 'snap-hash',
          compilePlan: 'compile_plan.json',
          nativeSrc: nativeSrcOverride ?? 'native_src',
          linkTemplate: linkTemplateOverride ?? const ['link'],
          devkitPro: DevkitProVersions(devkitARM: devkitArm, libctru: libctru),
        ),
        files: {
          'platform.dill': platform ?? platformDigest,
          'compile_plan.json': compilePlan ?? planDigest,
          'kernel': kernelDigest,
          'snapshot': snapshotDigest,
          'dart': dartToolDigest,
          if (!omitNativeSrcFiles)
            'native_src/main.cc': customNativeFile ? 'f' * 64 : '9' * 64,
          'hook-sources/a.c': '0' * 64,
          'packages/dartbrew_channels/hook/build.dart': customChannelFile
              ? 'e' * 64
              : '8' * 64,
        },
      ).toJson(),
    };
    final manifestBytes = utf8.encode(jsonEncode(manifestMap));
    final zipPath = 'dartbrew-$version-$host/sdk.json';
    final archive = Archive();
    if (includeRootDirectory) {
      archive.addFile(ArchiveFile.directory('dartbrew-$version-$host/'));
    }
    final entryPath = nonCanonicalManifest ? 'foo/../$zipPath' : zipPath;
    final entry = ArchiveFile.bytes(entryPath, manifestBytes);
    if (symlinkManifest) entry.symbolicLink = 'target';
    archive.addFile(entry);
    if (caseCollisionManifest) {
      archive.addFile(
        ArchiveFile.bytes('dartbrew-$version-$host/SDK.JSON', manifestBytes),
      );
    }
    if (aliasedManifestEntry != null) {
      archive.addFile(ArchiveFile.bytes(aliasedManifestEntry, manifestBytes));
    }
    if (manifestDirSymlink) {
      archive.addFile(
        ArchiveFile.bytes('dartbrew-$version-$host', const [])
          ..symbolicLink = 'evil',
      );
    }
    var zipBytes = ZipEncoder().encode(archive);
    if (duplicateManifest) {
      zipBytes = _duplicateZipEntryInCentralDirectory(zipBytes);
    }
    if (unicodePathExtraField) {
      zipBytes = _addUnicodePathExtraFieldToCentralDirectory(zipBytes);
    }
    if (localUnicodePathExtraField) {
      zipBytes = _addUnicodePathExtraFieldToLocalHeader(zipBytes);
    }
    if (manifestReparsePoint) {
      zipBytes = _setCentralDirectoryReparsePoint(zipBytes);
    }
    if (zipBombManifest) {
      zipBytes = _forgeZipUncompressedSize(zipBytes, defaultMaxTextFileBytes);
    }
    if (cdFlagsOverride != null ||
        cdMethodOverride != null ||
        localHeaderOffsetOverride != null) {
      zipBytes = _patchCentralDirectoryHeader(
        zipBytes,
        flags: cdFlagsOverride,
        method: cdMethodOverride,
        localHeaderOffset: localHeaderOffsetOverride,
      );
    }
    if (localFlagsOverride != null || localMethodOverride != null) {
      zipBytes = _patchLocalHeader(
        zipBytes,
        flags: localFlagsOverride,
        method: localMethodOverride,
      );
    }
    final file = File(p.join(outputRoot.path, 'dartbrew-$version-$host.zip'))
      ..writeAsBytesSync(zipBytes);
    return (
      file: file,
      archiveSha: sha256.convert(zipBytes).toString(),
      manifestSha: sha256.convert(manifestBytes).toString(),
    );
  }

  Map<String, Object?> buildLibrariesReport() {
    final api = PublicApiInventory.parse(apiText);
    final imports = {
      for (final entry in api.libraries)
        entry.library: entry.failureMode == LibraryFailureMode.importTime
            ? 'rejected'
            : 'accepted',
    };
    return {
      'schema': 1,
      'apiSha256': normalizedTextDigest(apiText),
      'kernelSha256': kernelDigest,
      'platformSha256': platformDigest,
      for (final mode in ['aot', 'jit'])
        mode: {'declarations': 'pass', 'imports': imports},
    };
  }

  Map<String, Object?> buildDeviceEvidence(
    QualificationEnvironment environment,
    String sdkManifestSha,
    int Function() nextId,
  ) {
    final hardware = environment != QualificationEnvironment.azaharAot;
    final jit = environment == QualificationEnvironment.consoleJit;
    Map<String, Object?> receipt(
      String name, {
      int? passed,
      bool missing = false,
      List<String>? lines,
      String? artifact,
    }) {
      final id = nextId().toRadixString(16).padLeft(32, '0');
      return {
        'mode': jit ? 'jit' : 'aot',
        'environment': hardware ? 'hardware' : 'azahar',
        'schema': 2,
        'fixture': passed == null ? name : '$name-test',
        'sdk_manifest_sha256': sdkManifestSha,
        'run_id': id,
        'build_id': id * 2,
        'artifact_sha256': artifact ?? id * 2,
        'outcome': name == 'exit_code' ? 'fail' : 'pass',
        'cleanup': 'pass',
        'command_exit': name == 'exit_code' ? 3 : (missing ? 1 : 0),
        if (name == 'exit_code') 'exit_code': 3,
        if (name == 'platform') 'stderr': ['stderr line'],
        if (passed != null) ...{
          'test_exit_code': missing ? 1 : 0,
          'tests_passed': passed,
          'tests_failed': missing ? 1 : 0,
          'tests_skipped': 0,
          if (missing)
            'errors': ['PathNotFoundException: missing-qualification-file.txt'],
        },
        'stdout': ?lines,
      };
    }

    return {
      'environment': environment.key,
      'sdk_manifest_sha256': sdkManifestSha,
      'fixtures': <String, Object?>{
        for (final entry in goldens.entries)
          entry.key: {
            'result': 'pass',
            'runs': {
              'program': receipt(
                entry.key,
                lines: goldenOutput(entry.key, entry.value, console: hardware),
              ),
            },
          },
        'standard_input': {
          'result': 'pass',
          'runs': {
            'program': receipt('standard_input', lines: terminalOutput),
            'test': receipt('standard_input', passed: 1),
          },
        },
        'dartbrew_test': {
          'result': 'pass',
          'runs': {'test': receipt('dartbrew_test', passed: 2)},
        },
        'created_project_test': {
          'result': 'pass',
          'runs': {
            'template': receipt('created_project_test', passed: 3),
            'missing_file': receipt(
              'created_project_test',
              passed: 0,
              missing: true,
            ),
          },
        },
        'package_entry': {
          'result': 'pass',
          'runs': {
            'compile_sha256': compileDigest,
            for (final args in argumentVariants.entries)
              args.key: receipt(
                'package_entry',
                artifact: compileDigest,
                lines: packageOutput(args.value),
              ),
            'test': receipt('package_entry', passed: 2),
          },
        },
        'network_stack': {
          'result': 'pass',
          'runs': {'network': receipt('network_stack', lines: networkOutput)},
        },
        'snake': {
          'result': 'pass',
          'runs': {
            'test': {
              ...receipt('snake', passed: 2),
              'test_path': snakeTestPath,
              'entry_point': snakeEntryPoint(console: hardware),
              'test_source_sha256': snakeIoSha256,
            },
          },
        },
        if (hardware) ...{
          'hooks_sqlite': {
            'result': 'pass',
            'runs': {'sqlite': receipt('hooks_sqlite', lines: sqliteOutput)},
          },
          'scheduling_probe': {
            'result': 'pass',
            'runs': {
              'probe': receipt(
                'scheduling_probe',
                lines: [
                  'schedule:workers=2 progress=8 pulses=24 '
                      'jitter_us=99999 echoes=20 slowest_us=199999',
                ],
              ),
            },
          },
          'resource_probe': {
            'result': 'pass',
            'runs': {
              'probe': receipt(
                'resource_probe',
                lines: [
                  'memory:baseline=130084864 peak=130097152 retained=23592960',
                  'children:live=32 peak=130105344',
                  'threads:initial=8 peak=12 quota=32',
                  'oom:true:true',
                  'isolates:true:true:true',
                ],
              ),
            },
          },
        } else
          'hooks_sqlite': {'result': 'not_applicable', 'reason': azaharNoJit},
        if (jit)
          'kernel_uri': {
            'result': 'pass',
            'runs': {'kernel': receipt('kernel_uri', lines: kernelOutput)},
          },
      },
    };
  }

  ({Map<String, Object?> doc, List<File> zips}) buildValidStrict({
    Map<String, Object?>? ilOverride,
    Map<String, Object?>? negativeOverride,
    Map<String, Object?>? librariesOverride,
    Map<String, Object?>? runtimeReports,
    String? winPlatform,
    String? winPlan,
    String? winSnap,
    String? winDevkit,
    String? winAotCompat,
    String? winJitCompat,
    String? winManifestHost,
    String? winManifestVersion,
    bool duplicateManifest = false,
    bool symlinkManifest = false,
    bool nonCanonicalManifest = false,
    bool caseCollisionManifest = false,
    bool unicodePathExtraField = false,
    bool localUnicodePathExtraField = false,
    bool manifestDirSymlink = false,
    bool manifestReparsePoint = false,
    bool includeRootDirectory = false,
    bool zipBombManifest = false,
    bool manifestDigestMismatch = false,
    int? cdFlagsOverride,
    int? localFlagsOverride,
    int? cdMethodOverride,
    int? localMethodOverride,
    int? localHeaderOffsetOverride,
    String? aliasedManifestEntry,
    bool customNativeFile = false,
    bool customChannelFile = false,
    bool omitNativeSrcFiles = false,
    String? nativeSrcOverride,
    List<String>? linkTemplateOverride,
  }) {
    var seq = 0;
    final zips = <File>[];
    final hosts = <Map<String, Object?>>[];
    late String linuxManifestSha;
    for (final host in supportedHosts) {
      final isLinux = host == 'linux-x64';
      final isWin = host == 'windows-x64';
      final built = writeSdkZip(
        host,
        platform: isWin ? winPlatform : null,
        compilePlan: isWin ? winPlan : null,
        snapshotHash: isWin ? winSnap : null,
        manifestHost: isWin ? winManifestHost : null,
        manifestVersion: isWin ? winManifestVersion : null,
        aotCompat: isWin ? winAotCompat : null,
        jitCompat: isWin ? winJitCompat : null,
        devkitArm: isWin && winDevkit != null ? winDevkit : 'r68-1',
        duplicateManifest: isLinux && duplicateManifest,
        symlinkManifest: isLinux && symlinkManifest,
        nonCanonicalManifest: isLinux && nonCanonicalManifest,
        caseCollisionManifest: isLinux && caseCollisionManifest,
        unicodePathExtraField: isLinux && unicodePathExtraField,
        localUnicodePathExtraField: isLinux && localUnicodePathExtraField,
        manifestDirSymlink: isLinux && manifestDirSymlink,
        manifestReparsePoint: isLinux && manifestReparsePoint,
        includeRootDirectory: includeRootDirectory,
        zipBombManifest: isLinux && zipBombManifest,
        cdFlagsOverride: isLinux ? cdFlagsOverride : null,
        localFlagsOverride: isLinux ? localFlagsOverride : null,
        cdMethodOverride: isLinux ? cdMethodOverride : null,
        localMethodOverride: isLinux ? localMethodOverride : null,
        localHeaderOffsetOverride: isLinux ? localHeaderOffsetOverride : null,
        aliasedManifestEntry: isLinux ? aliasedManifestEntry : null,
        customNativeFile: isWin && customNativeFile,
        customChannelFile: isWin && customChannelFile,
        omitNativeSrcFiles: omitNativeSrcFiles,
        nativeSrcOverride: isWin ? nativeSrcOverride : null,
        linkTemplateOverride: isWin ? linkTemplateOverride : null,
      );
      if (isLinux) linuxManifestSha = built.manifestSha;
      zips.add(built.file);
      hosts.add({
        'host': host,
        'sdk_archive': 'dartbrew-$version-$host.zip',
        'sdk_sha256': built.archiveSha,
        'sdk_manifest_sha256': isWin && manifestDigestMismatch
            ? 'f' * 64
            : built.manifestSha,
        'result': 'pass',
      });
    }
    final doc = <String, Object?>{
      'version': version,
      'status': 'qualified',
      'devkitpro': {'devkitARM': 'r68-1', 'libctru': '2.7.0-1'},
      'hosts': hosts,
      'features': [
        for (final name in featureNames)
          feature(
            name,
            name == 'hooks_sqlite'
                ? {
                    'azahar_aot': {
                      'result': 'not_applicable',
                      'reason': azaharNoJit,
                    },
                  }
                : const {},
          ),
      ],
      'compatibility': {
        'schema': 1,
        'sdk_head': sdkHead,
        'api_sha256': normalizedTextDigest(apiText),
        'status_sha256': normalizedTextDigest(statusText),
        'libraries': librariesOverride ?? buildLibrariesReport(),
        'compiler_checks': {
          'il_aot':
              ilOverride ??
              {
                'mode': 'aot',
                'inventory_sha256': pinnedSuiteDigests[ConformanceMode.aot],
                'kernel_sha256': kernelDigest,
                'snapshot_sha256': snapshotDigest,
                'platform_sha256': platformDigest,
                'report_sha256': reportDigest,
                'passed': pinnedIlCaseCount,
                'total': pinnedIlCaseCount,
              },
          'negative_aot': ?negativeOverride,
        },
        'runtime_reports': ?runtimeReports,
        for (final env in QualificationEnvironment.values)
          env.key: buildDeviceEvidence(env, linuxManifestSha, () => ++seq),
      },
    };
    return (doc: doc, zips: zips);
  }
}

List<int> _duplicateZipEntryInCentralDirectory(List<int> original) {
  final eocd = _findZipEocd(original);
  final cdSize = _readU32(original, eocd + 12);
  final cdOffset = _readU32(original, eocd + 16);
  final cdBytes = original.sublist(cdOffset, cdOffset + cdSize);
  final newEocd = original.sublist(eocd);
  _writeU16(newEocd, 8, _readU16(original, eocd + 8) + 1);
  _writeU16(newEocd, 10, _readU16(original, eocd + 10) + 1);
  _writeU32(newEocd, 12, cdSize * 2);
  return [...original.sublist(0, cdOffset + cdSize), ...cdBytes, ...newEocd];
}

List<int> _addUnicodePathExtraFieldToCentralDirectory(List<int> original) {
  final eocd = _findZipEocd(original);
  final cdSize = _readU32(original, eocd + 12);
  final cdOffset = _readU32(original, eocd + 16);
  final cdBytes = original.sublist(cdOffset, cdOffset + cdSize);
  final nameLen = _readU16(cdBytes, 28);
  final extraLen = _readU16(cdBytes, 30);
  const extra = [0x75, 0x70, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00];
  _writeU16(cdBytes, 30, extraLen + extra.length);
  final extraEnd = 46 + nameLen + extraLen;
  final updatedCd = [
    ...cdBytes.sublist(0, extraEnd),
    ...extra,
    ...cdBytes.sublist(extraEnd),
  ];
  final newEocd = original.sublist(eocd);
  _writeU32(newEocd, 12, updatedCd.length);
  return [...original.sublist(0, cdOffset), ...updatedCd, ...newEocd];
}

int _findZipEocd(List<int> bytes) {
  for (var i = bytes.length - 22; i >= 0; i--) {
    if (bytes[i] == 0x50 &&
        bytes[i + 1] == 0x4b &&
        bytes[i + 2] == 0x05 &&
        bytes[i + 3] == 0x06) {
      return i;
    }
  }
  throw StateError('Missing EOCD');
}

int _readU16(List<int> buf, int off) => buf[off] | (buf[off + 1] << 8);

int _readU32(List<int> buf, int off) =>
    buf[off] |
    (buf[off + 1] << 8) |
    (buf[off + 2] << 16) |
    (buf[off + 3] << 24);

void _writeU16(List<int> buf, int off, int value) {
  buf[off] = value & 0xff;
  buf[off + 1] = (value >> 8) & 0xff;
}

void _writeU32(List<int> buf, int off, int value) {
  buf[off] = value & 0xff;
  buf[off + 1] = (value >> 8) & 0xff;
  buf[off + 2] = (value >> 16) & 0xff;
  buf[off + 3] = (value >> 24) & 0xff;
}

List<int> _setCentralDirectoryReparsePoint(List<int> original) {
  final mutated = original.toList();
  final eocd = _findZipEocd(mutated);
  final cdOffset = _readU32(mutated, eocd + 16);
  // Set Windows FILE_ATTRIBUTE_REPARSE_POINT (0x0400) in external attributes.
  _writeU32(mutated, cdOffset + 38, _readU32(mutated, cdOffset + 38) | 0x0400);
  return mutated;
}

List<int> _addUnicodePathExtraFieldToLocalHeader(List<int> original) {
  final eocd = _findZipEocd(original);
  final cdOffset = _readU32(original, eocd + 16);
  final nameLen = _readU16(original, 26);
  final extraLen = _readU16(original, 28);
  const extra = [0x75, 0x70, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00];
  final headerCopy = original.sublist(0, 30 + nameLen + extraLen);
  _writeU16(headerCopy, 28, extraLen + extra.length);
  final rest = original.sublist(30 + nameLen + extraLen);
  final newEocdOffset = eocd + extra.length;
  final mutated = [...headerCopy, ...extra, ...rest];
  _writeU32(mutated, newEocdOffset + 16, cdOffset + extra.length);
  return mutated;
}

List<int> _patchCentralDirectoryHeader(
  List<int> original, {
  int? flags,
  int? method,
  int? localHeaderOffset,
}) {
  final mutated = original.toList();
  final eocd = _findZipEocd(mutated);
  final cdOffset = _readU32(mutated, eocd + 16);
  if (flags != null) _writeU16(mutated, cdOffset + 8, flags);
  if (method != null) _writeU16(mutated, cdOffset + 10, method);
  if (localHeaderOffset != null) {
    _writeU32(mutated, cdOffset + 42, localHeaderOffset);
  }
  return mutated;
}

List<int> _patchLocalHeader(List<int> original, {int? flags, int? method}) {
  final mutated = original.toList();
  if (flags != null) _writeU16(mutated, 6, flags);
  if (method != null) _writeU16(mutated, 8, method);
  return mutated;
}

List<int> _forgeZipUncompressedSize(List<int> original, int fakeSize) {
  final mutated = original.toList();
  final eocd = _findZipEocd(mutated);
  final cdOffset = _readU32(mutated, eocd + 16);
  _writeU32(mutated, 22, fakeSize);
  _writeU32(mutated, cdOffset + 24, fakeSize);
  return mutated;
}
