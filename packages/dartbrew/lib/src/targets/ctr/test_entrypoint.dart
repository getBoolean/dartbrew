import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../sdk/package_config.dart';
import '../../test_runner/events.dart';
import '../../test_runner/selection.dart';
import 'project_pubspec.dart';

/// [path] relative to [from], with `/` separators on every host.
String posixRelative(String path, {required String from}) =>
    p.posix.joinAll(p.split(p.relative(path, from: from)));

/// The `test_api` versions the generated entrypoint is tested against. It
/// drives `package:test_api/backend.dart`, which has no stability promise
/// before 1.0, so other versions get a warning (KTD9).
const testedTestApi = '0.7.x';

/// Whether [version] (a resolved `test_api` version) is in [testedTestApi].
bool isTestedTestApi(String version) => RegExp(r'^0\.7\.\d').hasMatch(version);

/// The resolved `test_api` version of [project], read from `pubspec.lock`,
/// or from the package directory name in `.dart_tool/package_config.json`
/// when there is no lock file. Null when neither names it.
String? resolvedTestApiVersion(String project) {
  final lockPath = p.join(project, 'pubspec.lock');
  if (FileSystemEntity.typeSync(lockPath, followLinks: false) ==
      FileSystemEntityType.file) {
    final lock = File(lockPath);
    if (lock.lengthSync() <= maxPubspecBytes) {
      final match = RegExp(
        r'^  test_api:\n(?:    .*\n)*?    version: "([^"]+)"',
        multiLine: true,
      ).firstMatch(lock.readAsStringSync().replaceAll('\r\n', '\n'));
      if (match != null) return match.group(1);
    }
  }
  final configPath = p.join(project, '.dart_tool', 'package_config.json');
  if (FileSystemEntity.typeSync(
            p.join(project, '.dart_tool'),
            followLinks: false,
          ) ==
          FileSystemEntityType.directory &&
      FileSystemEntity.typeSync(configPath, followLinks: false) ==
          FileSystemEntityType.file) {
    try {
      final entry = PackageConfig.read(
        File(configPath),
        allowEmptyObject: true,
      ).find('test_api');
      if (entry != null) {
        final match = RegExp(
          r'test_api-(\d+\.\d+\.\d+[^/\\]*)[/\\]?$',
        ).firstMatch(entry.rootPath);
        return match?.group(1);
      }
    } on Object {
      return null;
    }
  }
  return null;
}

/// Whether [FoldStackFrames] names packages to fold away or to keep.
enum FoldStackFramesMode { except, only }

/// Stack-frame folding rule from `dart_test.yaml`'s `fold_stack_frames`.
///
/// The two modes are mutually exclusive: [FoldStackFrames.except] folds the
/// named packages, while [FoldStackFrames.only] folds every package except
/// the named ones.
final class FoldStackFrames {
  final FoldStackFramesMode mode;
  final List<String> packages;

  const FoldStackFrames.except(this.packages)
    : mode = FoldStackFramesMode.except;

  const FoldStackFrames.only(this.packages) : mode = FoldStackFramesMode.only;

  @override
  bool operator ==(Object other) {
    if (other is! FoldStackFrames ||
        other.mode != mode ||
        other.packages.length != packages.length) {
      return false;
    }
    for (var i = 0; i < packages.length; i++) {
      if (other.packages[i] != packages[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(mode, Object.hashAll(packages));
}

/// Metadata overrides applied from a `dart_test.yaml` tag rule or block.
final class TestMetadataOverrides {
  final String? timeout;
  final bool? skip;
  final String? skipReason;
  final int? retry;
  final List<String> addTags;
  final bool? verboseTrace;
  final bool? chainStackTraces;
  final FoldStackFrames? foldStackFrames;

  const TestMetadataOverrides({
    this.timeout,
    this.skip,
    this.skipReason,
    this.retry,
    this.addTags = const [],
    this.verboseTrace,
    this.chainStackTraces,
    this.foldStackFrames,
  });
}

/// One ordered `tags:` selector rule baked into the test entrypoint.
final class TestTagRule {
  final String selector;
  final TestMetadataOverrides overrides;

  const TestTagRule(this.selector, this.overrides);
}

/// Configuration baked into the generated `dartbrew_test.dart` entrypoint.
final class TestEntrypointConfig {
  final List<String> names;
  final List<String> plainNames;
  final List<String> tags;
  final List<String> excludeTags;
  final String? timeout;
  final bool? skip;
  final String? skipReason;
  final int? retry;
  final List<String> addTags;
  final bool? verboseTrace;
  final bool failFast;
  final bool runSkipped;
  final bool chainStackTraces;
  final FoldStackFrames? foldStackFrames;
  final List<TestTagRule> tagRules;
  final int? randomizeOrderingSeed;
  final List<TestSuiteFilter> suiteFilters;
  final int firstId;
  final bool enableHybrid;

  const TestEntrypointConfig({
    this.names = const [],
    this.plainNames = const [],
    this.tags = const [],
    this.excludeTags = const [],
    this.timeout,
    this.skip,
    this.skipReason,
    this.retry,
    this.addTags = const [],
    this.verboseTrace,
    this.failFast = false,
    this.runSkipped = false,
    this.chainStackTraces = true,
    this.foldStackFrames,
    this.tagRules = const [],
    this.randomizeOrderingSeed,
    this.suiteFilters = const [],
    this.firstId = 0,
    this.enableHybrid = false,
  });
}

/// Writes the entrypoint for [testFiles] (absolute paths inside [project])
/// to `.dart_tool/dartbrew/test/dartbrew_test.dart` and returns its path.
///
/// See [testEntrypointSource] for the configuration semantics.
File writeTestEntrypoint({
  required String project,
  required List<String> testFiles,
  TestEntrypointConfig config = const TestEntrypointConfig(),
}) {
  final targetPath = ensureSafeProjectPath(project, const [
    '.dart_tool',
    'dartbrew',
    'test',
    'dartbrew_test.dart',
  ], expectFile: true);
  final file = File(targetPath);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    testEntrypointSource(
      imports: [
        for (final test in testFiles)
          posixRelative(test, from: file.parent.path),
      ],
      paths: [for (final test in testFiles) posixRelative(test, from: project)],
      config: config,
    ),
  );
  return file;
}

/// Maximum number of test suites generated into one entrypoint.
const maxTestEntrypointSuites = 4096;

/// The source of a program that runs the `package:test` files at [imports]
/// (URIs relative to the program) and prints their results as test events.
///
/// Each file is imported under its own prefix and declared into its own
/// `Declarer`, so the global `test()` and `group()` find it. Tests run as
/// `LocalTest`s through `Invoker.guard`, which keeps their errors inside the
/// test. Every event is printed as one `DARTBREW_TEST <json>` line: `suite`,
/// `group`, `testStart`, `print`, `error` and `testDone` in the shape of the
/// public JSON reporter protocol, plus a `dartbrew.plan` event per suite
/// before any test runs and a final `done`. [paths] are the suite paths the
/// events report.
///
/// The program imports `dart:io` only when [TestEntrypointConfig.enableHybrid]
/// is `true`, and uses language features compatible with Dart 2.15+ (since it
/// takes the project's language version).
String testEntrypointSource({
  required List<String> imports,
  required List<String> paths,
  TestEntrypointConfig config = const TestEntrypointConfig(),
}) {
  if (imports.length > maxTestEntrypointSuites ||
      paths.length > maxTestEntrypointSuites) {
    throw FormatException(
      'Too many test suites for one entrypoint '
      '(maximum $maxTestEntrypointSuites).',
    );
  }
  String literal(String value) => jsonEncode(value).replaceAll(r'$', r'\$');
  String list(Iterable<String> values) =>
      values.isEmpty ? '' : '\n${values.map((v) => '  $v,\n').join()}';
  String foldExpr(FoldStackFrames? fold) {
    if (fold == null) return 'null';
    final isOnly = fold.mode == FoldStackFramesMode.only;
    final pkgs = fold.packages.map(literal).join(', ');
    return '_FoldFrames($isOnly, const <String>{$pkgs})';
  }

  final filters = [
    for (var i = 0; i < imports.length; i++)
      i < config.suiteFilters.length
          ? config.suiteFilters[i]
          : const TestSuiteFilter(),
  ];
  final hasTagFilters = config.tags.isNotEmpty || config.excludeTags.isNotEmpty;
  final hasTagRules = config.tagRules.isNotEmpty;
  final hasTagSelectors = hasTagFilters || hasTagRules;
  final hasTimeout =
      config.timeout != null ||
      config.tagRules.any((r) => r.overrides.timeout != null);
  final hasFoldFrames =
      config.foldStackFrames != null ||
      config.tagRules.any((r) => r.overrides.foldStackFrames != null);
  final hasPerTagChainStackTraces = config.tagRules.any(
    (r) => r.overrides.chainStackTraces != null,
  );
  final hasSeed = config.randomizeOrderingSeed != null;
  final hasSuiteFilters = filters.any((f) => !f.isEmpty);
  final hasHybrid = config.enableHybrid;

  final optionalImports = <String>[
    if (hasHybrid)
      "import 'dart:io' show SecureSocket, SecurityContext, Socket;",
    if (hasHybrid) "import 'dart:typed_data' show BytesBuilder, Uint8List;",
    if (hasSeed) "import 'dart:math' as math;",
    if (hasTagSelectors)
      "import 'package:boolean_selector/boolean_selector.dart' show BooleanSelector;",
    if (hasPerTagChainStackTraces)
      "import 'package:stack_trace/stack_trace.dart' show Chain;",
    "import 'package:stream_channel/stream_channel.dart' show MultiChannel, StreamChannel, StreamChannelMixin, VirtualChannel;",
    if (hasTimeout) "import 'package:test_api/scaffolding.dart' show Timeout;",
  ].join('\n');

  final filterTagDecls = hasTagFilters
      ? '''
final List<BooleanSelector> _tags = <BooleanSelector>[${list(config.tags.map((t) => 'BooleanSelector.parse(${literal(t)})'))}];
final List<BooleanSelector> _excludeTags = <BooleanSelector>[${list(config.excludeTags.map((t) => 'BooleanSelector.parse(${literal(t)})'))}];
'''
      : '';

  final foldDecl = hasFoldFrames
      ? '''
class _FoldFrames {
  final bool isOnly;
  final Set<String> packages;
  const _FoldFrames(this.isOnly, this.packages);
}
'''
      : '';

  final baseTimeoutDecl = hasTimeout
      ? (config.timeout != null
            ? 'final Timeout? _baseTimeout = Timeout.parse(${literal(config.timeout!)});\n'
            : 'final Timeout? _baseTimeout = null;\n')
      : '';
  final baseSkipDecl = 'const bool _baseSkip = ${config.skip ?? false};\n';
  final baseSkipReasonDecl =
      'const String? _baseSkipReason = ${config.skipReason == null ? 'null' : literal(config.skipReason!)};\n';
  final baseRetryDecl = 'const int? _baseRetry = ${config.retry};\n';
  final baseAddTagsDecl =
      'const List<String> _baseAddTags = <String>[${config.addTags.map(literal).join(', ')}];\n';
  final baseVerboseTraceDecl =
      'const bool _baseVerboseTrace = ${config.verboseTrace ?? false};\n';
  final baseChainDecl =
      'const bool _baseChainStackTraces = ${config.chainStackTraces};\n';
  final baseFoldDecl = hasFoldFrames
      ? 'const _FoldFrames? _baseFoldFrames = ${foldExpr(config.foldStackFrames)};\n'
      : '';

  String tagRuleExpr(TestTagRule rule) {
    final o = rule.overrides;
    final parts = <String>[
      'BooleanSelector.parse(${literal(rule.selector)})',
      if (hasTimeout)
        'timeout: ${o.timeout == null ? 'null' : 'Timeout.parse(${literal(o.timeout!)})'}',
      'skip: ${o.skip}',
      'skipReason: ${o.skipReason == null ? 'null' : literal(o.skipReason!)}',
      'retry: ${o.retry}',
      'addTags: const <String>[${o.addTags.map(literal).join(', ')}]',
      'verboseTrace: ${o.verboseTrace}',
      'chainStackTraces: ${o.chainStackTraces}',
      if (hasFoldFrames) 'foldFrames: ${foldExpr(o.foldStackFrames)}',
    ];
    return '_TagRule(${parts.join(', ')})';
  }

  final tagRuleDecl = hasTagRules
      ? '''
class _TagRule {
  final BooleanSelector selector;${hasTimeout ? '\n  final Timeout? timeout;' : ''}
  final bool? skip;
  final String? skipReason;
  final int? retry;
  final List<String> addTags;
  final bool? verboseTrace;
  final bool? chainStackTraces;${hasFoldFrames ? '\n  final _FoldFrames? foldFrames;' : ''}
  const _TagRule(
    this.selector, {${hasTimeout ? '\n    this.timeout,' : ''}
    this.skip,
    this.skipReason,
    this.retry,
    this.addTags = const <String>[],
    this.verboseTrace,
    this.chainStackTraces,${hasFoldFrames ? '\n    this.foldFrames,' : ''}
  });
}

final List<_TagRule> _tagRules = <_TagRule>[${list(config.tagRules.map(tagRuleExpr))}];
'''
      : '';

  final suiteFilterDecls = hasSuiteFilters
      ? '''
final List<List<RegExp>> _suiteNames = <List<RegExp>>[${list(filters.map((f) => '<RegExp>[${f.names.map((n) => 'RegExp(${literal(n)})').join(', ')}]'))}];
const List<List<String>> _suitePlainNames = <List<String>>[${list(filters.map((f) => '<String>[${f.plainNames.map(literal).join(', ')}]'))}];
const List<String?> _suiteFullNames = <String?>[${list(filters.map((f) => f.fullName == null ? 'null' : literal(f.fullName!)))}];
'''
      : '';

  final seedDecl = hasSeed
      ? 'final math.Random _rng = math.Random(${config.randomizeOrderingSeed});\n'
      : '';

  final declarerMetadataExpr = hasPerTagChainStackTraces
      ? 'Metadata(chainStackTraces: false)'
      : 'Metadata(chainStackTraces: _baseChainStackTraces)';
  final declarerExpr = hasSuiteFilters
      ? 'Declarer(metadata: $declarerMetadataExpr, fullTestName: _suiteFullNames[i])'
      : 'Declarer(metadata: $declarerMetadataExpr)';

  final selectedChecks = <String>[
    '_names.every((name) => name.hasMatch(test.name))',
    '_plainNames.every((name) => test.name.contains(name))',
    if (hasSuiteFilters)
      '_suiteNames[suiteIndex].every((name) => name.hasMatch(test.name))',
    if (hasSuiteFilters)
      '_suitePlainNames[suiteIndex].every((name) => test.name.contains(name))',
    if (hasTagFilters)
      '_tags.every((selector) => selector.evaluate(resolved.tags.contains))',
    if (hasTagFilters)
      '!_excludeTags.any((selector) => selector.evaluate(resolved.tags.contains))',
  ].join(' &&\n    ');

  final shuffleSuites = hasSeed ? '  suites.shuffle(_rng);\n' : '';
  final groupEntriesExpr = hasSeed
      ? 'final entries = List<GroupEntry>.of(group.entries)..shuffle(_rng);'
      : 'final entries = group.entries;';

  final invokeExpr = hasPerTagChainStackTraces
      ? '''
        final future = Chain.capture(
          () => Invoker.guard(live.run),
          when: resolved.chainStackTraces,
          errorZone: false,
        );
        if (future != null) await future;'''
      : '''
        final future = Invoker.guard(live.run);
        if (future != null) await future;''';

  final traceFn = hasFoldFrames
      ? '''
String _trace(StackTrace trace, _FoldFrames? foldFrames, bool verbose) {
  try {
    final formatter = StackTraceFormatter();
    if (foldFrames != null) {
      if (foldFrames.isOnly) {
        formatter.configure(only: foldFrames.packages);
      } else {
        formatter.configure(except: foldFrames.packages);
      }
    }
    return formatter.formatStackTrace(trace, verbose: verbose).toString();
  } catch (error) {
    return '(stack trace unavailable: ' + error.toString() + ')';
  }
}'''
      : '''
String _trace(StackTrace trace, bool verbose) {
  try {
    final formatter = StackTraceFormatter();
    return formatter.formatStackTrace(trace, verbose: verbose).toString();
  } catch (error) {
    return '(stack trace unavailable: ' + error.toString() + ')';
  }
}''';

  final loadErrorTraceCall = hasFoldFrames
      ? '_trace(stack, _baseFoldFrames, _baseVerboseTrace)'
      : '_trace(stack, _baseVerboseTrace)';
  final runTraceCall = hasFoldFrames
      ? '_trace(error.stackTrace, resolved.foldFrames, resolved.verboseTrace)'
      : '_trace(error.stackTrace, resolved.verboseTrace)';
  final catchTraceCall = hasFoldFrames
      ? '_trace(stack, resolved.foldFrames, resolved.verboseTrace)'
      : '_trace(stack, resolved.verboseTrace)';

  final resolveTimeoutBody = hasTimeout
      ? '''
  Timeout? timeout = _baseTimeout;'''
      : '';
  final tagLoopBody = hasTagRules
      ? '''
  for (final rule in _tagRules) {
    if (!rule.selector.evaluate(tags.contains)) continue;${hasTimeout ? '\n    if (rule.timeout != null) timeout = rule.timeout;' : ''}
    if (rule.skip != null) {
      skip = rule.skip!;
      skipReason = rule.skipReason;
    }
    if (rule.retry != null) retry = rule.retry;
    if (rule.verboseTrace != null) verboseTrace = rule.verboseTrace!;
    if (rule.chainStackTraces != null) {
      chainStackTraces = rule.chainStackTraces!;
    }${hasFoldFrames ? '\n    if (rule.foldFrames != null) foldFrames = rule.foldFrames;' : ''}
    tags.addAll(rule.addTags);
  }
'''
      : '';
  final testTimeoutBody = hasTimeout
      ? '''
  final testRawTimeout = raw['timeout'];
  final hasTestTimeout = testRawTimeout == 'none' ||
      (testRawTimeout is Map && testRawTimeout['duration'] != null) ||
      (testRawTimeout is Map &&
          testRawTimeout['scaleFactor'] != null &&
          testRawTimeout['scaleFactor'] != 1);
  if (timeout == null) {
    timeout = test.metadata.timeout;
  } else if (hasTestTimeout) {
    timeout = timeout.merge(test.metadata.timeout);
  }'''
      : '';

  final timeoutHelper = hasTimeout
      ? '''
final Duration _defaultTimeout = const Duration(seconds: 30);
'''
      : '';

  final hybridDecls = hasHybrid
      ? '''
const String _hybridArgPrefix = '--dartbrew-hybrid=';
const String _hybridAuthPrefix = 'CTR_HYBRID_AUTH ';
const int _maxHybridLineBytes = 4 * 1024 * 1024;
const String _hybridDisabledReason =
    'Hybrid tests (spawnHybridUri/spawnHybridCode) require TLS (default) or '
    '--allow-insecure-hybrid when --no-tls is used on a LAN console.';

const List<int> _sha256K = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr32(int value, int shift) =>
    ((value >> shift) | (value << (32 - shift))) & 0xffffffff;

String _sha256Hex(Uint8List bytes) {
  int h0 = 0x6a09e667;
  int h1 = 0xbb67ae85;
  int h2 = 0x3c6ef372;
  int h3 = 0xa54ff53a;
  int h4 = 0x510e527f;
  int h5 = 0x9b05688c;
  int h6 = 0x1f83d9ab;
  int h7 = 0x5be0cd19;
  final int bitLen = bytes.length * 8;
  final int padLen = ((56 - (bytes.length + 1) % 64) + 64) % 64;
  final Uint8List padded = Uint8List(bytes.length + 1 + padLen + 8);
  padded.setRange(0, bytes.length, bytes);
  padded[bytes.length] = 0x80;
  final int highLen = bitLen ~/ 0x100000000;
  final int lowLen = bitLen & 0xffffffff;
  for (int i = 0; i < 4; i++) {
    padded[padded.length - 8 + i] = (highLen >> (24 - 8 * i)) & 0xff;
    padded[padded.length - 4 + i] = (lowLen >> (24 - 8 * i)) & 0xff;
  }
  final List<int> w = List<int>.filled(64, 0);
  for (int offset = 0; offset < padded.length; offset += 64) {
    for (int i = 0; i < 16; i++) {
      final int j = offset + i * 4;
      w[i] = ((padded[j] << 24) |
              (padded[j + 1] << 16) |
              (padded[j + 2] << 8) |
              padded[j + 3]) &
          0xffffffff;
    }
    for (int i = 16; i < 64; i++) {
      final int s0 =
          _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final int s1 =
          _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    int a = h0;
    int b = h1;
    int c = h2;
    int d = h3;
    int e = h4;
    int f = h5;
    int g = h6;
    int h = h7;
    for (int i = 0; i < 64; i++) {
      final int s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final int temp1 = (h + s1 + ch + _sha256K[i] + w[i]) & 0xffffffff;
      final int s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  final List<int> digest = <int>[h0, h1, h2, h3, h4, h5, h6, h7];
  final StringBuffer hex = StringBuffer();
  for (final int word in digest) {
    hex.write(word.toRadixString(16).padLeft(8, '0'));
  }
  return hex.toString();
}

bool _equalConstantTime(String a, String b) {
  final List<int> left = utf8.encode(a);
  final List<int> right = utf8.encode(b);
  if (left.length != right.length) return false;
  int diff = 0;
  for (int i = 0; i < left.length; i++) {
    diff |= left[i] ^ right[i];
  }
  return diff == 0;
}

class _HybridConfig {
  final String host;
  final int port;
  final String token;
  final String? tlsFingerprint;
  const _HybridConfig(this.host, this.port, this.token, this.tlsFingerprint);
}

_HybridConfig? _parseHybridConfig(List<String> args) {
  _HybridConfig? result;
  final RegExp hex64 = RegExp(r'^[0-9a-f]{64}\$');
  for (final arg in args) {
    if (!arg.startsWith(_hybridArgPrefix)) continue;
    final parts = arg.substring(_hybridArgPrefix.length).split(':');
    if (parts.length != 3 && parts.length != 4) {
      throw FormatException('Invalid hybrid coordinate argument.');
    }
    final host = parts[0];
    final port = int.tryParse(parts[1]);
    final token = parts[2];
    final String? tlsFingerprint = parts.length == 4 ? parts[3] : null;
    if (host.isEmpty ||
        host == '0.0.0.0' ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        !hex64.hasMatch(token) ||
        (tlsFingerprint != null && !hex64.hasMatch(tlsFingerprint))) {
      throw FormatException('Invalid hybrid coordinate argument.');
    }
    result = _HybridConfig(host, port, token, tlsFingerprint);
  }
  return result;
}

class _DisabledHybridSink implements StreamSink<Object?> {
  final Completer<void> _done = Completer<void>()..complete();

  @override
  void add(Object? event) {
    if (event is Map && event['type'] == 'spawn-hybrid-uri') {
      throw UnsupportedError(_hybridDisabledReason);
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) async {
    await for (final event in stream) {
      add(event);
    }
  }

  @override
  Future<void> close() => _done.future;

  @override
  Future<void> get done => _done.future;
}

class _DisabledHybridChannel extends StreamChannelMixin<Object?>
    implements MultiChannel<Object?> {
  final MultiChannel<Object?> _inner = MultiChannel<Object?>(
    StreamChannel<Object?>(const Stream<Object?>.empty(), _DisabledHybridSink()),
  );
  final StreamSink<Object?> _sink = _DisabledHybridSink();

  @override
  Stream<Object?> get stream => const Stream<Object?>.empty();

  @override
  StreamSink<Object?> get sink => _sink;

  @override
  VirtualChannel<Object?> virtualChannel([int? id]) =>
      _inner.virtualChannel(id);
}

class _SuiteHybridSink implements StreamSink<Object?> {
  final StreamSink<Object?> _inner;
  final String _suitePath;
  _SuiteHybridSink(this._inner, this._suitePath);

  @override
  void add(Object? event) {
    if (event is Map && event['type'] == 'spawn-hybrid-uri') {
      final copy = <Object?, Object?>{};
      event.forEach((Object? key, Object? value) {
        copy[key] = value;
      });
      copy['suitePath'] = _suitePath;
      _inner.add(copy);
      return;
    }
    _inner.add(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<Object?> stream) => _inner.addStream(stream);

  @override
  Future<void> close() => _inner.close();

  @override
  Future<void> get done => _inner.done;
}

class _SuiteHybridChannel extends StreamChannelMixin<Object?>
    implements MultiChannel<Object?> {
  final MultiChannel<Object?> _inner;
  final StreamSink<Object?> _sink;
  _SuiteHybridChannel(this._inner, String suitePath)
      : _sink = _SuiteHybridSink(_inner.sink, suitePath);

  @override
  Stream<Object?> get stream => _inner.stream;

  @override
  StreamSink<Object?> get sink => _sink;

  @override
  VirtualChannel<Object?> virtualChannel([int? id]) =>
      _inner.virtualChannel(id);
}

class _HybridSuiteClient {
  final String _suitePath;
  final _HybridConfig? _config;
  final List<Object?> _pendingFrames = <Object?>[];
  Socket? _socket;
  StreamSubscription<Uint8List>? _reader;
  StreamController<Object?>? _incoming;
  StreamController<Object?>? _outgoing;
  MultiChannel<Object?>? _multi;
  Future<void>? _connecting;
  bool _closed = false;

  _HybridSuiteClient(this._suitePath, this._config);

  MultiChannel<Object?> channel() {
    final config = _config;
    if (config == null) return _DisabledHybridChannel();
    final existing = _multi;
    if (existing != null) return existing;
    final incoming = StreamController<Object?>();
    final outgoing = StreamController<Object?>();
    _incoming = incoming;
    _outgoing = outgoing;
    final multi = MultiChannel<Object?>(
      StreamChannel<Object?>(incoming.stream, outgoing.sink),
    );
    _multi = _SuiteHybridChannel(multi, _suitePath);
    outgoing.stream.listen((Object? frame) {
      if (_closed) return;
      final socket = _socket;
      if (socket != null) {
        try {
          socket.write(jsonEncode(frame) + '\\n');
        } on Object {
          close();
        }
        return;
      }
      _pendingFrames.add(frame);
      _ensureConnected(config);
    }, onDone: () {
      close();
    });
    return _multi!;
  }

  void _failPending(Object error, StackTrace stackTrace) {
    final incoming = _incoming;
    if (incoming != null && !incoming.isClosed) {
      final serialized = <String, Object?>{
        'message': error.toString(),
        'type': error.runtimeType.toString(),
        'supertype': null,
        'toString': error.toString(),
        'stackChain': stackTrace.toString(),
      };
      for (final frame in _pendingFrames) {
        if (frame is List && frame.length == 2 && frame[0] == 0) {
          final payload = frame[1];
          if (payload is Map &&
              payload['type'] == 'spawn-hybrid-uri' &&
              payload['channel'] is int) {
            final replyId = (payload['channel'] as int) + 1;
            incoming.add(<Object?>[
              replyId,
              <String, Object?>{'type': 'error', 'error': serialized},
            ]);
            incoming.add(<Object?>[replyId]);
          }
        }
      }
    }
    _pendingFrames.clear();
  }

  void _ensureConnected(_HybridConfig config) {
    if (_connecting != null || _closed) return;
    final String? pin = config.tlsFingerprint;
    final Future<Socket> connectFuture = pin == null
        ? Socket.connect(config.host, config.port)
        : SecureSocket.connect(
            config.host,
            config.port,
            context: SecurityContext(withTrustedRoots: false),
            onBadCertificate: (cert) =>
                _equalConstantTime(_sha256Hex(cert.der), pin),
          );
    _connecting = connectFuture.then(
      (Socket socket) {
        if (_closed) {
          socket.destroy();
          return;
        }
        socket.done.ignore();
        _socket = socket;
        socket.write(_hybridAuthPrefix + config.token + '\\n');
        for (final frame in _pendingFrames) {
          socket.write(jsonEncode(frame) + '\\n');
        }
        _pendingFrames.clear();
        final incoming = _incoming!;
        final buffer = BytesBuilder(copy: false);
        void handleLine() {
          final bytes = buffer.takeBytes();
          if (_closed || bytes.isEmpty || incoming.isClosed) return;
          final end =
              bytes.isNotEmpty && bytes.last == 0x0d ? bytes.length - 1 : bytes.length;
          if (end == 0) return;
          final line = utf8.decode(
            Uint8List.sublistView(bytes, 0, end),
            allowMalformed: true,
          );
          try {
            incoming.add(jsonDecode(line));
          } on FormatException {
            close();
          }
        }
        _reader = socket.listen(
          (Uint8List chunk) {
            if (_closed || incoming.isClosed) return;
            var offset = 0;
            while (offset < chunk.length) {
              final newline = chunk.indexOf(0x0a, offset);
              if (newline < 0) {
                final partLen = chunk.length - offset;
                if (buffer.length + partLen > _maxHybridLineBytes) {
                  buffer.clear();
                  close();
                  return;
                }
                buffer.add(
                  offset == 0
                      ? chunk
                      : Uint8List.sublistView(chunk, offset, chunk.length),
                );
                break;
              }
              final partLen = newline - offset;
              if (buffer.length + partLen > _maxHybridLineBytes) {
                buffer.clear();
                close();
                return;
              }
              if (partLen > 0) {
                buffer.add(Uint8List.sublistView(chunk, offset, newline));
              }
              handleLine();
              if (_closed) return;
              offset = newline + 1;
            }
          },
          onDone: () {
            if (!_closed && buffer.length > 0) {
              handleLine();
            }
            if (!incoming.isClosed) incoming.close().ignore();
          },
          onError: (Object _) {
            buffer.clear();
            if (!incoming.isClosed) incoming.close().ignore();
          },
          cancelOnError: true,
        );
      },
      onError: (Object error, StackTrace stackTrace) {
        _failPending(error, stackTrace);
        close();
      },
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final socket = _socket;
    _socket = null;
    socket?.destroy();
    final reader = _reader;
    _reader = null;
    if (reader != null) {
      await reader.cancel();
    }
    final incoming = _incoming;
    if (incoming != null && !incoming.isClosed) {
      await incoming.close();
    }
    final outgoing = _outgoing;
    if (outgoing != null && !outgoing.isClosed) {
      await outgoing.close();
    }
  }
}
'''
      : '''
const String _hybridDisabledReason =
    'Hybrid tests (spawnHybridUri/spawnHybridCode) require TLS (default) or '
    '--allow-insecure-hybrid when --no-tls is used on a LAN console.';

class _DisabledHybridSink implements StreamSink<Object?> {
  final Completer<void> _done = Completer<void>()..complete();

  @override
  void add(Object? event) {
    if (event is Map && event['type'] == 'spawn-hybrid-uri') {
      throw UnsupportedError(_hybridDisabledReason);
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) async {
    await for (final event in stream) {
      add(event);
    }
  }

  @override
  Future<void> close() => _done.future;

  @override
  Future<void> get done => _done.future;
}

class _DisabledHybridChannel extends StreamChannelMixin<Object?>
    implements MultiChannel<Object?> {
  final MultiChannel<Object?> _inner = MultiChannel<Object?>(
    StreamChannel<Object?>(const Stream<Object?>.empty(), _DisabledHybridSink()),
  );
  final StreamSink<Object?> _sink = _DisabledHybridSink();

  @override
  Stream<Object?> get stream => const Stream<Object?>.empty();

  @override
  StreamSink<Object?> get sink => _sink;

  @override
  VirtualChannel<Object?> virtualChannel([int? id]) =>
      _inner.virtualChannel(id);
}
''';

  final mainHeader = hasHybrid
      ? '''
Future<void> main([List<String> args = const <String>[]]) async {
  final hybridConfig = _parseHybridConfig(args);'''
      : '''
Future<void> main([List<String> args = const <String>[]]) async {''';

  final runSuitesLoop = hasHybrid
      ? '''
  for (final suite in suites) {
    if (_failFast && _failed) break;
    final hybrid = _HybridSuiteClient(suite.suite.path ?? '', hybridConfig);
    try {
      await runZoned(
        () => _runGroup(suite, suite.suite.group, <Group>[]),
        zoneValues: <Symbol, Object?>{
          #test.runner.test_channel: hybrid.channel(),
        },
      );
    } finally {
      await hybrid.close();
    }
  }'''
      : '''
  for (final suite in suites) {
    if (_failFast && _failed) break;
    await runZoned(
      () => _runGroup(suite, suite.suite.group, <Group>[]),
      zoneValues: <Symbol, Object?>{
        #test.runner.test_channel: _DisabledHybridChannel(),
      },
    );
  }''';

  return '''
// Generated by `dartbrew test`. Do not edit.
// ignore_for_file: directives_ordering, implementation_imports, depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
$optionalImports

import 'package:test_api/backend.dart';
import 'package:test_api/hooks.dart' show TestFailure;
${[for (var i = 0; i < imports.length; i++) "import ${literal(imports[i])} as t$i;"].join('\n')}

const List<String> _paths = <String>[${list(paths.map(literal))}];
final List<Function> _mains = <Function>[${list([for (var i = 0; i < imports.length; i++) 't$i.main'])}];
final List<RegExp> _names = <RegExp>[${list(config.names.map((n) => 'RegExp(${literal(n)})'))}];
const List<String> _plainNames = <String>[${list(config.plainNames.map(literal))}];
const bool _failFast = ${config.failFast};
const bool _runSkipped = ${config.runSkipped};
$foldDecl$baseTimeoutDecl$baseSkipDecl$baseSkipReasonDecl$baseRetryDecl$baseAddTagsDecl$baseVerboseTraceDecl$baseChainDecl$baseFoldDecl$tagRuleDecl$filterTagDecls$suiteFilterDecls$seedDecl$timeoutHelper$hybridDecls
int _nextId = ${config.firstId};
bool _failed = false;
final Stopwatch _clock = Stopwatch()..start();

class _RetryCapped implements Exception {
  const _RetryCapped();
}

void _emit(String type, Map<String, Object?> fields) {
  fields['type'] = type;
  fields['time'] = _clock.elapsedMilliseconds;
  Zone.root.print(${literal(testEventMarker)} + jsonEncode(fields));
}

/// Formats [trace] using `StackTraceFormatter` without letting a formatting
/// failure end the run.
$traceFn

class _ResolvedMetadata {
  final Set<String> tags;${hasTimeout ? '\n  final Timeout timeout;' : ''}
  final bool skip;
  final String? skipReason;
  final int retry;
  final bool verboseTrace;
  final bool chainStackTraces;${hasFoldFrames ? '\n  final _FoldFrames? foldFrames;' : ''}
  const _ResolvedMetadata({
    required this.tags,${hasTimeout ? '\n    required this.timeout,' : ''}
    required this.skip,
    required this.skipReason,
    required this.retry,
    required this.verboseTrace,
    required this.chainStackTraces,${hasFoldFrames ? '\n    required this.foldFrames,' : ''}
  });
}

/// Resolves metadata in strict precedence order:
/// yamlBase -> yamlTags (declaration order) -> testMetadata.
_ResolvedMetadata _resolveMetadata(Test test) {
  final raw = test.metadata.serialize();
$resolveTimeoutBody
  bool skip = _baseSkip;
  String? skipReason = _baseSkipReason;
  int? retry = _baseRetry;
  bool verboseTrace = _baseVerboseTrace;
  bool chainStackTraces = _baseChainStackTraces;${hasFoldFrames ? '\n  _FoldFrames? foldFrames = _baseFoldFrames;' : ''}
  final tags = <String>{..._baseAddTags, ...test.metadata.tags};
$tagLoopBody$testTimeoutBody
  if (raw['skip'] != null) {
    skip = test.metadata.skip;
    skipReason = test.metadata.skipReason;
  }
  final resolvedRetry =
      raw['retry'] != null ? test.metadata.retry : (retry ?? 0);
  return _ResolvedMetadata(
    tags: tags,${hasTimeout ? '\n    timeout: timeout,' : ''}
    skip: skip,
    skipReason: skipReason,
    retry: resolvedRetry,
    verboseTrace: verboseTrace,
    chainStackTraces: chainStackTraces,${hasFoldFrames ? '\n    foldFrames: foldFrames,' : ''}
  );
}

bool _selected(int suiteIndex, Test test) {
  ${hasTagFilters ? 'final resolved = _resolveMetadata(test);' : ''}
  return $selectedChecks;
}

Map<String, Object?> _metadata(bool skip, String? skipReason) =>
    <String, Object?>{'skip': skip, 'skipReason': skipReason};

Map<String, Object?> _location(TestLocation? location) => <String, Object?>{
      'line': location?.line,
      'column': location?.column,
      'url': location?.uri.toString(),
    };

class _Suite {
  final int id;
  final Suite suite;
  final Map<Group, int> groupIds = <Group, int>{};
  _Suite(this.id, this.suite);
}

void _loadError(int suiteId, String path, Object error, StackTrace stack) {
  _failed = true;
  final id = _nextId++;
  _emit('testStart', <String, Object?>{
    'test': <String, Object?>{
      'id': id,
      'name': 'loading ' + path,
      'suiteID': suiteId,
      'groupIDs': <int>[],
      'metadata': <String, Object?>{'skip': false, 'skipReason': null},
      'line': null,
      'column': null,
      'url': null,
    },
  });
  _emit('error', <String, Object?>{
    'testID': id,
    'error': 'Failed to load "' + path + '": ' + error.toString(),
    'stackTrace': $loadErrorTraceCall,
    'isFailure': false,
  });
  _emit('testDone', <String, Object?>{
    'testID': id,
    'result': 'error',
    'hidden': false,
    'skipped': false,
  });
}

List<String> _planned(Group group) {
  final names = <String>[];
  for (final entry in group.entries) {
    if (entry is Group) {
      names.addAll(_planned(entry));
    } else if (entry is Test) {
      final resolved = _resolveMetadata(entry);
      if (_runSkipped || !resolved.skip) {
        names.add(entry.name);
      }
    }
  }
  return names;
}

bool _hasRunnableTests(Group group) {
  for (final entry in group.entries) {
    if (entry is Group) {
      if (_hasRunnableTests(entry)) return true;
    } else if (entry is Test) {
      if (_runSkipped || !_resolveMetadata(entry).skip) return true;
    }
  }
  return false;
}

List<int> _groupIds(_Suite suite, List<Group> groups) {
  final ids = <int>[];
  int? parent;
  for (final group in groups) {
    var id = suite.groupIds[group];
    if (id == null) {
      id = _nextId++;
      suite.groupIds[group] = id;
      _emit('group', <String, Object?>{
        'group': <String, Object?>{
          'id': id,
          'suiteID': suite.id,
          'parentID': parent,
          'name': group.name,
          'metadata': _metadata(group.metadata.skip, group.metadata.skipReason),
          'testCount': group.testCount,
          ..._location(group.location),
        },
      });
    }
    ids.add(id);
    parent = id;
  }
  return ids;
}

/// Runs [test] and returns whether it passed.
Future<bool> _run(_Suite suite, Test test, List<Group> groups,
    {bool hidden = false}) async {
  final resolved = _resolveMetadata(test);
  final id = _nextId++;
  _emit('testStart', <String, Object?>{
    'test': <String, Object?>{
      'id': id,
      'name': test.name,
      'suiteID': suite.id,
      'groupIDs': _groupIds(suite, groups),
      'metadata': _metadata(resolved.skip, resolved.skipReason),
      ..._location(test.location),
    },
  });
  if (!hidden && resolved.skip && !_runSkipped) {
    final reason = resolved.skipReason;
    if (reason != null) {
      _emit('print', <String, Object?>{
        'testID': id,
        'messageType': 'skip',
        'message': 'Skip: ' + reason,
      });
    }
    _emit('testDone', <String, Object?>{
      'testID': id,
      'result': 'success',
      'hidden': hidden,
      'skipped': true,
    });
    return true;
  }
${hasTimeout ? '''
  final customTimeout = resolved.timeout != test.metadata.timeout;
  final runSuite = customTimeout
      ? Suite(Group.root(<GroupEntry>[]), suite.suite.platform,
          ignoreTimeouts: true, path: suite.suite.path)
      : suite.suite;
  final timeoutDuration =
      customTimeout ? resolved.timeout.apply(_defaultTimeout) : null;''' : '''
  final runSuite = suite.suite;'''}
  final useHostRetryLoop = resolved.retry != test.metadata.retry;
  var attempt = 0;
  var result = 'error';
  while (true) {
    final live = test.load(runSuite, groups: groups);
    var started = false;
    var sawError = false;
    var cappedRetry = false;
    var lastFailureResult = 'error';
    final done = Completer<void>();${hasTimeout ? '''
    var timedOut = false;
    Timer? timer;
    void armTimer() {
      timer?.cancel();
      if (timeoutDuration != null) {
        timer = Timer(timeoutDuration, () {
          if (done.isCompleted) return;
          timedOut = true;
          _emit('error', <String, Object?>{
            'testID': id,
            'error': 'Test timed out after ' +
                timeoutDuration.inMilliseconds.toString() +
                'ms.',
            'stackTrace': '',
            'isFailure': false,
          });
          done.complete();
          live.close();
        });
      }
    }''' : ''}

    final subscriptions = <StreamSubscription<Object?>>[
      live.onMessage.listen((message) {
        if (cappedRetry) return;
        if (sawError &&
            attempt >= resolved.retry &&
            message.type.name == 'print' &&
            message.text == 'Retry: ' + test.name) {
          cappedRetry = true;
          return;
        }
        _emit('print', <String, Object?>{
          'testID': id,
          'messageType': message.type.name,
          'message': message.text,
        });
      }),
      live.onError.listen((error) {
        if (cappedRetry) return;
        sawError = true;
        _emit('error', <String, Object?>{
          'testID': id,
          'error': error.error.toString(),
          'stackTrace': $runTraceCall,
          'isFailure': error.error is TestFailure,
        });
      }),
      live.onStateChange.listen((state) {
        // Result is not exported by package:test_api/backend.dart; use its name.
        if (state.status == Status.running) {
          if (cappedRetry || (started && sawError && attempt >= resolved.retry)) {
            cappedRetry = true;
            if (!done.isCompleted) done.complete();
            // Close in a microtask after setState(Status.running, Result.success)
            // completes and before Invoker._onRun()'s Future(() {}) resumes so
            // root declarer.setUp aborts the attempt before user setUp/body runs.
            scheduleMicrotask(live.close);
            return;
          }
          if (started && sawError) {
            attempt++;
            _emit(${literal(retryEventType)}, <String, Object?>{'testID': id});
            sawError = false;${hasTimeout ? '\n            armTimer();' : ''}
          }
          started = true;
        } else if (state.result.name == 'failure' ||
            state.result.name == 'error') {
          sawError = true;
          lastFailureResult = state.result.name;
        }
      }),
    ];${hasTimeout ? '\n    armTimer();' : ''}
    Future<void>.sync(() async {
      try {
$invokeExpr
      } catch (error, stack) {
        sawError = true;
        if (!done.isCompleted) {
          _emit('error', <String, Object?>{
            'testID': id,
            'error': error.toString(),
            'stackTrace': $catchTraceCall,
            'isFailure': false,
          });
        }
      }
    }).then((_) {
      if (!done.isCompleted) done.complete();
    });
    await done.future;${hasTimeout ? '\n    timer?.cancel();' : ''}
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    // Result is not exported by package:test_api/backend.dart; use its name.
    result = cappedRetry
        ? lastFailureResult
        : (${hasTimeout ? "timedOut ? 'error' : " : ''}live.state.result.name);
    final shouldRetry = ${hasTimeout ? 'timedOut || ' : ''}useHostRetryLoop;
    if (!shouldRetry ||
        cappedRetry ||
        result == 'success' ||
        result == 'skipped' ||
        attempt >= resolved.retry) {
      break;
    }
    attempt++;
    _emit('print', <String, Object?>{
      'testID': id,
      'messageType': 'print',
      'message': 'Retry: ' + test.name,
    });
    _emit(${literal(retryEventType)}, <String, Object?>{'testID': id});
  }
  final passed = result == 'success' || result == 'skipped';
  if (!passed) _failed = true;
  _emit('testDone', <String, Object?>{
    'testID': id,
    'result': result == 'skipped' ? 'success' : result,
    'hidden': hidden && passed,
    'skipped': result == 'skipped',
  });
  return passed;
}

Future<void> _runGroup(_Suite suite, Group group, List<Group> parents) async {
  if (_failFast && _failed) return;
  final groups = <Group>[...parents, group];
  final hasRunnable = _hasRunnableTests(group);
  final setUpAll = group.setUpAll;
  if (hasRunnable &&
      setUpAll != null &&
      !await _run(suite, setUpAll, groups, hidden: true)) {
    return;
  }
  $groupEntriesExpr
  for (final entry in entries) {
    if (_failFast && _failed) break;
    if (entry is Group) {
      await _runGroup(suite, entry, groups);
    } else if (entry is Test) {
      await _run(suite, entry, groups);
    }
  }
  final tearDownAll = group.tearDownAll;
  if (hasRunnable && tearDownAll != null) {
    await _run(suite, tearDownAll, groups, hidden: true);
  }
}

$mainHeader
  final platform = SuitePlatform(Runtime.vm);
  final suites = <_Suite>[];
  for (var i = 0; i < _paths.length; i++) {
    final id = _nextId++;
    _emit('suite', <String, Object?>{
      'suite': <String, Object?>{'id': id, 'platform': 'vm', 'path': _paths[i]},
    });
    final body = _mains[i];
    if (body is! Function()) {
      _loadError(id, _paths[i], 'Top-level main() function takes arguments.',
          StackTrace.current);
      continue;
    }
    final declarer = $declarerExpr;
    declarer.setUp(() {
      if (Invoker.current?.closed ?? false) {
        throw const _RetryCapped();
      }
    });
    try {
      await runZoned(() => declarer.declare(() async {
            await (body as dynamic)();
          }), zoneValues: <Symbol, Object?>{#test.declarer: declarer});
      final suite = Suite(declarer.build(), platform, path: _paths[i])
          .filter((test) => _selected(i, test));
      suites.add(_Suite(id, suite));
    } catch (error, stack) {
      _loadError(id, _paths[i], error, stack);
    }
  }
$shuffleSuites  for (final suite in suites) {
    _emit(${literal(planEventType)}, <String, Object?>{
      'suiteID': suite.id,
      'tests': _planned(suite.suite.group),
    });
  }
$runSuitesLoop
  _emit('done', <String, Object?>{});
}
''';
}
