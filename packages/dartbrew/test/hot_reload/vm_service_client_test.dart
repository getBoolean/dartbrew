import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/hot_reload/debug_log_formatter.dart';
import 'package:dartbrew/src/hot_reload/vm_service_client.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:test/test.dart';

final class _FakeVmServiceServer {
  static const authToken = 'secretTokenForTests';

  final HttpServer server;
  final List<String> subscribedStreams = [];
  final List<String> calledMethods = [];
  final List<Map<String, Object?>> calledParams = [];
  final List<({String? name, String? pathB64, List<int> body})> devFsPuts = [];
  final Set<WebSocket> sockets = {};
  final List<Socket> heldSockets = [];

  bool reloadSucceeds = true;
  bool reloadNoticesAtTopLevel = true;
  String reloadRejectMessage = 'cannot add enum value';
  List<String> isolateExtensions = const [
    'ext.dartbrew.reassemble',
    'ext.flutter.reassemble',
  ];
  int devFsStatusCode = HttpStatus.ok;
  String devFsResponseBody = '{"type":"Success"}';
  bool devFsGzipResponseBody = false;
  int devFsRedirectStatus = 0;
  bool devFsHangResponse = false;
  bool wsRedirect = false;
  bool wsHangRedirect = false;
  bool wsBadAccept = false;
  bool wsKeepOpenOnBadAccept = false;
  bool wsOmitUpgrade = false;
  bool wsOmitConnection = false;
  bool wsDuplicateUpgrade = false;
  bool wsDuplicateAccept = false;
  String? wsUnsolicitedExtension;
  String? wsUnsolicitedProtocol;
  bool redirectTargetHit = false;
  bool failNextConnect = false;
  int? overrideLogTime;
  late final StreamSubscription<HttpRequest> _requests;

  _FakeVmServiceServer._(this.server) {
    _requests = server.listen(_handleRequest);
  }

  static Future<_FakeVmServiceServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _FakeVmServiceServer._(server);
  }

  VmServiceUri get uri =>
      VmServiceUri.parse('http://127.0.0.1:${server.port}/$authToken/');

  Future<void> close() async {
    await _requests.cancel();
    for (final socket in sockets.toList()) {
      await socket.close();
    }
    for (final raw in heldSockets) {
      raw.destroy();
    }
    heldSockets.clear();
    await server.close(force: true);
  }

  void sendLoggingEvent({
    required String loggerName,
    required String message,
    int level = 800,
    String? error,
    String? stackTrace,
  }) {
    final payload = jsonEncode({
      'jsonrpc': '2.0',
      'method': 'streamNotify',
      'params': {
        'streamId': 'Logging',
        'event': {
          'type': 'Event',
          'kind': 'Logging',
          'timestamp': 1700000000000,
          'logRecord': {
            'type': 'LogRecord',
            'level': level,
            'time': overrideLogTime ?? 1700000000000,
            'sequenceNumber': 1,
            'loggerName': {
              'type': '@Instance',
              'kind': 'String',
              'id': 'objects/1',
              'class': {'type': '@Class', 'id': 'classes/1', 'name': '_String'},
              'valueAsString': loggerName,
            },
            'message': {
              'type': '@Instance',
              'kind': 'String',
              'id': 'objects/2',
              'class': {'type': '@Class', 'id': 'classes/1', 'name': '_String'},
              'valueAsString': message,
            },
            if (error != null)
              'error': {
                'type': '@Instance',
                'kind': 'String',
                'id': 'objects/3',
                'class': {
                  'type': '@Class',
                  'id': 'classes/1',
                  'name': '_String',
                },
                'valueAsString': error,
              },
            if (stackTrace != null)
              'stackTrace': {
                'type': '@Instance',
                'kind': 'String',
                'id': 'objects/4',
                'class': {
                  'type': '@Class',
                  'id': 'classes/1',
                  'name': '_String',
                },
                'valueAsString': stackTrace,
              },
          },
        },
      },
    });
    for (final socket in sockets) {
      socket.add(payload);
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.isNotEmpty && segments.first == 'redirect-target') {
      redirectTargetHit = true;
      request.response.statusCode = HttpStatus.ok;
      request.response.write('{"type":"Success"}');
      await request.response.close();
      return;
    }
    if (segments.isEmpty || segments.first != authToken) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.write('forbidden');
      await request.response.close();
      return;
    }
    if (request.method == 'PUT') {
      final rawBytes = await request.fold<List<int>>(
        [],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      if (devFsRedirectStatus != 0) {
        request.response.statusCode = devFsRedirectStatus;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          '/redirect-target',
        );
        await request.response.close();
        return;
      }
      if (devFsHangResponse) {
        request.response.statusCode = HttpStatus.ok;
        request.response.bufferOutput = false;
        request.response.write('{"partial":');
        await request.response.flush();
        await request.response.done;
        return;
      }
      final decoded = gzip.decode(rawBytes);
      devFsPuts.add((
        name: request.headers.value('dev_fs_name'),
        pathB64: request.headers.value('dev_fs_path_b64'),
        body: decoded,
      ));
      request.response.statusCode = devFsStatusCode;
      request.response.headers.contentType = ContentType.json;
      if (devFsGzipResponseBody) {
        request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        request.response.add(gzip.encode(utf8.encode(devFsResponseBody)));
      } else {
        request.response.write(devFsResponseBody);
      }
      await request.response.close();
      return;
    }
    if (segments.length >= 2 && segments[1] == 'ws') {
      if (wsRedirect || wsHangRedirect) {
        final hang = wsHangRedirect;
        wsRedirect = false;
        wsHangRedirect = false;
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          '/redirect-target',
        );
        if (hang) {
          request.response.bufferOutput = false;
          request.response.write('partial');
          await request.response.flush();
          await request.response.done;
          return;
        }
        await request.response.close();
        return;
      }
      if (wsBadAccept ||
          wsKeepOpenOnBadAccept ||
          wsOmitUpgrade ||
          wsOmitConnection ||
          wsDuplicateUpgrade ||
          wsDuplicateAccept ||
          wsUnsolicitedExtension != null ||
          wsUnsolicitedProtocol != null) {
        final key = request.headers.value('sec-websocket-key') ?? '';
        final validAccept = base64.encode(
          sha1
              .convert(
                utf8.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
              )
              .bytes,
        );
        final keepOpen =
            wsKeepOpenOnBadAccept || wsDuplicateUpgrade || wsDuplicateAccept;
        final accept = (wsBadAccept || wsKeepOpenOnBadAccept)
            ? 'invalid=='
            : validAccept;
        final omitUpgrade = wsOmitUpgrade;
        final omitConnection = wsOmitConnection;
        final dupUpgrade = wsDuplicateUpgrade;
        final dupAccept = wsDuplicateAccept;
        final ext = wsUnsolicitedExtension;
        final proto = wsUnsolicitedProtocol;
        wsBadAccept = false;
        wsKeepOpenOnBadAccept = false;
        wsOmitUpgrade = false;
        wsOmitConnection = false;
        wsDuplicateUpgrade = false;
        wsDuplicateAccept = false;
        wsUnsolicitedExtension = null;
        wsUnsolicitedProtocol = null;
        final rawSocket = await request.response.detachSocket(
          writeHeaders: false,
        );
        final headers = StringBuffer('HTTP/1.1 101 Switching Protocols\r\n');
        if (!omitUpgrade) headers.write('Upgrade: websocket\r\n');
        if (dupUpgrade) headers.write('Upgrade: websocket\r\n');
        if (!omitConnection) headers.write('Connection: Upgrade\r\n');
        headers.write('Sec-WebSocket-Accept: $accept\r\n');
        if (dupAccept) headers.write('Sec-WebSocket-Accept: $accept\r\n');
        if (ext != null) headers.write('Sec-WebSocket-Extensions: $ext\r\n');
        if (proto != null) headers.write('Sec-WebSocket-Protocol: $proto\r\n');
        headers.write('\r\n');
        rawSocket.write(headers.toString());
        await rawSocket.flush();
        if (keepOpen) {
          heldSockets.add(rawSocket);
        } else {
          await rawSocket.close();
        }
        return;
      }
      if (failNextConnect) {
        failNextConnect = false;
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.write('unavailable at $authToken');
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((Object? message) {
        if (message is! String) return;
        final map = jsonDecode(message) as Map<String, Object?>;
        final id = map['id'];
        final method = map['method'] as String;
        final params = (map['params'] as Map<String, Object?>?) ?? const {};
        calledMethods.add(method);
        calledParams.add(params);
        final result = _dispatch(method, params);
        socket.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
      }, onDone: () => sockets.remove(socket));
      return;
    }
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Map<String, Object?> _dispatch(String method, Map<String, Object?> params) {
    switch (method) {
      case 'streamListen':
        subscribedStreams.add(params['streamId'] as String);
        return {'type': 'Success'};
      case 'getVM':
        return {
          'type': 'VM',
          'name': 'vm',
          'architectureBits': 32,
          'hostCPU': 'arm',
          'operatingSystem': 'ctr',
          'targetCPU': 'arm',
          'version': '3.14.0',
          'pid': 1,
          'startTime': 0,
          'isolates': [
            {
              'type': '@Isolate',
              'id': 'isolates/helper',
              'name': 'helper',
              'number': '2',
            },
            {
              'type': '@Isolate',
              'id': 'isolates/main',
              'name': 'main',
              'number': '1',
            },
            {
              'type': '@Isolate',
              'id': 'isolates/app',
              'name': 'application',
              'number': '3',
            },
          ],
          'systemIsolates': <Object?>[],
          'isolateGroups': <Object?>[],
          'systemIsolateGroups': <Object?>[],
        };
      case '_createDevFS':
        return {
          'type': 'FileSystem',
          'name': params['fsName'],
          'uri': 'file:///tmp/${params['fsName']}/',
        };
      case '_deleteDevFS':
        return {'type': 'Success'};
      case '_reloadKernel':
        if (reloadSucceeds) {
          return {'type': 'ReloadReport', 'success': true};
        }
        final notices = [
          {'message': reloadRejectMessage},
        ];
        if (reloadNoticesAtTopLevel) {
          return {'type': 'ReloadReport', 'success': false, 'notices': notices};
        }
        return {
          'type': 'ReloadReport',
          'success': false,
          'details': {'notices': notices},
        };
      case 'getIsolate':
        return {
          'type': 'Isolate',
          'id': params['isolateId'],
          'name': 'main',
          'number': '1',
          'startTime': 0,
          'runnable': true,
          'livePorts': 0,
          'pauseOnExit': false,
          'pauseEvent': {'type': 'Event', 'kind': 'Resume', 'timestamp': 0},
          'extensionRPCs': isolateExtensions,
          'libraries': <Object?>[],
          'breakpoints': <Object?>[],
          'exceptionPauseMode': 'None',
        };
      default:
        return {'type': 'Success'};
    }
  }
}

void main() {
  test('connects, subscribes only to Logging/Isolate/Extension, streams logs, '
      'and drives DevFS/reload/restart/exit lifecycle', () async {
    final server = await _FakeVmServiceServer.start();
    addTearDown(server.close);

    final client = await CtrVmServiceClient.connect(server.uri);
    addTearDown(client.dispose);

    expect(server.subscribedStreams.toSet(), {
      'Logging',
      'Isolate',
      'Extension',
    });
    expect(server.subscribedStreams, isNot(contains('Stdout')));
    expect(server.subscribedStreams, isNot(contains('Stderr')));

    final logFuture = client.logs.first;
    server.sendLoggingEvent(
      loggerName: 'app',
      message: 'loaded',
      level: DebugLogLevel.warning.value,
      error: 'warn detail',
      stackTrace: '#0 main',
    );
    final log = await logFuture.timeout(const Duration(seconds: 5));
    expect(log.loggerName, 'app');
    expect(log.message, 'loaded');
    expect(log.level, DebugLogLevel.warning.value);
    expect(log.error, 'warn detail');
    expect(log.stackTrace, '#0 main');
    expect(log.timestamp, isNotNull);

    expect(await client.findMainIsolateId(), 'isolates/app');

    final fsUri = await client.createDevFs('ctr_devfs');
    expect(fsUri, Uri.parse('file:///tmp/ctr_devfs/'));

    await client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2, 3, 4, 5]);
    expect(server.devFsPuts, hasLength(1));
    expect(server.devFsPuts.single.name, 'ctr_devfs');
    expect(
      utf8.decode(base64.decode(server.devFsPuts.single.pathB64!)),
      'main.dill',
    );
    expect(server.devFsPuts.single.body, [1, 2, 3, 4, 5]);

    final reloadOk = await client.reloadKernel(
      'isolates/main',
      'file:///tmp/ctr_devfs/main.dill',
    );
    expect(reloadOk, isA<HotReloadSucceeded>());
    expect(
      server.calledMethods,
      containsAll(['ext.dartbrew.reassemble', 'ext.flutter.reassemble']),
    );

    // Only registered reassemble extensions are invoked.
    server.calledMethods.clear();
    server.isolateExtensions = const [];
    expect(
      await client.reloadKernel(
        'isolates/main',
        'file:///tmp/ctr_devfs/main.dill',
      ),
      isA<HotReloadSucceeded>(),
    );
    expect(server.calledMethods, isNot(contains('ext.dartbrew.reassemble')));
    expect(server.calledMethods, isNot(contains('ext.flutter.reassemble')));

    server.reloadSucceeds = false;
    server.reloadNoticesAtTopLevel = true;
    final rejectedTopLevel = await client.reloadKernel(
      'isolates/main',
      'file:///tmp/ctr_devfs/main.dill',
    );
    expect(
      rejectedTopLevel,
      isA<HotReloadRejected>().having(
        (outcome) => outcome.message,
        'message',
        contains('cannot add enum value'),
      ),
    );

    server.reloadNoticesAtTopLevel = false;
    server.reloadRejectMessage = 'nested notice message';
    final rejectedNested = await client.reloadKernel(
      'isolates/main',
      'file:///tmp/ctr_devfs/main.dill',
    );
    expect(
      rejectedNested,
      isA<HotReloadRejected>().having(
        (outcome) => outcome.message,
        'message',
        contains('nested notice message'),
      ),
    );

    await client.hotRestart('file:///tmp/ctr_devfs/main.dill');
    expect(server.calledMethods, contains('ext.dartbrew.restart'));

    await client.requestExit();
    expect(server.calledMethods, contains('ext.dartbrew.exit'));

    await client.deleteDevFs('ctr_devfs');
    expect(server.calledMethods, contains('_deleteDevFS'));

    // Dispose is idempotent and completes onDone and done.
    final doneFuture = client.onDone.drain<void>();
    await client.dispose();
    await client.dispose();
    await doneFuture.timeout(const Duration(seconds: 5));
    await client.done.timeout(const Duration(seconds: 5));
  });

  test('redacts auth tokens on connect failure and DevFS HTTP errors', () async {
    final server = await _FakeVmServiceServer.start();
    addTearDown(server.close);

    server.failNextConnect = true;
    await expectLater(
      CtrVmServiceClient.connect(server.uri),
      throwsA(
        isA<Exception>().having(
          (error) => error.toString(),
          'message',
          isNot(contains(_FakeVmServiceServer.authToken)),
        ),
      ),
    );

    final client = await CtrVmServiceClient.connect(server.uri);
    addTearDown(client.dispose);

    server.devFsStatusCode = HttpStatus.internalServerError;
    server.devFsResponseBody = 'boom ${_FakeVmServiceServer.authToken}';
    await expectLater(
      client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2, 3]),
      throwsA(
        isA<Exception>().having(
          (error) => error.toString(),
          'message',
          isNot(contains(_FakeVmServiceServer.authToken)),
        ),
      ),
    );

    server.devFsStatusCode = HttpStatus.ok;
    server.devFsResponseBody =
        '{"jsonrpc":"2.0","error":{"code":1001,"message":"missing ${_FakeVmServiceServer.authToken}"}}';
    await expectLater(
      client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2, 3]),
      throwsA(
        isA<Exception>().having(
          (error) => error.toString(),
          'message',
          isNot(contains(_FakeVmServiceServer.authToken)),
        ),
      ),
    );
  });

  test(
    'rejects HTTP 302 redirects on WebSocket and DevFS, rejects invalid '
    'Sec-WebSocket-Accept, disables gzip auto-decompression, caps response '
    'size, fails on non-JSON 200 OK, and times out stalled DevFS bodies',
    () async {
      final server = await _FakeVmServiceServer.start();
      addTearDown(server.close);

      server.wsRedirect = true;
      await expectLater(
        CtrVmServiceClient.connect(server.uri),
        throwsA(isA<Exception>()),
      );
      expect(server.redirectTargetHit, isFalse);

      server.wsBadAccept = true;
      await expectLater(
        CtrVmServiceClient.connect(server.uri),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Sec-WebSocket-Accept'),
          ),
        ),
      );

      final client = await CtrVmServiceClient.connect(server.uri);
      addTearDown(client.dispose);

      server.devFsRedirectStatus = HttpStatus.found;
      await expectLater(
        client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2]),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('HTTP 302'),
          ),
        ),
      );
      expect(server.redirectTargetHit, isFalse);
      server.devFsRedirectStatus = 0;

      // autoUncompress must stay false so gzipped 200 OK bodies fail JSON parsing.
      server.devFsStatusCode = HttpStatus.ok;
      server.devFsGzipResponseBody = true;
      server.devFsResponseBody = '{"type":"Success"}';
      await expectLater(
        client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2]),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('invalid JSON'),
          ),
        ),
      );
      server.devFsGzipResponseBody = false;

      // Non-JSON 200 OK fails closed and redacts auth token.
      server.devFsResponseBody = 'not-json ${_FakeVmServiceServer.authToken}';
      await expectLater(
        client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2]),
        throwsA(
          isA<Exception>()
              .having((e) => e.toString(), 'message', contains('invalid JSON'))
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains(_FakeVmServiceServer.authToken)),
              ),
        ),
      );

      // Oversized 200 OK fails closed.
      server.devFsResponseBody =
          'x' * (CtrVmServiceClient.maxDevFsResponseBytes + 1);
      await expectLater(
        client.putDevFsFile('ctr_devfs', 'main.dill', [1, 2]),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('maximum size'),
          ),
        ),
      );

      // Out-of-range logRecord.time becomes null without throwing.
      server.overrideLogTime = 9999999999999999;
      final logFuture = client.logs.first;
      server.sendLoggingEvent(loggerName: 'app', message: 'huge time');
      final log = await logFuture.timeout(const Duration(seconds: 5));
      expect(log.timestamp, isNull);
      expect(log.message, 'huge time');

      // Stalled DevFS body hits total deadline.
      final shortClient = await CtrVmServiceClient.connect(
        server.uri,
        timeout: const Duration(milliseconds: 250),
      );
      addTearDown(shortClient.dispose);
      server.devFsHangResponse = true;
      await expectLater(
        shortClient.putDevFsFile('ctr_devfs', 'main.dill', [1, 2]),
        throwsA(isA<Exception>()),
      );
    },
  );

  test(
    'aborts rejected WebSocket upgrades promptly without draining and enforces '
    'RFC 6455 Upgrade, Connection, extension, and protocol headers',
    () async {
      final server = await _FakeVmServiceServer.start();
      addTearDown(server.close);

      server.wsKeepOpenOnBadAccept = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Sec-WebSocket-Accept'),
          ),
        ),
      );

      server.wsHangRedirect = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('HTTP 302'),
          ),
        ),
      );
      expect(server.redirectTargetHit, isFalse);

      server.wsOmitUpgrade = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Upgrade: websocket'),
          ),
        ),
      );

      server.wsOmitConnection = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Connection: Upgrade'),
          ),
        ),
      );

      server.wsUnsolicitedExtension = 'permessage-deflate';
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Sec-WebSocket-Extensions'),
          ),
        ),
      );

      server.wsUnsolicitedProtocol = 'foo';
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Sec-WebSocket-Protocol'),
          ),
        ),
      );

      // Duplicate Upgrade or Sec-WebSocket-Accept throws DartbrewException
      // (not raw HttpException) and aborts the socket.
      server.wsDuplicateUpgrade = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>()
              .having(
                (e) => e.toString(),
                'message',
                contains('Upgrade: websocket'),
              )
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains('More than one value')),
              ),
        ),
      );

      server.wsDuplicateAccept = true;
      await expectLater(
        CtrVmServiceClient.connect(
          server.uri,
        ).timeout(const Duration(seconds: 2)),
        throwsA(
          isA<Exception>()
              .having(
                (e) => e.toString(),
                'message',
                contains('Sec-WebSocket-Accept'),
              )
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains('More than one value')),
              ),
        ),
      );
    },
  );

  test('connects over session-pinned TLS for WebSocket and DevFS PUT and '
      'rejects wrong certificate pin', () async {
    final session = TlsSession.generate();
    final wrongSession = TlsSession.generate();
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      session.serverSecurityContext(),
    );
    final sockets = <WebSocket>{};
    final devFsPuts = <List<int>>[];
    addTearDown(() async {
      for (final ws in sockets.toList()) {
        await ws.close();
      }
      await server.close(force: true);
    });
    server.listen((request) async {
      if (request.method == 'PUT') {
        final raw = await request.fold<List<int>>(
          [],
          (buf, chunk) => buf..addAll(chunk),
        );
        devFsPuts.add(gzip.decode(raw));
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"type":"Success"}');
        await request.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(
        request,
        compression: CompressionOptions.compressionOff,
      );
      sockets.add(ws);
      ws.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, Object?>;
        ws.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': msg['id'],
            'result': {'type': 'Success'},
          }),
        );
      });
    });

    final secureUri = VmServiceUri.parse(
      'https://127.0.0.1:${server.port}/${_FakeVmServiceServer.authToken}/',
      tlsFingerprint: session.fingerprintSha256,
    );
    final client = await CtrVmServiceClient.connect(secureUri);
    addTearDown(client.dispose);
    await client.putDevFsFile('dartbrew', 'reload_1.dill', [1, 2, 3, 4]);
    expect(devFsPuts, [
      [1, 2, 3, 4],
    ]);

    final wrongUri = VmServiceUri.parse(
      'https://127.0.0.1:${server.port}/${_FakeVmServiceServer.authToken}/',
      tlsFingerprint: wrongSession.fingerprintSha256,
    );
    await expectLater(
      CtrVmServiceClient.connect(wrongUri),
      throwsA(isA<Exception>()),
    );
  });

  group('DDS loopback handoff and redirect validation', () {
    Future<HttpServer> startFakeDds({
      required String token,
      int redirectStatus = 0,
      String? redirectLocation,
      List<String>? calledMethods,
    }) async {
      final dds = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => dds.close(force: true));
      dds.listen((request) async {
        final segments = request.uri.pathSegments;
        if (segments.isEmpty || segments.first != token) {
          request.response.statusCode = HttpStatus.forbidden;
          await request.response.close();
          return;
        }
        if (redirectStatus != 0) {
          request.response.statusCode = redirectStatus;
          if (redirectLocation != null) {
            request.response.headers.set(
              HttpHeaders.locationHeader,
              redirectLocation,
            );
          }
          await request.response.close();
          return;
        }
        if (segments.length >= 2 && segments[1] == 'ws') {
          final ws = await WebSocketTransformer.upgrade(
            request,
            compression: CompressionOptions.compressionOff,
          );
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, Object?>;
            final method = msg['method'] as String?;
            if (method != null) calledMethods?.add(method);
            final result = switch (method) {
              'getVM' => {
                'type': 'VM',
                'isolates': [
                  {
                    'type': '@Isolate',
                    'id': 'isolates/dds1',
                    'name': 'application',
                  },
                ],
              },
              _ => {'type': 'Success'},
            };
            ws.add(
              jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}),
            );
          });
          return;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      return dds;
    }

    test('follows single loopback DDS 302 from pinned TLS VM Service, keeps '
        'DevFS PUT on pinned TLS, and redacts both tokens on errors', () async {
      const ddsToken = 'secretDdsTokenForTests';
      final session = TlsSession.generate();
      final ddsMethods = <String>[];
      final dds = await startFakeDds(
        token: ddsToken,
        calledMethods: ddsMethods,
      );
      final vmServer = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        session.serverSecurityContext(),
      );
      final devFsPuts = <List<int>>[];
      addTearDown(() => vmServer.close(force: true));
      vmServer.listen((request) async {
        if (request.method == 'PUT') {
          final raw = await request.fold<List<int>>(
            [],
            (buf, chunk) => buf..addAll(chunk),
          );
          devFsPuts.add(gzip.decode(raw));
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write('{"type":"Success"}');
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${dds.port}/$ddsToken/',
        );
        await request.response.close();
      });

      final secureUri = VmServiceUri.parse(
        'https://127.0.0.1:${vmServer.port}/${_FakeVmServiceServer.authToken}/',
        tlsFingerprint: session.fingerprintSha256,
      );
      final client = await CtrVmServiceClient.connect(secureUri);
      addTearDown(client.dispose);
      expect(client.isViaDds, isTrue);
      expect(await client.findMainIsolateId(), 'isolates/dds1');
      expect(ddsMethods, contains('getVM'));

      await client.putDevFsFile('dartbrew', 'reload_1.dill', [9, 8, 7]);
      expect(devFsPuts, [
        [9, 8, 7],
      ]);

      // A second-hop 302 from DDS must fail closed and redact both tokens.
      final hop2 = await startFakeDds(
        token: ddsToken,
        redirectStatus: HttpStatus.found,
        redirectLocation: 'http://127.0.0.1:${dds.port}/$ddsToken/',
      );
      final hop1 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => hop1.close(force: true));
      hop1.listen((request) async {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${hop2.port}/$ddsToken/',
        );
        await request.response.close();
      });
      final hop1Uri = VmServiceUri.parse(
        'http://127.0.0.1:${hop1.port}/${_FakeVmServiceServer.authToken}/',
      );
      await expectLater(
        CtrVmServiceClient.connect(hop1Uri),
        throwsA(
          isA<Exception>()
              .having((e) => e.toString(), 'message', contains('HTTP 302'))
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains(_FakeVmServiceServer.authToken)),
              )
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains(ddsToken)),
              ),
        ),
      );
    });

    test(
      'follows single loopback DDS 302 from plaintext HTTP VM Service',
      () async {
        const ddsToken = 'plainDdsTok123';
        final dds = await startFakeDds(token: ddsToken);
        final vmServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => vmServer.close(force: true));
        vmServer.listen((request) async {
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${dds.port}/$ddsToken/',
          );
          await request.response.close();
        });

        final plainUri = VmServiceUri.parse(
          'http://127.0.0.1:${vmServer.port}/${_FakeVmServiceServer.authToken}/',
        );
        final client = await CtrVmServiceClient.connect(plainUri);
        addTearDown(client.dispose);
        expect(client.isViaDds, isTrue);
        expect(await client.findMainIsolateId(), 'isolates/dds1');
      },
    );

    test('rejects non-loopback, https, malformed, and multi-Location 302 '
        'without leaking Location', () async {
      final badLocations = [
        ['http://192.0.2.10:9000/leakedTok/'],
        ['http://example.com:9000/leakedTok/'],
        ['https://127.0.0.1:9000/leakedTok/'],
        ['http://[::ffff:127.0.0.1]:9000/leakedTok/'],
        ['http://[::ffff:192.0.2.1]:9000/leakedTok/'],
        ['http://0.0.0.0:9000/leakedTok/'],
        ['http://127.0.0.2:9000/leakedTok/'],
        ['http://localhost.:9000/leakedTok/'],
        ['http://127.0.0.1@evil.com:9000/leakedTok/'],
        ['http://127.0.0.1:9000/leakedTok/?x=1'],
        ['http://127.0.0.1:9000/%2e%2e/leakedTok/'],
        ['http://127.0.0.1:9000/'],
        ['http://127.0.0.1:9000/../leakedTok/'],
        ['http://127.0.0.1:9000/a/tok/', 'http://127.0.0.1:9001/b/tok/'],
      ];
      for (final locations in badLocations) {
        final vmServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => vmServer.close(force: true));
        vmServer.listen((request) async {
          request.response.statusCode = HttpStatus.found;
          for (final loc in locations) {
            request.response.headers.add(HttpHeaders.locationHeader, loc);
          }
          await request.response.close();
        });
        final uri = VmServiceUri.parse(
          'http://127.0.0.1:${vmServer.port}/${_FakeVmServiceServer.authToken}/',
        );
        await expectLater(
          CtrVmServiceClient.connect(uri),
          throwsA(
            isA<Exception>()
                .having((e) => e.toString(), 'message', contains('HTTP 302'))
                .having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('leakedTok')),
                )
                .having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('192.0.2.10')),
                )
                .having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('example.com')),
                ),
          ),
        );
      }
    });

    test('connectNoRedirectWebSocketWithRawSocket strictly rejects even '
        'loopback 302 by default', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:9000/tok/',
        );
        await request.response.close();
      });
      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));
      await expectLater(
        connectNoRedirectWebSocketWithRawSocket(
          httpClient,
          Uri.parse('http://127.0.0.1:${server.port}/tok/ws'),
          timeout: const Duration(seconds: 5),
          redactedTarget: 'http://127.0.0.1:${server.port}/<redacted>/',
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('HTTP 302'),
          ),
        ),
      );
    });

    test('captures valid loopback DartDevelopmentServiceConnected event and '
        'ignores non-loopback or malformed events', () async {
      final vmServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => vmServer.close(force: true));
      final sendEvents = Completer<List<String>>();
      addTearDown(() {
        if (!sendEvents.isCompleted) sendEvents.complete(const []);
      });
      vmServer.listen((request) async {
        final ws = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        ws.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, Object?>;
          ws.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': {'type': 'Success'},
            }),
          );
        });
        final events = await sendEvents.future;
        for (final uri in events) {
          ws.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'streamNotify',
              'params': {
                'streamId': 'Service',
                'event': {
                  'type': 'Event',
                  'kind': 'DartDevelopmentServiceConnected',
                  'uri': uri,
                },
              },
            }),
          );
        }
        await ws.close();
      });

      final uri = VmServiceUri.parse(
        'http://127.0.0.1:${vmServer.port}/${_FakeVmServiceServer.authToken}/',
      );
      final client = await CtrVmServiceClient.connect(uri);
      addTearDown(client.dispose);
      sendEvents.complete([
        'http://192.0.2.10:9000/bad/',
        'https://127.0.0.1:9000/bad/',
        'http://127.0.0.1:9000/goodDdsTok/',
      ]);
      await client.done.timeout(const Duration(seconds: 5));
      expect(client.ddsHandoffUri?.authToken, 'goodDdsTok');
      expect(client.ddsHandoffUri?.port, 9000);
      expect(client.isClosed, isTrue);

      // Non-loopback-only event must be ignored (ddsHandoffUri remains null).
      final vmServer2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => vmServer2.close(force: true));
      final sendEvent2 = Completer<void>();
      addTearDown(() {
        if (!sendEvent2.isCompleted) sendEvent2.complete();
      });
      vmServer2.listen((request) async {
        final ws = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        ws.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, Object?>;
          ws.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': {'type': 'Success'},
            }),
          );
        });
        await sendEvent2.future;
        ws.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'streamNotify',
            'params': {
              'streamId': 'Service',
              'event': {
                'type': 'Event',
                'kind': 'DartDevelopmentServiceConnected',
                'uri': 'http://192.0.2.10:9000/bad/',
              },
            },
          }),
        );
        await ws.close();
      });
      final uri2 = VmServiceUri.parse(
        'http://127.0.0.1:${vmServer2.port}/${_FakeVmServiceServer.authToken}/',
      );
      final client2 = await CtrVmServiceClient.connect(uri2);
      addTearDown(client2.dispose);
      sendEvent2.complete();
      await client2.done.timeout(const Duration(seconds: 5));
      expect(client2.ddsHandoffUri, isNull);
    });

    test(
      'redacts DDS handoff token if streamListen fails after '
      'DartDevelopmentServiceConnected and ignores malformed/spoofed events',
      () async {
        const ddsTok = 'streamListenSecretDdsTok';
        final vmServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => vmServer.close(force: true));
        vmServer.listen((request) async {
          final ws = await WebSocketTransformer.upgrade(
            request,
            compression: CompressionOptions.compressionOff,
          );
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, Object?>;
            if (msg['method'] == 'streamListen' &&
                (msg['params'] as Map?)?['streamId'] == 'Extension') {
              // Malformed and spoofed events must be ignored.
              ws.add('{not-json DartDevelopmentServiceConnected');
              ws.add(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'method': 'streamNotify',
                  'params': {
                    'streamId': 'Logging',
                    'event': {
                      'kind': 'DartDevelopmentServiceConnected',
                      'uri': 'http://127.0.0.1:9001/spoofed/',
                    },
                  },
                }),
              );
              // Valid Service event followed immediately by RPC error embedding token.
              ws.add(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'method': 'streamNotify',
                  'params': {
                    'streamId': 'Service',
                    'event': {
                      'type': 'Event',
                      'kind': 'DartDevelopmentServiceConnected',
                      'uri': 'http://127.0.0.1:9002/$ddsTok/',
                    },
                  },
                }),
              );
              ws.add(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': msg['id'],
                  'error': {
                    'code': -32000,
                    'message': 'yielded to http://127.0.0.1:9002/$ddsTok/',
                  },
                }),
              );
              return;
            }
            ws.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': msg['id'],
                'result': {'type': 'Success'},
              }),
            );
          });
        });

        final uri = VmServiceUri.parse(
          'http://127.0.0.1:${vmServer.port}/${_FakeVmServiceServer.authToken}/',
        );
        await expectLater(
          CtrVmServiceClient.connect(uri),
          throwsA(
            isA<Exception>()
                .having((e) => e.toString(), 'message', isNot(contains(ddsTok)))
                .having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains(_FakeVmServiceServer.authToken)),
                ),
          ),
        );
      },
    );
  });
}
