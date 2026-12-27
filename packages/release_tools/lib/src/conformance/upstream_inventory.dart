import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/native_build.dart'
    show ctrDebugInfoOption, supportsCtrVmOption;
import 'package:path/path.dart' as p;

import 'bounded_file.dart';
import 'models.dart';

typedef JsonObject = Map<String, Object?>;

/// Generated with the pinned SDK's TestFile parser for CTR ARM on Linux.
/// Each digest covers IDs, sources, input files, options and expectations.
/// An edited or truncated inventory must never be used as its own denominator.
const pinnedSuiteDigests = {
  ConformanceMode.aot:
      '4ad4e74db557a066e554df89367bb468f52f403e9a0750c7dcd8d194ee230391',
  ConformanceMode.jit:
      '963b3bc1387f404a166824eecfcb91d6ba085727c24a0a6e9896629464d28fee',
};
const pinnedIlCaseCount = 49;
const pinnedDartRevision = 'f6300bc9c8d2015d2865687987728885cd32277f';
const pinnedCo19Revision = 'cc7dba79dcc0d4fd08b18def0bbb43c7de7f6003';
const requiredSuites = {
  'corelib',
  'language',
  'lib',
  'standalone/io',
  'ffi',
  'vm/dart',
  'co19',
};

final class UpstreamInventory {
  final ConformanceMode mode;
  final String digest;
  final Map<String, UpstreamCase> cases;
  const UpstreamInventory._(this.mode, this.digest, this.cases);

  /// Compile-negative cases have their own producer report. Every other ID
  /// must have a disposition here, even if the pinned SDK skips it.
  List<TestCase> runtimeCases(Directory root, List<String> selectors) {
    final selected = <TestCase>[];
    bool matches(String id, String selector) =>
        id == selector || id.startsWith('$selector/');
    for (final test in cases.values) {
      if (test.kind == 'compileError' ||
          !selectors.any((s) => matches(test.id, s))) {
        continue;
      }
      selected.add(test.asRuntimeTest(root, loadResources: true));
    }
    for (final suite in selectors) {
      if (!selected.any((t) => matches(t.id, suite))) {
        throw FormatException('No cases in pinned suite $suite');
      }
    }
    return selected;
  }

  static Future<UpstreamInventory> read(File file, ConformanceMode mode) async {
    final text = await readBoundedTextFile(
      file,
      maxBytes: 64 * 1024 * 1024,
      compressed: file.path.endsWith('.gz'),
    );
    final digest = sha256.convert(utf8.encode(text)).toString();
    if (digest != pinnedSuiteDigests[mode]) {
      throw FormatException(
        'Unexpected ${mode.name} upstream inventory digest $digest',
      );
    }
    final data = jsonDecode(text) as JsonObject;
    if (data['schema'] != 1 ||
        data['sdkRevision'] != pinnedDartRevision ||
        data['co19Revision'] != pinnedCo19Revision ||
        data['assertions'] != true ||
        data['architecture'] != 'arm' ||
        data['system'] != 'ctr' ||
        data['mode'] != mode.name) {
      throw const FormatException('Incompatible upstream inventory');
    }
    final byId = <String, UpstreamCase>{};
    final present = <String>{};
    for (final raw in (data['cases']! as List).cast<JsonObject>()) {
      final test = UpstreamCase(raw);
      if (!requiredSuites.contains(test.suite) ||
          !test.id.startsWith('${test.suite}/') ||
          byId.containsKey(test.id)) {
        throw FormatException('Duplicate or invalid upstream case ${test.id}');
      }
      present.add(test.suite);
      byId[test.id] = test;
    }
    if (!present.containsAll(requiredSuites)) {
      throw FormatException(
        'Missing upstream suites ${requiredSuites.difference(present)}',
      );
    }
    return UpstreamInventory._(mode, digest, Map.unmodifiable(byId));
  }
}

final class UpstreamCase {
  final JsonObject data;
  const UpstreamCase(this.data);

  String get id => data['id']! as String;
  String get suite => data['suite']! as String;
  String get path => data['path']! as String;
  String get kind => data['kind']! as String;
  bool get requiresIl =>
      data['requiresIL'] == true && upstreamExclusion == null;
  List<String> values(String key) =>
      (data[key] as List?)?.cast<String>() ?? const [];

  /// Scope exceptions to the variants which declare the dependency.
  Iterable<String> get fixtureSelectors sync* {
    for (final name in values('sharedObjects')) {
      yield '@shared-object/$name';
    }
    for (final flag in values('vmOptions')) {
      yield '@vm-option/${flag.replaceAll('_', '-')}';
    }
  }

  List<JsonObject> get cfeErrors => (data['diagnostics'] as List? ?? const [])
      .cast<JsonObject>()
      .where((d) => d['source'] == 'cfe' && d['warning'] == false)
      .toList();

  File verifiedSource(Directory sdk) {
    final root = sdk.resolveSymbolicLinksSync();
    final file = File(p.join(root, p.joinAll(p.posix.split(path))));
    final resolved = file.resolveSymbolicLinksSync();
    final resolvedFile = File(resolved);
    if (!isWithinDirectory(root, resolved) ||
        sha256RegularFileSync(resolvedFile) != data['sourceSha256']) {
      throw FormatException('Moved or changed upstream source for $id');
    }
    return resolvedFile;
  }

  String? get upstreamExclusion {
    if (kind == 'otherFrontEnd') {
      return 'Static expectations target another front end';
    }
    final states = values(
      'expected',
    ).where((e) => e.startsWith('Skip')).toList();
    return states.isEmpty ? null : 'Pinned SDK status ${states.join(', ')}';
  }

  /// Read the original file's siblings even for an expanded multitest.
  /// Never let a fixture or symlink copy unrelated host files into an app.
  Map<String, String> _readResources(Directory sdk) {
    final names = values('resources');
    if (names.isEmpty) return const {};
    final hashes = data['resourceSha256']! as JsonObject;
    final root = sdk.resolveSymbolicLinksSync();
    final origin = p.posix.dirname(data['origin']! as String);
    final resources = <String, String>{};
    for (final name in names) {
      final file = File(
        p.join(root, p.joinAll(p.posix.split('$origin/$name'))),
      );
      final resolved = file.resolveSymbolicLinksSync();
      if (!isWithinDirectory(root, resolved)) {
        throw FormatException('Resource outside the SDK for $id: $name');
      }
      // Resources stay capped at defaultMaxTextFileBytes (4 MiB) because they
      // are base64-embedded into generated device batch source.
      final bytes = readBoundedBytesSync(File(resolved));
      if (sha256.convert(bytes).toString() != hashes[name]) {
        throw FormatException('Changed resource for $id: $name');
      }
      resources[name] = base64.encode(bytes);
    }
    return resources;
  }

  TestCase asRuntimeTest(Directory root, {bool loadResources = false}) {
    if (kind == 'compileError') throw ArgumentError('Compile-only case $id');
    final vmOptions = values('vmOptions');
    // These programs finish successfully only by calling dart:io exit(0).
    // Keep this list tied to the pinned inventory, never to a source regex.
    final exitsProcess = const {
      'co19/LibTest/io/exit/exit_A01_t03',
      'lib/isolate/regress_34752_test/0',
      'lib/isolate/regress_34752_test/1',
      'standalone/io/exit_works_with_blocked_isolate_test',
      'standalone/io/file_leak_test',
      'vm/dart/isolates/many_isolates_blocked_at_sleep_test',
    }.contains(id);
    final knownCrash = values('expected').contains('Crash');
    final environment = data['environment'];
    final sanitizerSettings =
        environment is JsonObject &&
        environment.isNotEmpty &&
        environment.keys.every(
          const {
            'ASAN_OPTIONS',
            'LSAN_OPTIONS',
            'MSAN_OPTIONS',
            'TSAN_OPTIONS',
          }.contains,
        );
    // SDK configuration.dart uses --ignore-unrecognized-flags. Do not
    // enable that switch globally on CTR. Only recognize these legacy
    // switches from the pinned suite, and expose the mapping in the report.
    final handled = [
      if (vmOptions.contains(ctrDebugInfoOption))
        'debug.so (AOT debug data staged alongside the app, absent in JIT)',
      for (final option in [...vmOptions, ...values('sharedOptions')])
        if (_launcherNote(option) case final String note) '$option ($note)',
      if (values('requirements').contains('checked-implicit-downcasts'))
        'checked-implicit-downcasts (checked by the Dart VM)',
      if (sanitizerSettings)
        '$environment (no sanitizers linked into the release runtime)',
      if (exitsProcess) 'isolated process exit(0) test',
      if (knownCrash)
        'pinned SDK status Crash (isolated run, normal completion required)',
    ];
    final unsupported = <String>[
      for (final key in const ['sharedObjects', 'packages'])
        if (data.containsKey(key)) '$key=${data[key]}',
      for (final item in values('requirements'))
        if (item != 'checked-implicit-downcasts') 'requirement=$item',
      if (environment != null && !sanitizerSettings) 'environment=$environment',
      for (final name in values('resources'))
        if (!isFixturePath(name) || data['resourceSha256'] is! JsonObject)
          'unverified resource $name',
      for (final option in vmOptions)
        if (!supportsCtrVmOption(option) &&
            !isAssertionOption(option) &&
            !isUserDefine(option) &&
            _launcherNote(option) == null)
          option,
      for (final option in values('sharedOptions'))
        if (!isUserDefine(option) &&
            !isAssertionOption(option) &&
            _launcherNote(option) == null)
          option,
      if (kind == 'crash') 'expected process crash',
    ];
    final skip = upstreamExclusion;
    return TestCase(
      id: id,
      suite: suite,
      relativePath: path,
      absolutePath: p.join(root.path, p.joinAll(p.posix.split(path))),
      disposition: skip != null
          ? TestDisposition.upstreamExcluded
          : unsupported.isNotEmpty
          ? TestDisposition.unsupportedDirective
          : TestDisposition.runnable,
      dispositionReason:
          skip ??
          (unsupported.isNotEmpty
              ? 'Requires ${unsupported.join(', ')}'
              : handled.isEmpty
              ? null
              : 'SDK options: ${handled.join(', ')}'),
      vmOptions: vmOptions.where(supportsCtrVmOption).toList(),
      sharedOptions: [
        ...vmOptions.where(isUserDefine),
        ...values('sharedOptions').where(isUserDefine),
        if (values('experiments').isNotEmpty)
          '--enable-experiment=${values('experiments').join(',')}',
      ],
      enableAsserts:
          [
            ...vmOptions,
            ...values('sharedOptions'),
          ].where(isAssertionOption).lastOrNull?.replaceAll('_', '-') !=
          '--no-enable-asserts',
      dartOptions: values('dartOptions'),
      resourceData: loadResources && skip == null && unsupported.isEmpty
          ? _readResources(root)
          : const {},
      isMultitest: data.containsKey('multitest'),
      requiresOwnApp: knownCrash || exitsProcess,
      expectsExitZero: exitsProcess,
      expectsRuntimeError: kind == 'runtimeError',
    );
  }
}

// The SDK runner passes --ignore-unrecognized-flags (configuration.dart).
// Mirror that behavior only for the specific inert switches in this pin.
// A new option or value must still fail discovery until it is checked.
String? _launcherNote(String option) {
  if (option == '-Ddart.library.io.force_staggered_ipv6_lookup=true') {
    // The pinned socket_patch.dart calls staggeredLookup directly. This
    // legacy define is no longer read. Keep dart.library.* reserved.
    return 'staggeredLookup is already used by the pinned SDK';
  }
  final name = option.replaceAll('_', '-');
  return switch (name) {
    '--disable-dart-dev' => 'CTR launches the VM directly',
    '--enable-type-checks' ||
    '--fatal-type-errors' => 'obsolete, Dart 3 type checks are mandatory',
    '--reify-generic-functions' => 'obsolete, Dart 3 reifies generic functions',
    '--no-check-function-fingerprints' =>
      'the fingerprint check only exists in debug JIT builds',
    '--keep-class-names-implementing=Exception' ||
    '--keep-class-names-implementing=Error' =>
      'the native VM keeps the original class names without obfuscation',
    '--pointer-cage=true' ||
    '--pointer-cage=false' => 'pointer compression is absent on ARM32',
    '--use-internal-hash-map' ||
    '--regexp-backtrack-stack-size-kb=512' ||
    '--stress-write-barrier-elimination' ||
    '--load-deferred-eagerly' ||
    '--no-constant-propagation' ||
    '--unbox-numeric-fields' ||
    '--async-igoto-threshold=-1' ||
    '--async-igoto-threshold=0' ||
    '--async-igoto-threshold=1' ||
    '--async-igoto-threshold=10' ||
    '--async-igoto-threshold=1000' =>
      'unrecognized in the pinned VM, ignored by the SDK test runner',
    _ when name.startsWith('---') && supportsCtrVmOption(name.substring(1)) =>
      'extra leading dash in the source, ignored by the SDK test runner',
    _ => null,
  };
}

bool isAssertionOption(String option) => const {
  '--enable-asserts',
  '--no-enable-asserts',
}.contains(option.replaceAll('_', '-'));

bool isUserDefine(String option) =>
    RegExp(r'^(?:-D|--define=)(?!dart\.)[^=\s]+=').hasMatch(option);

/// Match IDs across shards and transports. Counts cannot detect a missing
/// suite replaced with duplicates from a different shard.
List<String> reconcileIds(
  Iterable<String> expected,
  Iterable<String> observed,
) {
  final remaining = expected.toSet();
  final seen = <String>{};
  final problems = <String>[];
  for (final id in observed) {
    if (!seen.add(id)) {
      problems.add('Duplicate result $id');
    } else if (!remaining.remove(id)) {
      problems.add('Unknown result $id');
    }
  }
  if (remaining.isNotEmpty) {
    problems.add(
      'Missing ${remaining.length} results including ${remaining.take(5).join(', ')}',
    );
  }
  return problems;
}
