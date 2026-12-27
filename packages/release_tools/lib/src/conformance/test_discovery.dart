import 'dart:io';

import 'package:path/path.dart' as p;

import 'bounded_file.dart';
import 'models.dart';

final RegExp _vmOptionsPattern = RegExp(r'^//\s*VMOptions=(.*)$');
final RegExp _sharedOptionsPattern = RegExp(r'^//\s*SharedOptions=(.*)$');
final RegExp _environmentPattern = RegExp(r'^//\s*Environment=(.*)$');
final RegExp _requirementsPattern = RegExp(r'^//\s*Requirements=(.*)$');
final RegExp _otherResourcesPattern = RegExp(r'^//\s*OtherResources=(.*)$');
final RegExp _multitestPattern = RegExp(r'//#\s*[A-Za-z0-9_/-]+\s*:');
final RegExp _staticErrorPattern = RegExp(
  r'//\s*\[(?:cfe|analyzer|error line \d+|error column \d+)\]',
);

/// VM flags that alter runtime/language semantics rather than JIT tuning.
bool _isSemanticVmOption(String flag) {
  final lower = flag.toLowerCase();
  if (lower.startsWith('-d') && flag.length > 2) return true;
  if (lower == '--enable-asserts' || lower == '--enable_asserts') return true;
  if (lower.startsWith('--define=') || lower == '--define') return true;
  if (lower.startsWith('--enable-experiment=')) return true;
  if (lower.startsWith('--observe') ||
      lower.startsWith('--pause-isolates') ||
      lower.startsWith('--sound-null-safety') ||
      lower.startsWith('--no-sound-null-safety') ||
      lower.startsWith('--packages=') ||
      lower.startsWith('--dart-dev') ||
      lower.startsWith('--experimental-')) {
    return true;
  }
  return false;
}

/// Discovers `*_test.dart` files under [suites] inside `<dartSdk>/tests/`.
///
/// Every discovered file is returned as a [TestCase] with an explicit
/// [TestDisposition]; nothing is silently dropped. Results are sorted
/// deterministically by [TestCase.id].
Future<List<TestCase>> discoverConformanceTests({
  required Directory dartSdk,
  required List<String> suites,
}) async {
  if (!await dartSdk.exists()) {
    throw FileSystemException('Dart SDK directory not found', dartSdk.path);
  }
  final canonicalSdk = await dartSdk.resolveSymbolicLinks();
  final testsRoot = Directory(p.join(canonicalSdk, 'tests'));
  if (!await testsRoot.exists()) {
    throw FileSystemException(
      'Dart SDK tests directory not found',
      testsRoot.path,
    );
  }
  final canonicalTestsRoot = await testsRoot.resolveSymbolicLinks();
  if (!isWithinDirectory(canonicalSdk, canonicalTestsRoot)) {
    throw FormatException(
      'Dart SDK tests directory escapes SDK root: $canonicalTestsRoot',
    );
  }
  final discovered = <String, TestCase>{};

  for (final rawSuite in suites) {
    final suite = normalizeSuiteName(rawSuite);
    final suiteDir = Directory(p.join(canonicalTestsRoot, suite));
    if (!await suiteDir.exists()) {
      throw FileSystemException('Conformance suite not found', suiteDir.path);
    }
    final canonicalSuite = await suiteDir.resolveSymbolicLinks();
    if (!isWithinDirectory(canonicalTestsRoot, canonicalSuite)) {
      throw FormatException(
        'Suite "$suite" escapes tests root: $canonicalSuite',
      );
    }

    await for (final entity in Directory(
      canonicalSuite,
    ).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final baseName = p.basename(entity.path);
      if (!baseName.endsWith('_test.dart')) continue;

      final resolvedFile = await entity.resolveSymbolicLinks();
      if (!isWithinDirectory(canonicalTestsRoot, resolvedFile)) {
        throw FormatException(
          'Test file escapes tests root: ${entity.path} -> $resolvedFile',
        );
      }
      final relativePath = p.posix.normalize(
        p
            .relative(resolvedFile, from: canonicalTestsRoot)
            .replaceAll('\\', '/'),
      );
      final id = relativePath.substring(
        0,
        relativePath.length - '.dart'.length,
      );
      if (discovered.containsKey(id)) continue;

      final source = await readBoundedTextFile(
        File(resolvedFile),
        maxBytes: maxUpstreamSourceFileBytes,
        allowMalformedUtf8: true,
      );
      discovered[id] = classifyTestSource(
        id: id,
        suite: suite,
        relativePath: relativePath,
        absolutePath: resolvedFile,
        source: source,
      );
    }
  }

  final sorted = discovered.values.toList()
    ..sort((a, b) => a.id.compareTo(b.id));
  return List<TestCase>.unmodifiable(sorted);
}

/// Parses upstream test directives from [source] and assigns an explicit
/// [TestDisposition] without dropping any discovered file.
TestCase classifyTestSource({
  required String id,
  required String suite,
  required String relativePath,
  required String absolutePath,
  required String source,
}) {
  final vmOptions = <String>[];
  final sharedOptions = <String>[];
  final environments = <String>[];
  final requirements = <String>[];
  final otherResources = <String>[];
  var isMultitest = false;
  var isStaticErrorTest = false;
  var hasDefaultVmOptionsLine = false;

  for (final rawLine in source.split('\n')) {
    final line = rawLine.replaceFirst('\r', '');
    final trimmed = line.trim();

    if (_multitestPattern.hasMatch(line)) {
      isMultitest = true;
    }
    if (_staticErrorPattern.hasMatch(line)) {
      isStaticErrorTest = true;
    }

    if (!trimmed.startsWith('//')) continue;

    final vmMatch = _vmOptionsPattern.firstMatch(trimmed);
    if (vmMatch != null) {
      final value = vmMatch.group(1)!.trim();
      if (value.isEmpty) {
        hasDefaultVmOptionsLine = true;
      } else {
        vmOptions.add(value);
      }
      continue;
    }
    final sharedMatch = _sharedOptionsPattern.firstMatch(trimmed);
    if (sharedMatch != null) {
      final value = sharedMatch.group(1)!.trim();
      if (value.isNotEmpty) sharedOptions.add(value);
      continue;
    }
    final envMatch = _environmentPattern.firstMatch(trimmed);
    if (envMatch != null) {
      final value = envMatch.group(1)!.trim();
      if (value.isNotEmpty) environments.add(value);
      continue;
    }
    final reqMatch = _requirementsPattern.firstMatch(trimmed);
    if (reqMatch != null) {
      final value = reqMatch.group(1)!.trim();
      if (value.isNotEmpty) requirements.add(value);
      continue;
    }
    final resMatch = _otherResourcesPattern.firstMatch(trimmed);
    if (resMatch != null) {
      final value = resMatch.group(1)!.trim();
      if (value.isNotEmpty) otherResources.add(value);
      continue;
    }
  }

  TestDisposition disposition = TestDisposition.runnable;
  String? reason;

  if (isStaticErrorTest) {
    disposition = TestDisposition.staticErrorTest;
    reason = 'Static compile-time error test (// [cfe] / // [analyzer])';
  } else if (isMultitest) {
    disposition = TestDisposition.multitest;
    reason = 'Multitest syntax (//#) requires upstream multitest expander';
  } else if (otherResources.isNotEmpty) {
    disposition = TestDisposition.unsupportedDirective;
    reason = 'Requires OtherResources: ${otherResources.join(', ')}';
  } else if (environments.isNotEmpty) {
    disposition = TestDisposition.unsupportedDirective;
    reason = 'Requires Environment: ${environments.join(', ')}';
  } else if (requirements.isNotEmpty) {
    disposition = TestDisposition.unsupportedDirective;
    reason = 'Requires Requirements: ${requirements.join(', ')}';
  } else if (sharedOptions.isNotEmpty) {
    disposition = TestDisposition.unsupportedDirective;
    reason = 'Requires SharedOptions: ${sharedOptions.join(', ')}';
  } else if (vmOptions.isNotEmpty && !hasDefaultVmOptionsLine) {
    // Each `// VMOptions=` line defines an independent VM invocation variant;
    // the test is runnable with default flags as long as at least one line
    // contains no semantic-changing flags.
    var hasNonSemanticVariant = false;
    final semanticFlags = <String>[];
    for (final line in vmOptions) {
      final lineSemanticFlags = <String>[];
      for (final token in line.split(RegExp(r'\s+'))) {
        if (token.isNotEmpty && _isSemanticVmOption(token)) {
          lineSemanticFlags.add(token);
        }
      }
      if (lineSemanticFlags.isEmpty) {
        hasNonSemanticVariant = true;
        break;
      }
      semanticFlags.addAll(lineSemanticFlags);
    }
    if (!hasNonSemanticVariant && semanticFlags.isNotEmpty) {
      disposition = TestDisposition.unsupportedDirective;
      reason = 'Requires semantic VMOptions: ${semanticFlags.join(' ')}';
    }
  }

  return TestCase(
    id: id,
    suite: suite,
    relativePath: relativePath,
    absolutePath: absolutePath,
    disposition: disposition,
    dispositionReason: reason,
    vmOptions: List<String>.unmodifiable(vmOptions),
    sharedOptions: List<String>.unmodifiable(sharedOptions),
    environments: List<String>.unmodifiable(environments),
    requirements: List<String>.unmodifiable(requirements),
    otherResources: List<String>.unmodifiable(otherResources),
    requiresOwnApp: isMultitest,
    isStaticErrorTest: isStaticErrorTest,
  );
}
