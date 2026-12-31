import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/release_check.dart';
import 'package:test/test.dart';

import '../support/test_folder.dart';

void main() {
  final sdkCheckout = Platform.environment['CTR_SDK_CHECKOUT'];
  final hasSdk = sdkCheckout != null && sdkCheckout.isNotEmpty;
  final skipReason = hasSdk
      ? false
      : 'Set CTR_SDK_CHECKOUT=<patched-sdk> to run SDK-internal toolchain script tests';

  group('SDK-internal toolchain scripts', skip: skipReason, () {
    late String repoRoot;
    late String packageConfig;

    setUpAll(() async {
      repoRoot = await repositoryRoot();
      packageConfig = p.join(sdkCheckout!, '.dart_tool', 'package_config.json');
    });

    Future<ProcessResult> runHarness(
      Directory work,
      String name,
      String source, {
      List<String> args = const [],
      String? workingDirectory,
    }) async {
      final script = File(p.join(work.path, '$name.dart'))
        ..writeAsStringSync(source);
      return Process.run(Platform.resolvedExecutable, [
        '--packages=$packageConfig',
        script.path,
        ...args,
      ], workingDirectory: workingDirectory ?? work.path);
    }

    test(
      'native_kernel helpers load components, verify retained hooks, and '
      'extract @Native symbols across top-level, static, and assetId',
      () async {
        final work = testFolder('toolchain-native-kernel-');
        final nativeKernelUri = Uri.file(
          p.join(repoRoot, 'toolchain', 'native_kernel.dart'),
        ).toString();
        final result = await runHarness(
          work,
          'native_kernel_harness',
          '''
import 'dart:convert';
import 'dart:io';

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_to_binary.dart';
import '$nativeKernelUri';

void main(List<String> args) async {
  final outPath = args.single;
  final ctrUri = Uri.parse('dart:_ctr');
  final ctrLib = Library(ctrUri, fileUri: ctrUri);
  ctrLib.procedures.addAll([
    Procedure(Name('_getPrintClosure', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
    Procedure(Name('_print', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
    Procedure(Name('_localKernelPath', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
    Procedure(Name('_configurePackageConfig', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
  ]);
  final ioUri = Uri.parse('dart:io');
  final ioLib = Library(ioUri, fileUri: ioUri);
  final platformCls = Class(name: '_Platform', fileUri: ioUri)
    ..procedures.add(
      Procedure(Name('_nativeScript', ioLib), ProcedureKind.Setter, FunctionNode(null), fileUri: ioUri),
    );
  ioLib
    ..procedures.addAll([
      Procedure(Name('_setupHooks', ioLib), ProcedureKind.Method, FunctionNode(null), fileUri: ioUri),
      Procedure(Name('_getUriBaseClosure', ioLib), ProcedureKind.Method, FunctionNode(null), fileUri: ioUri),
    ])
    ..classes.add(platformCls);

  final coreUri = Uri.parse('dart:core');
  final corePragma = Class(name: 'pragma', fileUri: coreUri);
  final nameField = Field.immutable(Name('name'), fileUri: coreUri);
  final optionsField = Field.immutable(Name('options'), fileUri: coreUri);
  corePragma.fields.addAll([nameField, optionsField]);
  final nativeCls = Class(name: 'Native', fileUri: coreUri);
  final symbolField = Field.immutable(Name('symbol'), fileUri: coreUri);
  final assetIdField = Field.immutable(Name('assetId'), fileUri: coreUri);
  nativeCls.fields.addAll([symbolField, assetIdField]);
  final coreLib = Library(coreUri, fileUri: coreUri)
    ..classes.addAll([corePragma, nativeCls]);

  ConstantExpression nativeAnnotation(String symbol, {String? assetId}) {
    final opts = InstanceConstant(nativeCls.reference, DartTypeList.empty, {
      symbolField.fieldReference: StringConstant(symbol),
      if (assetId != null) assetIdField.fieldReference: StringConstant(assetId),
    });
    return ConstantExpression(
      InstanceConstant(corePragma.reference, DartTypeList.empty, {
        nameField.fieldReference: StringConstant('vm:ffi:native'),
        optionsField.fieldReference: opts,
      }),
    );
  }

  final userUri = Uri.parse('package:app/main.dart');
  final userLib = Library(userUri, fileUri: userUri);
  final topProc = Procedure(
    Name('topFn'),
    ProcedureKind.Method,
    FunctionNode(null),
    fileUri: userUri,
  )..addAnnotation(nativeAnnotation('top_sym', assetId: 'asset_a'));
  final holder = Class(name: 'Holder', fileUri: userUri);
  final staticProc = Procedure(
    Name('staticFn'),
    ProcedureKind.Method,
    FunctionNode(null),
    isStatic: true,
    fileUri: userUri,
  )..addAnnotation(nativeAnnotation('static_sym'));
  // extractNativeSymbols inspects procedure nodes (CFE lowers @Native fields
  // to external getter/setter procedures).
  holder.procedures.add(staticProc);
  userLib.procedures.add(topProc);
  userLib.classes.add(holder);

  final component = Component(libraries: [coreLib, ctrLib, ioLib, userLib]);
  final sink = File(outPath).openWrite();
  BinaryPrinter(sink).writeComponentFile(component);
  await sink.flush();
  await sink.close();
  final loaded = loadKernelComponent(outPath);
  verifyRetainedHooks(loaded);
  print(jsonEncode(extractNativeSymbols(loaded)));
}
''',
          args: [p.join(work.path, 'sample.dill')],
        );
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        final decoded =
            jsonDecode((result.stdout as String).trim())
                as Map<String, Object?>;
        expect(decoded['symbols'], containsAll(['top_sym', 'static_sym']));
        final assets = decoded['assets']! as Map<String, Object?>;
        expect(assets['asset_a'], ['top_sym']);
      },
    );

    test('conformance_inventory rejects an invalid mode argument', () async {
      final work = testFolder('toolchain-inventory-');
      final scriptPath = p.join(
        repoRoot,
        'toolchain',
        'conformance_inventory.dart',
      );
      final badArgs = await Process.run(Platform.resolvedExecutable, [
        '--packages=$packageConfig',
        scriptPath,
        'invalid-mode',
        p.join(work.path, 'unused_out.json'),
      ], workingDirectory: sdkCheckout);
      expect(badArgs.exitCode, isNot(0));
      expect(badArgs.stderr, contains('Expected <aot|jit>'));
    });

    test(
      'native_kernel --inspect-kernel validates hooks, extracts @Native symbols, '
      'and fails closed on invalid arguments',
      () async {
        final work = testFolder('toolchain-inspect-kernel-');
        final scriptPath = p.join(repoRoot, 'toolchain', 'native_kernel.dart');
        final missingPlatform = await Process.run(Platform.resolvedExecutable, [
          '--packages=$packageConfig',
          scriptPath,
          '--inspect-kernel=${p.join(work.path, 'missing.dill')}',
        ], workingDirectory: sdkCheckout);
        expect(missingPlatform.exitCode, 64);
        expect(missingPlatform.stderr, contains('Usage:'));

        final platformPath = p.join(work.path, 'platform.dill');
        final missingHookPlatformPath = p.join(
          work.path,
          'platform_missing_hook.dill',
        );
        final missingPkgConfigPlatformPath = p.join(
          work.path,
          'platform_missing_pkg_config.dill',
        );
        final appPath = p.join(work.path, 'app.dill');
        final symbolsPath = p.join(work.path, 'native_symbols.json');
        final missingHookSymbolsPath = p.join(
          work.path,
          'native_symbols_missing_hook.json',
        );
        final missingPkgConfigSymbolsPath = p.join(
          work.path,
          'native_symbols_missing_pkg_config.json',
        );
        final buildFixture = await runHarness(
          work,
          'build_inspect_fixture',
          '''
import 'dart:io';
import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_to_binary.dart';

void main(List<String> args) async {
  final platformPath = args[0];
  final missingHookPlatformPath = args[1];
  final missingPkgConfigPlatformPath = args[2];
  final appPath = args[3];
  final ctrUri = Uri.parse('dart:_ctr');
  final ctrLib = Library(ctrUri, fileUri: ctrUri);
  final localKernelProc = Procedure(Name('_localKernelPath', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri);
  final configurePkgProc = Procedure(Name('_configurePackageConfig', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri);
  ctrLib.procedures.addAll([
    Procedure(Name('_getPrintClosure', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
    Procedure(Name('_print', ctrLib), ProcedureKind.Method, FunctionNode(null), fileUri: ctrUri),
    localKernelProc,
    configurePkgProc,
  ]);
  final ioUri = Uri.parse('dart:io');
  final ioLib = Library(ioUri, fileUri: ioUri);
  final platformCls = Class(name: '_Platform', fileUri: ioUri)
    ..procedures.add(
      Procedure(Name('_nativeScript', ioLib), ProcedureKind.Setter, FunctionNode(null), fileUri: ioUri),
    );
  ioLib
    ..procedures.addAll([
      Procedure(Name('_setupHooks', ioLib), ProcedureKind.Method, FunctionNode(null), fileUri: ioUri),
      Procedure(Name('_getUriBaseClosure', ioLib), ProcedureKind.Method, FunctionNode(null), fileUri: ioUri),
    ])
    ..classes.add(platformCls);
  final coreUri = Uri.parse('dart:core');
  final pragmaCls = Class(name: 'pragma', fileUri: coreUri);
  final nameField = Field.immutable(Name('name'), fileUri: coreUri);
  final optionsField = Field.immutable(Name('options'), fileUri: coreUri);
  pragmaCls.fields.addAll([nameField, optionsField]);
  final nativeCls = Class(name: 'Native', fileUri: coreUri);
  final symbolField = Field.immutable(Name('symbol'), fileUri: coreUri);
  final assetField = Field.immutable(Name('assetId'), fileUri: coreUri);
  nativeCls.fields.addAll([symbolField, assetField]);
  final coreLib = Library(coreUri, fileUri: coreUri)..classes.addAll([pragmaCls, nativeCls]);

  final platformSink = File(platformPath).openWrite();
  BinaryPrinter(platformSink).writeComponentFile(Component(libraries: [coreLib, ctrLib, ioLib]));
  await platformSink.flush();
  await platformSink.close();

  ctrLib.procedures.removeWhere((proc) => proc.name.text == '_localKernelPath');
  final missingHookSink = File(missingHookPlatformPath).openWrite();
  BinaryPrinter(missingHookSink).writeComponentFile(Component(libraries: [coreLib, ctrLib, ioLib]));
  await missingHookSink.flush();
  await missingHookSink.close();

  ctrLib.procedures.add(localKernelProc);
  ctrLib.procedures.removeWhere((proc) => proc.name.text == '_configurePackageConfig');
  final missingPkgConfigSink = File(missingPkgConfigPlatformPath).openWrite();
  BinaryPrinter(missingPkgConfigSink).writeComponentFile(Component(libraries: [coreLib, ctrLib, ioLib]));
  await missingPkgConfigSink.flush();
  await missingPkgConfigSink.close();

  final appUri = Uri.parse('package:app/main.dart');
  final appLib = Library(appUri, fileUri: appUri)
    ..procedures.add(
      Procedure(Name('appFn'), ProcedureKind.Method, FunctionNode(null), fileUri: appUri)
        ..addAnnotation(
          ConstantExpression(
            InstanceConstant(pragmaCls.reference, DartTypeList.empty, {
              nameField.fieldReference: StringConstant('vm:ffi:native'),
              optionsField.fieldReference: InstanceConstant(nativeCls.reference, DartTypeList.empty, {
                symbolField.fieldReference: StringConstant('inspected_sym'),
                assetField.fieldReference: StringConstant('asset_x'),
              }),
            }),
          ),
        ),
    );
  final appSink = File(appPath).openWrite();
  BinaryPrinter(appSink).writeComponentFile(Component(libraries: [appLib]));
  await appSink.flush();
  await appSink.close();
}
''',
          args: [
            platformPath,
            missingHookPlatformPath,
            missingPkgConfigPlatformPath,
            appPath,
          ],
        );
        expect(
          buildFixture.exitCode,
          0,
          reason: '${buildFixture.stdout}\n${buildFixture.stderr}',
        );

        final inspect = await Process.run(Platform.resolvedExecutable, [
          '--packages=$packageConfig',
          scriptPath,
          '--inspect-kernel=$appPath',
          '--platform=$platformPath',
          '--write-native-symbols=$symbolsPath',
        ], workingDirectory: sdkCheckout);
        expect(
          inspect.exitCode,
          0,
          reason: '${inspect.stdout}\n${inspect.stderr}',
        );
        final decoded =
            jsonDecode(File(symbolsPath).readAsStringSync())
                as Map<String, Object?>;
        expect(decoded['symbols'], ['inspected_sym']);
        expect((decoded['assets']! as Map<String, Object?>)['asset_x'], [
          'inspected_sym',
        ]);

        final missingHook = await Process.run(Platform.resolvedExecutable, [
          '--packages=$packageConfig',
          scriptPath,
          '--inspect-kernel=$appPath',
          '--platform=$missingHookPlatformPath',
          '--write-native-symbols=$missingHookSymbolsPath',
        ], workingDirectory: sdkCheckout);
        expect(missingHook.exitCode, isNot(0));
        expect(
          missingHook.stderr,
          contains('Missing retained hook _localKernelPath'),
        );
        expect(File(missingHookSymbolsPath).existsSync(), isFalse);

        final missingPkgConfig =
            await Process.run(Platform.resolvedExecutable, [
              '--packages=$packageConfig',
              scriptPath,
              '--inspect-kernel=$appPath',
              '--platform=$missingPkgConfigPlatformPath',
              '--write-native-symbols=$missingPkgConfigSymbolsPath',
            ], workingDirectory: sdkCheckout);
        expect(missingPkgConfig.exitCode, isNot(0));
        expect(
          missingPkgConfig.stderr,
          contains('Missing retained hook _configurePackageConfig'),
        );
        expect(File(missingPkgConfigSymbolsPath).existsSync(), isFalse);
      },
      timeout: const Timeout.factor(4),
    );
  });
}
