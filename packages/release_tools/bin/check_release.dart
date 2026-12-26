import 'dart:io';

import 'package:args/args.dart';
import 'package:release_tools/src/release_check.dart';
import 'package:release_tools/src/upstream.dart';

const _usage =
    'Refuses to publish SDK archives that were not qualified for this '
    'version.\n\n'
    'Usage: check_release --results <results.json> '
    '[--conformance-dir <dir>] <archive.zip>...';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'results',
      help: 'The qualification results.json for the release version.',
    )
    ..addOption(
      'conformance-dir',
      help:
          'Directory containing corpus-*.json.gz and full compiler/runtime '
          'reports to verify against the recorded digests.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');
  final String? results;
  final String? conformancePath;
  final List<String> archives;
  try {
    final options = parser.parse(arguments);
    if (options.flag('help')) {
      stdout.writeln('$_usage\n\n${parser.usage}');
      return;
    }
    results = options.option('results');
    conformancePath = options.option('conformance-dir');
    archives = options.rest;
  } on ArgParserException catch (error) {
    stderr.writeln('${error.message}\n\n$_usage\n${parser.usage}');
    exitCode = 64;
    return;
  }
  if (results == null) {
    stderr.writeln('Missing --results.\n\n$_usage\n${parser.usage}');
    exitCode = 64;
    return;
  }
  Directory? conformanceDirectory;
  if (conformancePath != null) {
    if (conformancePath.trim().isEmpty) {
      stderr.writeln(
        'Invalid empty --conformance-dir.\n\n$_usage\n${parser.usage}',
      );
      exitCode = 64;
      return;
    }
    final candidate = Directory(conformancePath);
    if (FileSystemEntity.typeSync(candidate.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      stderr.writeln(
        'refusing to publish: --conformance-dir is not a directory: '
        '$conformancePath',
      );
      exitCode = 1;
      return;
    }
    conformanceDirectory = candidate;
  }
  final File versionsFile;
  try {
    versionsFile = await pinTable();
    final names = await checkRelease(
      results: File(results),
      archives: [for (final path in archives) File(path)],
      conformanceDirectory: conformanceDirectory,
    );
    stdout.writeln('qualified: ${names.join(', ')}');
    if (conformanceDirectory != null) {
      stdout.writeln('conformance: full reports verified');
    } else {
      stdout.writeln(
        'conformance: summary-only compiler checks (pass --conformance-dir '
        'to verify full reports)',
      );
    }
  } on ReleaseRefused catch (refusal) {
    stderr.writeln(refusal);
    exitCode = 1;
    return;
  } on FileSystemException catch (error) {
    stderr.writeln('refusing to publish: $error');
    exitCode = 1;
    return;
  } on FormatException catch (error) {
    stderr.writeln('refusing to publish: ${error.message}');
    exitCode = 1;
    return;
  }
  final client = upstreamHttpClient();
  try {
    stdout.writeAll(
      await upstreamReportLines(versionsFile, httpFetchJson(client)),
      '\n',
    );
    stdout.writeln();
  } finally {
    client.close();
  }
}
