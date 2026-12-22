import 'package:dartbrew/src/test_runner/classify.dart';
import 'package:test/test.dart';

void main() {
  final cases = {
    "Failed to resolve native function 'Process_Start' in "
            "'_ProcessImpl._startNative'":
        'processes',
    'ProcessException: Process is not supported on CTR (dart:io)\n'
            '  Command: ls':
        'processes',
    "FileSystemException: Cannot create link to target 'b', path = 'a' "
            '(OS Error: Link is not supported on CTR (dart:io), errno = 38)':
        'links',
    'FileSystemException: File system watching is not supported on this '
            'platform':
        'file system watching',
    'IsolateSpawnException: Unable to spawn isolate: '
            'Isolate.spawnUri is not supported on CTR':
        'Isolate.spawnUri',
    "IsolateSpawnException: Unable to canonicalize uri "
            "'file:///missing.dart': no library tag handler found.":
        'Isolate.spawnUri',
    'Unsupported operation: Isolate.spawnUri': 'Isolate.spawnUri',
    "Invalid argument(s): Failed to load dynamic library 'libx.so'": 'FFI',
    "Unsupported operation: Can't connect to the test runner.\n"
            'spawnHybridUri() is currently only supported within "dart test".':
        'hybrid tests (spawnHybridUri and spawnHybridCode)',
    // A host driver's fallback resolver names the native; the stack names
    // the area.
    'Unsupported operation: Platform_OperatingSystem is not supported on '
            'CTR (dart:io)\n#0      _ProcessImpl._start':
        'processes',
    'Unsupported operation: Foo_Bar is not supported on CTR (dart:io)':
        'dart:io',
  };
  cases.forEach((text, area) {
    test('"${text.split('\n').first}" is $area', () {
      expect(classifyUnsupported(text)?.name, area);
    });
  });

  test('the message names the area and the target', () {
    expect(
      classifyUnsupported("native function 'Process_Start'")!.message,
      'processes is not supported on CTR',
    );
  });

  test('ordinary failures are not attributed to an area', () {
    expect(classifyUnsupported('Expected: <8>\n  Actual: <7>'), isNull);
    expect(classifyUnsupported('Bad state: boom'), isNull);
    expect(classifyUnsupported('lost connection'), isNull);
  });

  test('failures of the working dart:io areas are not attributed', () {
    // Files, stdio, Platform, exit, sockets, DNS, HTTP and TLS work on CTR;
    // their errors are ordinary test failures.
    expect(
      classifyUnsupported(
        "PathNotFoundException: Cannot open file, path = 'x' (OS Error: No "
        'such file or directory, errno = 2)\n#0      _File.open',
      ),
      isNull,
    );
    expect(
      classifyUnsupported('#0      _RandomAccessFile.readSync\n#1 _StdIOUtils'),
      isNull,
    );
    expect(classifyUnsupported('#0      _ProcessUtils._exit'), isNull);
    expect(
      classifyUnsupported(
        'OSError: EIO\n#0      ProcessInfo_CurrentRSS (dart:io)',
      ),
      isNull,
    );
    expect(
      classifyUnsupported(
        'IsolateSpawnException: Unable to spawn isolate: Bad state: boom',
      ),
      isNull,
    );
    expect(
      classifyUnsupported(
        "SocketException: Connection refused (OS Error: Connection refused, "
        'errno = 111), address = 127.0.0.1, port = 9\n'
        '#0      _NativeSocket.startConnect',
      ),
      isNull,
    );
    expect(
      classifyUnsupported(
        'HandshakeException: Handshake error in client (OS Error:\n'
        '\tCERTIFICATE_VERIFY_FAILED: self signed certificate)\n'
        '#0      _SecureFilterImpl._handshake',
      ),
      isNull,
    );
    expect(
      classifyUnsupported(
        'HttpException: Connection closed before full header was received\n'
        '#0      _HttpClient._openUrl',
      ),
      isNull,
    );
    expect(
      classifyUnsupported(
        'WebSocketException: Connection to http://127.0.0.1:8080/ws was not '
        'upgraded to websocket',
      ),
      isNull,
    );
  });
}
