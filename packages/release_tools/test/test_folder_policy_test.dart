import 'dart:io';
import 'dart:isolate';

import 'package:dartbrew/sdk_manifest.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/test_folder.dart';

void main() {
  final testRoot = Directory.fromUri(
    Isolate.resolvePackageUriSync(
      Uri.parse('package:release_tools/'),
    )!.resolve('../test/'),
  );

  test('tests take scratch folders from test_folder helper only', () {
    // Patterns are split so this policy test does not match itself.
    final rules = <String, RegExp>{
      'system temp folder': RegExp(
        r'Directory\s*\.\s*system'
        r'Temp|'
        r"environment\s*\[\s*r?['"
        '"](?:TE'
        r'MP|TMP'
        r'DIR|TM'
        r"P)['"
        r'"]\s*\]',
        caseSensitive: false,
      ),
      'hard-coded drive root': RegExp(
        r'(?:Directory|File|Link)\s*\(\s*r?['
        '"'
        r"'][A-Za-z]:[/\\]",
      ),
      'unused fallback path': RegExp(
        r"['"
        '"](?:un'
        r'used\.3'
        r'dsx)['
        '"]|'
        r'(?:Directory|File|Link)\s*\(\s*r?['
        '"'
        r"']un"
        r'used(?:[/\\][^'
        '"'
        r"']*)?['"
        '"'
        r"']",
      ),
    };
    String norm(String path) =>
        p.normalize(p.absolute(path)).replaceAll(r'\', '/');
    final self = norm(p.join(testRoot.path, 'test_folder_policy_test.dart'));
    final helper = norm(p.join(testRoot.path, 'support', 'test_folder.dart'));
    final offenders = <String>[];
    final files =
        testRoot
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .where((f) => norm(f.path) != self && norm(f.path) != helper)
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      final text = file.readAsStringSync();
      for (final MapEntry(key: rule, value: pattern) in rules.entries) {
        for (final match in pattern.allMatches(text)) {
          final line = '\n'.allMatches(text.substring(0, match.start)).length;
          final rel = p
              .relative(file.path, from: testRoot.parent.path)
              .replaceAll(r'\', '/');
          offenders.add('$rel:${line + 1}: $rule');
        }
      }
    }
    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });

  test(
    'testFolder lives under out/test-temp/release_tools with no ancestor pubspec',
    () {
      final folder = testFolder();
      final rootNorm = p.normalize(p.absolute(testTempRoot.path));
      expect(folder.existsSync(), isTrue);
      expect(
        p.isWithin(rootNorm, p.normalize(p.absolute(folder.path))),
        isTrue,
      );
      expect(
        rootNorm.replaceAll(r'\', '/'),
        endsWith('/out/test-temp/release_tools'),
      );
      for (final dir in [
        testTempRoot,
        testTempRoot.parent,
        testTempRoot.parent.parent,
      ]) {
        expect(
          File(p.join(dir.path, 'pubspec.yaml')).existsSync(),
          isFalse,
          reason: 'Unexpected pubspec.yaml in ${dir.path}',
        );
      }
    },
  );

  test(
    'ctrChannelPackageFiles matches repo LICENSE and packages/dartbrew_channels files',
    () {
      final repoRoot = Directory(
        p.normalize(p.join(testRoot.parent.path, '..', '..')),
      );
      final channelsRoot = Directory(
        p.join(repoRoot.path, 'packages', 'dartbrew_channels'),
      );
      String posixRel(String path, Directory from) =>
          p.relative(path, from: from.path).replaceAll(r'\', '/');

      final listed = ctrChannelPackageFiles.toList();
      expect(
        listed.toSet().length,
        listed.length,
        reason: 'Duplicate entries in ctrChannelPackageFiles',
      );
      expect(
        listed,
        contains('LICENSE'),
        reason: 'ctrChannelPackageFiles must include root LICENSE',
      );
      expect(
        File(p.join(repoRoot.path, 'LICENSE')).existsSync(),
        isTrue,
        reason: 'Repository root LICENSE is missing',
      );

      final missingFromDisk = <String>[];
      for (final entry in listed) {
        if (entry == 'LICENSE') continue;
        final file = File(p.join(channelsRoot.path, entry));
        if (!file.existsSync()) {
          missingFromDisk.add(entry);
        }
      }
      expect(
        missingFromDisk,
        isEmpty,
        reason:
            'Stale ctrChannelPackageFiles entries missing on disk:\n'
            '${missingFromDisk.join('\n')}',
      );

      final actualFiles = <String>{'pubspec.yaml'};
      for (final subdir in const ['hook', 'lib', 'native']) {
        final dir = Directory(p.join(channelsRoot.path, subdir));
        expect(dir.existsSync(), isTrue, reason: 'Missing ${dir.path}');
        for (final entity in dir.listSync(recursive: true)) {
          if (entity is File) {
            actualFiles.add(posixRel(entity.path, channelsRoot));
          }
        }
      }
      final unlistedOnDisk = actualFiles.difference(listed.toSet()).toList()
        ..sort();
      expect(
        unlistedOnDisk,
        isEmpty,
        reason:
            'Files in packages/dartbrew_channels missing from ctrChannelPackageFiles:\n'
            '${unlistedOnDisk.join('\n')}',
      );
    },
  );
}
