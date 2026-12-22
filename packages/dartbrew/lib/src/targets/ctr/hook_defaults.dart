import '../../sdk/sdk.dart';

/// Default CTR `package:hooks` settings for a known pub package.
final class CtrHookDefault {
  /// Default `user_defines` supplied when the application's `pubspec.yaml`
  /// does not override them.
  final Map<String, Object?> Function(NativeSdk sdk) userDefines;

  /// Human-readable guidance shown if a package's hook produces a non-CTR
  /// prebuilt library.
  final String sourceBuildHint;

  const CtrHookDefault({
    required this.userDefines,
    required this.sourceBuildHint,
  });
}

/// Sealed SDK path for the bundled SQLite amalgamation source when shipped.
const ctrBundledSqlite3SourceAsset = 'hook-sources/sqlite3/sqlite3.c';

/// Declarative table of CTR `package:hooks` defaults keyed by package name.
///
/// Project settings under `hooks.user_defines.<package>` in `pubspec.yaml`
/// always take precedence over entries in this table.
final ctrHookDefaults = <String, CtrHookDefault>{
  'sqlite3': CtrHookDefault(
    userDefines: (sdk) => {
      'source': 'source',
      if (sdk.manifest.files.containsKey(ctrBundledSqlite3SourceAsset))
        'path': sdk.asset(ctrBundledSqlite3SourceAsset),
    },
    sourceBuildHint:
        'Configure `hooks.user_defines.sqlite3.source: source` in pubspec.yaml '
        'so sqlite3 compiles from C source with devkitARM instead of '
        'downloading a host prebuilt.',
  ),
};

/// Resolves the effective `user_defines` map for [packageName], merging any
/// CTR default from [ctrHookDefaults] under [projectOverrides] (which wins on
/// every key, and suppresses the default entirely if the user supplies their
/// own map for [packageName]).
Map<String, Object?> resolveHookUserDefines({
  required String packageName,
  required NativeSdk sdk,
  required Map<String, Map<String, Object?>> projectOverrides,
}) {
  final override = projectOverrides[packageName];
  if (override != null) {
    return Map<String, Object?>.unmodifiable(override);
  }
  final entry = ctrHookDefaults[packageName];
  if (entry == null) return const {};
  return Map<String, Object?>.unmodifiable(entry.userDefines(sdk));
}
