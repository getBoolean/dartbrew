import 'dart:async';
import 'dart:io';

import 'batch_executor.dart'
    show BoundedStringCollector, pipeDrainTimeout, terminateProcessTree;

const int _maxCompilerStreamBytes = 4 * 1024 * 1024;

typedef CompilerResult = ({
  int code,
  String stdout,
  String stderr,
  String output,
  bool timedOut,
  bool truncated,
});

Future<CompilerResult> runCompilerTool(
  File compiler,
  Directory root,
  List<String> args,
) async {
  final process = await Process.start(
    compiler.absolute.path,
    args,
    workingDirectory: root.path,
  );
  unawaited(process.stdin.close().catchError((Object _) {}));
  final stdoutCollector = BoundedStringCollector(
    process.stdout,
    maxBytes: _maxCompilerStreamBytes,
  );
  final stderrCollector = BoundedStringCollector(
    process.stderr,
    maxBytes: _maxCompilerStreamBytes,
  );
  var timedOut = false;
  int code;
  try {
    code = await process.exitCode.timeout(const Duration(minutes: 2));
  } on TimeoutException {
    timedOut = true;
    code = await terminateProcessTree(process);
  }
  final stdoutResult = await stdoutCollector.finish(pipeDrainTimeout);
  final stderrResult = await stderrCollector.finish(pipeDrainTimeout);
  return (
    code: code,
    stdout: stdoutResult.text,
    stderr: stderrResult.text,
    output: '${stdoutResult.text}\n${stderrResult.text}',
    timedOut: timedOut,
    truncated: stdoutResult.truncated || stderrResult.truncated,
  );
}
