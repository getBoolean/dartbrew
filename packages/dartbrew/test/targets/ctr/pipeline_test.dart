import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/test_folder.dart';

void main() {
  test(
    'embedded JIT concatenates platform.dill and app.dill using injected KernelCompiler and preserves native symbols',
    () async {
      final sdk = ctrBuildSdk();
      final owner = testFolder('pipeline-concat-');
      final project = Directory(p.join(owner.path, 'project'))..createSync();
      File(
        p.join(project.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: concat_app\n');
      final entry = File(p.join(project.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final work = Directory(p.join(owner.path, 'work'))..createSync();
      final loadedSdk = await NativeSdk.load(sdk.root.path);
      final platformBytes = File(
        loadedSdk.asset(loadedSdk.manifest.runtime.platform),
      ).readAsBytesSync();
      final appBytes = utf8.encode('APP-DILL-PAYLOAD-12345');

      KernelCompileRequest? captured;
      final build = await buildCtrApplication(
        CtrBuildRequest(
          sdk: loadedSdk,
          project: project.path,
          entry: entry.path,
          mode: BuildMode.jit,
          fixture: 'concat_app',
          work: work,
          application: File(p.join(owner.path, 'concat_app.3dsx')),
          environment: sdk.environment,
          start: startBuildStub,
          kernelCompiler: (request) async {
            captured = request;
            File(request.output).writeAsBytesSync(appBytes);
            if (request.writeNativeSymbols case final symbolsPath?) {
              File(symbolsPath).writeAsStringSync(
                jsonEncode({
                  'symbols': ['sin'],
                }),
              );
            }
          },
        ),
      );

      expect(build.launchArtifact, isA<EmbeddedAppArtifact>());
      expect(sdk.calls('kernel'), isEmpty);
      expect(captured, isNotNull);
      expect(captured!.mode, BuildMode.jit);
      expect(captured!.linkPlatform, isFalse);
      expect(captured!.writeNativeSymbols, isNotNull);
      expect(captured!.depfile, isNotNull);

      final combined = File(
        p.join(work.path, 'application.dill'),
      ).readAsBytesSync();
      expect(combined, [...platformBytes, ...appBytes]);
      final exportsFile = File(p.join(work.path, 'exports.S'));
      expect(exportsFile.existsSync(), isTrue);
      expect(exportsFile.readAsStringSync(), contains('sin'));
    },
  );
}
