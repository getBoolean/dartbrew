import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/public_api_inventory.dart';
import 'package:release_tools/src/release_check.dart';
import 'package:release_tools/src/upstream.dart';
import 'package:test/test.dart';

void main() {
  group('PublicApiInventory', () {
    test(
      'committed test/conformance/public_api_inventory.json matches toolchain/versions.json',
      () async {
        final inventoryFile = await publicApiInventoryFile();
        final pins = Pins.parse(await (await pinTable()).readAsString());
        final inventory = PublicApiInventory.parse(
          await inventoryFile.readAsString(),
        );
        expect(
          inventory.validateAgainstPin(
            expectedDartVersion: pins.dartVersion,
            expectedDartRevision: pins.dartRevision,
          ),
          isEmpty,
        );
        expect(
          inventory.libraries.map((e) => e.library),
          containsAll(<String>[
            'dart:core',
            'dart:async',
            'dart:collection',
            'dart:convert',
            'dart:math',
            'dart:typed_data',
            'dart:io',
            'dart:isolate',
            'dart:ffi',
            'dart:developer',
            'dart:cli',
            'dart:concurrent',
            'dart:mirrors',
            'dart:html',
          ]),
        );
      },
    );

    test('detects pin version/revision drift and upstream library additions', () {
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
              'notes': 'Core library.',
            },
            {
              'library': 'dart:stale_old',
              'status': 'unsupported-by-design',
              'failure_mode': 'import-time',
              'notes': 'Removed upstream.',
            },
          ],
        }),
      );

      expect(
        inventory.validateAgainstPin(
          expectedDartVersion: '3.15.0',
          expectedDartRevision: 'bbb',
        ),
        [contains('dart_version'), contains('dart_revision')],
      );
      expect(
        inventory.validateAgainstPin(
          expectedDartVersion: '3.14.0-315.3.beta',
          expectedDartRevision: '',
        ),
        [contains('dart_revision')],
      );

      final sdkLibrariesJson = jsonEncode({
        'vm_common': {
          'libraries': {
            '_internal': {'uri': 'internal/internal.dart'},
            'core': {'uri': 'core/core.dart'},
            'new_public': {'uri': 'new_public/new_public.dart'},
          },
        },
      });
      expect(inventory.reconcileWithSdkLibrariesJson(sdkLibrariesJson), [
        contains('dart:new_public is missing'),
        contains('stale library dart:stale_old'),
      ]);

      // Empty libraries.json fails loudly instead of flagging every entry stale.
      expect(
        () => inventory.reconcileWithSdkLibrariesJson('{}'),
        throwsFormatException,
      );
    });

    test('rejects malformed, unsorted, or inconsistent inventory entries', () {
      // Float schema 1.0 throws FormatException (not TypeError).
      expect(
        () => PublicApiInventory.parse(
          '{"schema": 1.0, "dart_version": "3.14.0", "dart_revision": "abc", '
          '"libraries": [{"library": "dart:core", "status": "supported", '
          '"failure_mode": "none", "notes": "ok"}]}',
        ),
        throwsFormatException,
      );

      // Unsorted library entries rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:math',
                'status': 'supported',
                'failure_mode': 'none',
                'notes': 'Math.',
              },
              {
                'library': 'dart:async',
                'status': 'supported',
                'failure_mode': 'none',
                'notes': 'Async.',
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Partial library without unsupported_members is rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:io',
                'status': 'partial',
                'failure_mode': 'call-time',
                'notes': 'Partial.',
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Partial library with import-time failure_mode is rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:io',
                'status': 'partial',
                'failure_mode': 'import-time',
                'notes': 'Partial.',
                'unsupported_members': [
                  {
                    'member': 'Process.run',
                    'failure_mode': 'call-time',
                    'behavior': 'Throws.',
                  },
                ],
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Non-partial library declaring unsupported_members is rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:core',
                'status': 'supported',
                'failure_mode': 'none',
                'notes': 'Core.',
                'unsupported_members': [
                  {
                    'member': 'foo',
                    'failure_mode': 'call-time',
                    'behavior': 'Throws.',
                  },
                ],
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Duplicate unsupported member rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:io',
                'status': 'partial',
                'failure_mode': 'call-time',
                'notes': 'Partial.',
                'unsupported_members': [
                  {
                    'member': 'Process.run',
                    'failure_mode': 'call-time',
                    'behavior': 'Throws.',
                  },
                  {
                    'member': 'Process.run',
                    'failure_mode': 'call-time',
                    'behavior': 'Duplicate.',
                  },
                ],
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Private library name rejected.
      expect(
        () => PublicApiInventory.parse(
          jsonEncode({
            'schema': 1,
            'dart_version': '3.14.0',
            'dart_revision': 'abc',
            'libraries': [
              {
                'library': 'dart:_internal',
                'status': 'supported',
                'failure_mode': 'none',
                'notes': 'Private.',
              },
            ],
          }),
        ),
        throwsFormatException,
      );

      // Malformed JSON errors do not leak raw file contents.
      const secretMarker = 'TOP_SECRET_API_KEY_12345';
      expect(
        () => PublicApiInventory.parse(secretMarker),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            isNot(contains(secretMarker)),
          ),
        ),
      );
      final validInventory = PublicApiInventory.parse(
        jsonEncode({
          'schema': 1,
          'dart_version': '3.14.0',
          'dart_revision': 'abc',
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
      expect(
        () => validInventory.reconcileWithSdkLibrariesJson(secretMarker),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            isNot(contains(secretMarker)),
          ),
        ),
      );
    });

    test('Pins.parse throws FormatException (never TypeError) on bad JSON', () {
      for (final bad in [
        '[]',
        '{}',
        '{"container": null, "dart": {}}',
        '{"container": {"image": "docker.io/devkitpro/devkitarm@sha256:0", '
            '"devkitARM": "r68-1", "libctru": "2.7.0-1", "gcc": "16.1.0"}, '
            '"dart": {"version": "3.14.0"}}',
      ]) {
        expect(() => Pins.parse(bad), throwsFormatException);
      }
    });

    test(
      'run_conformance rejects empty --public-api-inventory with exit 64',
      () async {
        final result = await Process.run(Platform.resolvedExecutable, [
          'run',
          'bin/run_conformance.dart',
          '--environment',
          'host',
          '--dart-sdk',
          Directory.systemTemp.path,
          '--public-api-inventory',
          '',
        ]);
        expect(result.exitCode, 64);
        expect(result.stderr.toString(), contains('--public-api-inventory'));
      },
    );

    test(
      'run_conformance rejects symlinked sdk/lib/libraries.json escaping --dart-sdk',
      () async {
        final temp = Directory.systemTemp.createTempSync('ctr-inv-symlink-');
        addTearDown(() => temp.deleteSync(recursive: true));
        final fakeSdk = Directory(p.join(temp.path, 'sdk_root'))
          ..createSync(recursive: true);
        final outsideSecret = File(p.join(temp.path, 'secret.txt'))
          ..writeAsStringSync('SECRET_TOKEN_SHOULD_NOT_LEAK');
        final sdkLibDir = Directory(p.join(fakeSdk.path, 'sdk', 'lib'))
          ..createSync(recursive: true);
        final symlinkPath = p.join(sdkLibDir.path, 'libraries.json');
        try {
          Link(symlinkPath).createSync(outsideSecret.path);
        } on FileSystemException {
          // Windows without Developer Mode / symlink privilege: skip symlink creation.
          return;
        }
        final inventoryPath = (await publicApiInventoryFile()).path;
        final result = await Process.run(Platform.resolvedExecutable, [
          'run',
          'bin/run_conformance.dart',
          '--environment',
          'host',
          '--dart-sdk',
          fakeSdk.path,
          '--public-api-inventory',
          inventoryPath,
        ]);
        expect(result.exitCode, 65);
        expect(result.stderr.toString(), contains('outside --dart-sdk root'));
        expect(
          result.stderr.toString(),
          isNot(contains('SECRET_TOKEN_SHOULD_NOT_LEAK')),
        );
      },
    );
  });
}
