import 'dart:convert';

/// Support disposition for a public `dart:*` SDK library on CTR.
enum LibraryDisposition {
  supported('supported'),
  partial('partial'),
  unsupportedByDesign('unsupported-by-design'),
  outOfScope('out-of-scope');

  final String wireName;
  const LibraryDisposition(this.wireName);

  static LibraryDisposition? tryParse(String raw) {
    for (final value in values) {
      if (value.wireName == raw) return value;
    }
    return null;
  }
}

/// How an unsupported or partially supported library surfaces on CTR.
enum LibraryFailureMode {
  none('none'),
  importTime('import-time'),
  callTime('call-time');

  final String wireName;
  const LibraryFailureMode(this.wireName);

  static LibraryFailureMode? tryParse(String raw) {
    for (final value in values) {
      if (value.wireName == raw) return value;
    }
    return null;
  }
}

/// One affected member or member family of a partially supported library.
final class UnsupportedMemberEntry {
  final String member;
  final LibraryFailureMode failureMode;
  final String behavior;

  const UnsupportedMemberEntry({
    required this.member,
    required this.failureMode,
    required this.behavior,
  });

  factory UnsupportedMemberEntry.fromJson(
    Object? raw, {
    required String libraryName,
    required int index,
  }) {
    if (raw is! Map<String, Object?>) {
      throw FormatException(
        '$libraryName.unsupported_members[$index] must be a JSON object.',
      );
    }
    final member = _requireNonEmptyString(
      raw['member'],
      '$libraryName.unsupported_members[$index].member',
    );
    final rawMode = _requireNonEmptyString(
      raw['failure_mode'],
      '$libraryName.unsupported_members[$index].failure_mode',
    );
    final failureMode = LibraryFailureMode.tryParse(rawMode);
    if (failureMode == null || failureMode == LibraryFailureMode.none) {
      throw FormatException(
        'Invalid failure_mode "$rawMode" for '
        '$libraryName.unsupported_members[$index].',
      );
    }
    final behavior = _requireNonEmptyString(
      raw['behavior'],
      '$libraryName.unsupported_members[$index].behavior',
    );
    return UnsupportedMemberEntry(
      member: member,
      failureMode: failureMode,
      behavior: behavior,
    );
  }
}

/// Disposition record for one public `dart:*` library.
final class PublicLibraryEntry {
  static final _libraryNamePattern = RegExp(r'^dart:[a-z][a-z0-9_]*$');

  final String library;
  final LibraryDisposition status;
  final LibraryFailureMode failureMode;
  final String notes;
  final List<UnsupportedMemberEntry> unsupportedMembers;

  const PublicLibraryEntry({
    required this.library,
    required this.status,
    required this.failureMode,
    required this.notes,
    this.unsupportedMembers = const [],
  });

  factory PublicLibraryEntry.fromJson(Object? raw, {required int index}) {
    if (raw is! Map<String, Object?>) {
      throw FormatException('Library entry #$index must be a JSON object.');
    }
    final name = _requireNonEmptyString(
      raw['library'],
      'libraries[$index].library',
    );
    if (!_libraryNamePattern.hasMatch(name)) {
      throw FormatException(
        'Invalid public library name "$name" (expected dart:<public_name>).',
      );
    }
    final rawStatus = _requireNonEmptyString(raw['status'], '$name.status');
    final status = LibraryDisposition.tryParse(rawStatus);
    if (status == null) {
      throw FormatException('Unknown status "$rawStatus" for $name.');
    }
    final rawMode = _requireNonEmptyString(
      raw['failure_mode'],
      '$name.failure_mode',
    );
    final failureMode = LibraryFailureMode.tryParse(rawMode);
    if (failureMode == null) {
      throw FormatException('Unknown failure_mode "$rawMode" for $name.');
    }
    if (status == LibraryDisposition.supported &&
        failureMode != LibraryFailureMode.none) {
      throw FormatException(
        'Supported library $name must have failure_mode "none".',
      );
    }
    if (status != LibraryDisposition.supported &&
        failureMode == LibraryFailureMode.none) {
      throw FormatException(
        'Non-supported library $name must declare "import-time" or '
        '"call-time" failure_mode.',
      );
    }
    if (status == LibraryDisposition.partial &&
        failureMode != LibraryFailureMode.callTime) {
      throw FormatException(
        'Partially supported library $name must declare failure_mode '
        '"call-time".',
      );
    }
    final notes = _requireNonEmptyString(raw['notes'], '$name.notes');
    final rawMembers = raw['unsupported_members'];
    final members = <UnsupportedMemberEntry>[];
    if (rawMembers != null) {
      if (status != LibraryDisposition.partial) {
        throw FormatException(
          'Only partially supported libraries may declare unsupported_members '
          '($name has status "${status.wireName}").',
        );
      }
      if (rawMembers is! List<Object?>) {
        throw FormatException('$name.unsupported_members must be a list.');
      }
      final seenMembers = <String>{};
      for (
        var memberIndex = 0;
        memberIndex < rawMembers.length;
        memberIndex++
      ) {
        final entry = UnsupportedMemberEntry.fromJson(
          rawMembers[memberIndex],
          libraryName: name,
          index: memberIndex,
        );
        if (!seenMembers.add(entry.member)) {
          throw FormatException(
            'Duplicate unsupported member "${entry.member}" in $name.',
          );
        }
        members.add(entry);
      }
    }
    if (status == LibraryDisposition.partial && members.isEmpty) {
      throw FormatException(
        'Partially supported library $name must list affected '
        'unsupported_members.',
      );
    }
    return PublicLibraryEntry(
      library: name,
      status: status,
      failureMode: failureMode,
      notes: notes,
      unsupportedMembers: List.unmodifiable(members),
    );
  }
}

/// Pinned public Dart SDK library inventory (`test/conformance/public_api_inventory.json`).
final class PublicApiInventory {
  final int schema;
  final String dartVersion;
  final String dartRevision;
  final List<PublicLibraryEntry> libraries;

  const PublicApiInventory({
    required this.schema,
    required this.dartVersion,
    required this.dartRevision,
    required this.libraries,
  });

  /// Parses and validates [jsonSource].
  ///
  /// Throws [FormatException] on schema violations, duplicate or unsorted
  /// library entries, invalid dispositions/failure modes, missing notes, or
  /// malformed `unsupported_members`.
  factory PublicApiInventory.parse(String jsonSource) {
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonSource);
    } on FormatException catch (error) {
      throw FormatException(
        'Invalid public API inventory JSON: ${error.message}',
      );
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException(
        'Public API inventory root must be a JSON object.',
      );
    }
    final schema = decoded['schema'];
    if (schema is! int || schema != 1) {
      throw FormatException(
        'Unsupported public API inventory schema: $schema (expected integer 1).',
      );
    }
    final dartVersion = _requireNonEmptyString(
      decoded['dart_version'],
      'dart_version',
    );
    final dartRevision = _requireNonEmptyString(
      decoded['dart_revision'],
      'dart_revision',
    );
    final rawLibraries = decoded['libraries'];
    if (rawLibraries is! List<Object?> || rawLibraries.isEmpty) {
      throw const FormatException(
        'Public API inventory must contain a non-empty "libraries" list.',
      );
    }
    final entries = <PublicLibraryEntry>[];
    String? previousName;
    for (var i = 0; i < rawLibraries.length; i++) {
      final entry = PublicLibraryEntry.fromJson(rawLibraries[i], index: i);
      if (previousName != null) {
        final order = entry.library.compareTo(previousName);
        if (order == 0) {
          throw FormatException('Duplicate library entry "${entry.library}".');
        }
        if (order < 0) {
          throw FormatException(
            'Library entries must be sorted in ascending order: '
            '"${entry.library}" follows "$previousName".',
          );
        }
      }
      previousName = entry.library;
      entries.add(entry);
    }
    return PublicApiInventory(
      schema: schema,
      dartVersion: dartVersion,
      dartRevision: dartRevision,
      libraries: List.unmodifiable(entries),
    );
  }

  /// Returns problems when this inventory's pinned Dart version or revision
  /// does not match [expectedDartVersion] / [expectedDartRevision].
  List<String> validateAgainstPin({
    required String expectedDartVersion,
    required String expectedDartRevision,
  }) {
    final problems = <String>[];
    if (dartVersion != expectedDartVersion) {
      problems.add(
        'public API inventory dart_version ($dartVersion) differs from '
        'toolchain/versions.json ($expectedDartVersion)',
      );
    }
    if (expectedDartRevision.trim().isEmpty ||
        dartRevision != expectedDartRevision) {
      problems.add(
        'public API inventory dart_revision ($dartRevision) differs from '
        'toolchain/versions.json ($expectedDartRevision)',
      );
    }
    return problems;
  }

  /// Extracts all public `dart:*` library names from a Dart SDK
  /// `sdk/lib/libraries.json` document and returns any missing or stale
  /// inventory entries.
  List<String> reconcileWithSdkLibrariesJson(String librariesJsonSource) {
    final Object? decoded;
    try {
      decoded = jsonDecode(librariesJsonSource);
    } on FormatException catch (error) {
      throw FormatException('Invalid SDK libraries.json: ${error.message}');
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('SDK libraries.json must be a JSON object.');
    }
    final upstreamPublic = <String>{};
    for (final targetValue in decoded.values) {
      if (targetValue is! Map<String, Object?>) continue;
      final targetLibraries = targetValue['libraries'];
      if (targetLibraries is! Map<String, Object?>) continue;
      for (final libraryName in targetLibraries.keys) {
        if (libraryName.startsWith('_')) continue;
        upstreamPublic.add('dart:$libraryName');
      }
    }
    if (upstreamPublic.isEmpty) {
      throw const FormatException(
        'SDK libraries.json contains no public libraries.',
      );
    }
    final recorded = {for (final entry in libraries) entry.library};
    final missing = upstreamPublic.difference(recorded).toList()..sort();
    final stale = recorded.difference(upstreamPublic).toList()..sort();
    return [
      for (final libraryName in missing)
        'public SDK library $libraryName is missing a disposition in '
            'public_api_inventory.json',
      for (final libraryName in stale)
        'public_api_inventory.json contains stale library $libraryName not '
            'present in SDK libraries.json',
    ];
  }
}

String _requireNonEmptyString(Object? value, String field) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException(
      'Public API inventory field "$field" must be a non-empty string.',
    );
  }
  return value.trim();
}
