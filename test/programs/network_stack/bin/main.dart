import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:http/io_client.dart';
import 'package:network_stack/test_certificates.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

const _deadline = Duration(seconds: 90);

void _worker(SendPort ready) {
  final requests = ReceivePort();
  ready.send(requests.sendPort);
  requests.listen((message) {
    if (message == null) {
      requests.close();
      return;
    }
    final (int n, SendPort reply) = message as (int, SendPort);
    reply.send(n * n);
  });
}

Future<int> _square(SendPort worker, int n) async {
  final reply = ReceivePort();
  try {
    worker.send((n, reply.sendPort));
    return await reply.first.timeout(_deadline) as int;
  } finally {
    reply.close();
  }
}

Future<String> _fetch() async {
  final serverContext = SecurityContext()
    ..useCertificateChainBytes(utf8.encode(kValidCertPem))
    ..usePrivateKeyBytes(utf8.encode(kValidKeyPem));
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    serverContext,
  );
  final trust = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(kTestCaPem));
  final client = IOClient(HttpClient(context: trust));
  try {
    server.listen((request) {
      request.response
        ..headers.contentType = ContentType.json
        ..write('[1,2,3,4]');
      unawaited(request.response.close());
    });
    final response = await client
        .get(Uri.https('127.0.0.1:${server.port}', '/numbers'))
        .timeout(_deadline);
    if (response.statusCode != 200) throw HttpException('GET failed');
    return response.body;
  } finally {
    client.close();
    await server.close(force: true);
  }
}

Future<void> main() async {
  final values = (jsonDecode(await _fetch()) as List).cast<int>();
  final workers = <SendPort>[];
  final isolates = <Isolate>[];
  HttpServer? server;
  try {
    for (var i = 0; i < 2; i++) {
      final ready = ReceivePort();
      try {
        isolates.add(await Isolate.spawn(_worker, ready.sendPort));
        workers.add(await ready.first.timeout(_deadline) as SendPort);
      } finally {
        ready.close();
      }
    }
    final results = await Future.wait([
      for (var i = 0; i < values.length; i++)
        _square(workers[i % workers.length], values[i]),
    ]);
    final sum = results.reduce((a, b) => a + b);
    if (sum != 30) throw StateError('Invalid sum of squares $sum');
    final reached = Completer<String>();
    final receipt = Completer<void>();
    server = await shelf_io.serve(
      (Request request) {
        final nonce = request.url.queryParameters['nonce'] ?? '';
        if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(nonce)) {
          return Response.badRequest(body: 'missing nonce');
        }
        if (request.method == 'GET' && request.url.path == 'proof') {
          if (!reached.isCompleted) reached.complete(nonce);
          return Response.ok('$nonce:$sum');
        }
        if (request.method == 'POST' &&
            request.url.path == 'received' &&
            reached.isCompleted) {
          return reached.future.then((expected) {
            if (expected != nonce) return Response.forbidden('wrong nonce');
            if (!receipt.isCompleted) receipt.complete();
            return Response.ok('ok');
          });
        }
        return Response.notFound('unknown path');
      },
      InternetAddress.anyIPv4,
      17527,
    );
    print('https:verified workers:${workers.length} sum:$sum');
    print('shelf:ready:${server.port}');
    await receipt.future.timeout(_deadline);
    print('shelf:received');
  } finally {
    await server?.close();
    for (final worker in workers) {
      worker.send(null);
    }
    for (final isolate in isolates) {
      isolate.kill(priority: Isolate.beforeNextEvent);
    }
  }
}
