import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

Future<void> _testTcpEcho64KiB() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final serverDone = Completer<void>();
  final sub = server.listen((Socket conn) {
    final received = BytesBuilder(copy: false);
    conn.listen(
      (Uint8List chunk) {
        received.add(chunk);
        conn.add(chunk);
      },
      onDone: () async {
        await conn.flush();
        await conn.close();
        if (!serverDone.isCompleted) serverDone.complete();
      },
      onError: (Object error, StackTrace stack) {
        if (!serverDone.isCompleted) serverDone.completeError(error, stack);
      },
    );
  });

  final payload = Uint8List(65536);
  for (var i = 0; i < payload.length; i++) {
    payload[i] = (i * 31 + 7) & 0xFF;
  }

  final client = await Socket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  client.setOption(SocketOption.tcpNoDelay, true);
  final echoed = BytesBuilder(copy: false);
  final clientDone = Completer<void>();
  client.listen(
    echoed.add,
    onDone: () {
      if (!clientDone.isCompleted) clientDone.complete();
    },
    onError: (Object error, StackTrace stack) {
      if (!clientDone.isCompleted) clientDone.completeError(error, stack);
    },
  );

  // Send in 4 KiB chunks to exercise multiple writes and socket rearming.
  for (var offset = 0; offset < payload.length; offset += 4096) {
    client.add(Uint8List.sublistView(payload, offset, offset + 4096));
  }
  await client.flush();
  await client.close();

  await Future.wait([clientDone.future, serverDone.future])
      .timeout(const Duration(seconds: 10));
  await sub.cancel();
  await server.close();

  final got = echoed.takeBytes();
  var matches = got.length == payload.length;
  for (var i = 0; matches && i < payload.length; i++) {
    if (got[i] != payload[i]) matches = false;
  }
  print('tcp-echo:${got.length}:$matches');
}

Future<void> _testHalfClose() async {
  final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final serverReply = Completer<String>();
  final serverSub = server.listen((RawSocket conn) {
    final buf = <int>[];
    var wroteHello = false;
    conn.listen((RawSocketEvent event) {
      if (event == RawSocketEvent.write && !wroteHello) {
        wroteHello = true;
        conn.write(utf8.encode('hello'));
        conn.shutdown(SocketDirection.send);
      } else if (event == RawSocketEvent.read) {
        final data = conn.read();
        if (data != null) buf.addAll(data);
      } else if (event == RawSocketEvent.readClosed) {
        conn.close();
        if (!serverReply.isCompleted) {
          serverReply.complete(utf8.decode(buf));
        }
      }
    });
  });

  final client = await RawSocket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  final fromServer = <int>[];
  final clientDone = Completer<void>();
  client.listen((RawSocketEvent event) {
    if (event == RawSocketEvent.read) {
      final data = client.read();
      if (data != null) fromServer.addAll(data);
    } else if (event == RawSocketEvent.readClosed) {
      // Peer closed its send side; client must still be able to write back.
      client.write(utf8.encode('world'));
      client.shutdown(SocketDirection.send);
      client.close();
      if (!clientDone.isCompleted) clientDone.complete();
    }
  });

  final reply = await serverReply.future.timeout(const Duration(seconds: 5));
  await clientDone.future.timeout(const Duration(seconds: 5));
  await serverSub.cancel();
  await server.close();
  print('half-close:${utf8.decode(fromServer)}:$reply');
}

// A pending write must settle even if the peer stops reading and the client
// has no read subscription. Small writes can finish in the send buffer.
Future<void> _testPeerCloseDuringWrite() async {
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  Socket? client;
  Socket? peer;
  try {
    final accepted = listener.first;
    client = await Socket.connect(InternetAddress.loopbackIPv4, listener.port);
    peer = await accepted.timeout(const Duration(seconds: 5));
    client.add(Uint8List(1024 * 1024));
    final drained = client.close();
    peer.destroy();
    try {
      await drained.timeout(const Duration(seconds: 10));
    } on SocketException {
      // The peer discarded unread data. Some stacks report a reset.
    }
    print('peer-close:writer-settled');
  } finally {
    peer?.destroy();
    client?.destroy();
    await listener.close();
  }
}

Future<void> _testUdpRoundTrip() async {
  final server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final client = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final replies = <String>[];
  final gotAll = Completer<void>();

  server.listen((RawSocketEvent event) {
    if (event == RawSocketEvent.read) {
      final datagram = server.receive();
      if (datagram != null) {
        final text = utf8.decode(datagram.data);
        server.send(utf8.encode('ack:$text'), datagram.address, datagram.port);
      }
    }
  });

  client.listen((RawSocketEvent event) {
    if (event == RawSocketEvent.read) {
      final datagram = client.receive();
      if (datagram != null) {
        replies.add(utf8.decode(datagram.data));
        if (replies.length == 1) {
          client.send(
            utf8.encode('udp-ping-2'),
            InternetAddress.loopbackIPv4,
            server.port,
          );
        } else if (replies.length == 2 && !gotAll.isCompleted) {
          gotAll.complete();
        }
      }
    }
  });

  // Exchange two sequential datagrams to verify POLLIN rearming on UDP reads.
  client.send(
    utf8.encode('udp-ping-1'),
    InternetAddress.loopbackIPv4,
    server.port,
  );
  await gotAll.future.timeout(const Duration(seconds: 5));
  client.close();
  server.close();
  print('udp:${replies.join(",")}');
}

Future<void> _testExactLengthRawRead() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final serverSub = server.listen((Socket conn) async {
    unawaited(conn.drain<void>());
    conn.add(utf8.encode('ABCD'));
    await conn.flush();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    conn.add(utf8.encode('EFGH'));
    await conn.flush();
    await conn.close();
  });

  final client = await RawSocket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  final chunks = <String>[];
  final done = Completer<void>();
  client.listen((RawSocketEvent event) {
    if (event == RawSocketEvent.read) {
      final data = client.read(4);
      if (data != null) chunks.add(utf8.decode(data));
    } else if (event == RawSocketEvent.readClosed) {
      client.close();
      if (!done.isCompleted) done.complete();
    }
  });

  await done.future.timeout(const Duration(seconds: 5));
  await serverSub.cancel();
  await server.close();
  print('exact-read:${chunks.join()}');
}

Future<void> _testSyncSocket() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final serverSub = server.listen((Socket conn) {
    conn.listen((Uint8List data) {
      conn.add(data);
      conn.close();
    });
  });

  // Run the blocking synchronous socket on a separate isolate so this isolate's
  // event loop remains free to accept and echo on the loopback ServerSocket.
  final port = server.port;
  final received = await Isolate.run(() {
    final sync = RawSynchronousSocket.connectSync(
      InternetAddress.loopbackIPv4,
      port,
    );
    try {
      sync.writeFromSync(utf8.encode('sync-ok'));
      final bytes = <int>[];
      while (bytes.length < 7) {
        final chunk = sync.readSync(64);
        if (chunk == null || chunk.isEmpty) break;
        bytes.addAll(chunk);
      }
      return utf8.decode(bytes);
    } finally {
      sync.closeSync();
    }
  }).timeout(const Duration(seconds: 5));

  await serverSub.cancel();
  await server.close();
  print('sync:$received');
}

Future<void> _testDnsAndRefusalAndIpv6() async {
  final numeric = await InternetAddress.lookup('127.0.0.1');
  print('lookup-numeric:${numeric.first.address}');
  final local = await InternetAddress.lookup('LocalHost.');
  final v6 = await InternetAddress.lookup(
    '::1',
    type: InternetAddressType.IPv6,
  );
  print('lookup-local:${local.single.address}:${v6.single.address}');
  var wrongFamily = false;
  try {
    await InternetAddress.lookup('::1', type: InternetAddressType.IPv4);
  } on SocketException {
    wrongFamily = true;
  }
  print('lookup-wrong-family:$wrongFamily');

  var unknownFailed = false;
  try {
    await InternetAddress.lookup('nonexistent.invalid');
  } on SocketException {
    unknownFailed = true;
  }
  print('lookup-unknown:$unknownFailed');

  // Obtain an unused port and immediately close it to verify connect refusal.
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final closedPort = probe.port;
  await probe.close();

  var refused = false;
  try {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      closedPort,
      timeout: const Duration(seconds: 3),
    );
    socket.destroy();
  } on SocketException {
    refused = true;
  }
  print('connect-refused:$refused');

  final parsedV6 = InternetAddress.tryParse('::1');
  final mappedV6 = InternetAddress.tryParse('::ffff:127.0.0.1');
  print(
    'ipv6-parse:${parsedV6?.type == InternetAddressType.IPv6}:'
    '${mappedV6?.address}',
  );

  final interfaces = await NetworkInterface.list(
    includeLoopback: true,
    type: InternetAddressType.IPv4,
  );
  final hasLoopback = interfaces.any(
    (iface) => iface.addresses.any((addr) => addr.address == '127.0.0.1'),
  );
  print('interfaces-loopback:$hasLoopback');
}

Future<void> main() async {
  await _testTcpEcho64KiB();
  await _testHalfClose();
  await _testPeerCloseDuringWrite();
  await _testUdpRoundTrip();
  await _testExactLengthRawRead();
  await _testSyncSocket();
  await _testDnsAndRefusalAndIpv6();
}
