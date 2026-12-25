import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/targets/ctr/paired_link.dart';
import 'package:test/test.dart';

String _tag(List<int> key, String nonce, String message) =>
    Hmac(sha256, key).convert(utf8.encode('$nonce $message')).toString();

Stream<String> _lines(Socket socket) => socket
    .cast<List<int>>()
    .transform(utf8.decoder)
    .transform(const LineSplitter());

void main() {
  final host = InternetAddress.loopbackIPv4;
  late Directory keys;
  late File app;
  late ServerSocket server;
  late PairedLink link;
  final secret = List.generate(32, (i) => i);

  setUp(() async {
    final raw = await Directory.systemTemp.createTemp('paired-link-');
    keys = Directory(await raw.resolveSymbolicLinks());
    if (!Platform.isWindows) {
      await Process.run('chmod', ['0700', keys.path]);
    }
    app = await File('${keys.path}/probe').writeAsString('3DSX');
    server = await ServerSocket.bind(host, 0);
    link = PairedLink(keys: keys, port: server.port);
  });

  tearDown(() async {
    await server.close();
    await keys.delete(recursive: true);
  });

  Future<void> writeKey(List<int> bytes, {String? name}) async {
    final target = File('${keys.path}/${name ?? "127.0.0.1.key"}');
    await target.writeAsBytes(bytes);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['0600', target.path]);
    }
  }

  Future<String?> handleMutualLogin(
    Socket socket,
    String line,
    String serverNonce, {
    List<int>? serverKey,
    bool forgeServerTag = false,
  }) async {
    if (line.startsWith('USER auto ')) {
      final clientNonce = line.substring('USER auto '.length);
      final tag = forgeServerTag
          ? '0' * 64
          : _tag(serverKey ?? secret, clientNonce, '$serverNonce SERVER');
      socket.write('331 $serverNonce $tag\r\n');
      return serverNonce;
    }
    if (line == 'PASS ${_tag(serverKey ?? secret, serverNonce, "LOGIN")}') {
      socket.write('230 Welcome\r\n');
      return serverNonce;
    }
    return null;
  }

  test('discovery only lists a console after mutual login', () async {
    await writeKey(secret);
    final replies = () async {
      await for (final socket in server.take(2)) {
        socket.write('220 dartbrew-link\r\n');
        await for (final line in _lines(socket)) {
          final handled = await handleMutualLogin(socket, line, 'a' * 32);
          if (handled == null) socket.write('530 Rejected\r\n');
        }
        socket.destroy();
      }
    }();
    const wait = Duration(seconds: 5);
    expect(await link.discover(wait).toList(), [host]);
    await writeKey(List.filled(32, 9));
    expect(await link.discover(wait).toList(), isEmpty);
    await replies;
  });

  test('discovery probes online console even after offline key', () async {
    // 192.0.2.1 (TEST-NET-1) drops/times out; 127.0.0.1 answers immediately.
    await writeKey(secret, name: '192.0.2.1.key');
    await writeKey(secret);
    final serving = () async {
      final socket = await server.first;
      socket.write('220 dartbrew-link\r\n');
      await for (final line in _lines(socket)) {
        await handleMutualLogin(socket, line, 'a' * 32);
      }
      socket.destroy();
    }();
    final found = await link.discover(const Duration(seconds: 3)).toList();
    expect(found, [host]);
    await serving;
  });

  test('forged server tag is rejected before sending PASS', () async {
    await writeKey(secret);
    var sawPass = false;
    final serving = () async {
      final socket = await server.first;
      socket.write('220 dartbrew-link\r\n');
      await for (final line in _lines(socket)) {
        if (line.startsWith('PASS ')) sawPass = true;
        await handleMutualLogin(socket, line, 'a' * 32, forgeServerTag: true);
      }
      socket.destroy();
    }();
    await expectLater(
      link.upload(host, app),
      throwsA(
        isA<DartbrewException>().having(
          (e) => e.message,
          'message',
          contains('Server authentication failed'),
        ),
      ),
    );
    await serving;
    expect(sawPass, isFalse);
  });

  test(
    'missing, malformed, and symlink pairing keys fail before upload',
    () async {
      await expectLater(
        link.upload(host, app),
        throwsA(isA<DartbrewException>()),
      );
      await writeKey(utf8.encode('short'));
      await expectLater(
        link.upload(host, app),
        throwsA(isA<DartbrewException>()),
      );
      await writeKey(List.filled(33, 1));
      await expectLater(
        link.upload(host, app),
        throwsA(isA<DartbrewException>()),
      );
      final dotDotMissing = PairedLink(
        keys: Directory('${keys.path}/missing/../real'),
        port: server.port,
      );
      await expectLater(
        dotDotMissing.upload(host, app),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('parent segments'),
          ),
        ),
      );
      final linkFile = File('${keys.path}/127.0.0.2.key');
      try {
        await Link(linkFile.path).create(app.path);
        await expectLater(
          link.upload(InternetAddress('127.0.0.2'), app),
          throwsA(isA<DartbrewException>()),
        );
      } on FileSystemException {
        // Symlinks may require elevation on Windows.
      }
      final realDir = await Directory('${keys.path}/real').create();
      final linkDir = Link('${keys.path}/link-dir');
      try {
        await linkDir.create(realDir.path);
        final linked = PairedLink(
          keys: Directory('${linkDir.path}/nested'),
          port: server.port,
        );
        await expectLater(
          linked.upload(host, app),
          throwsA(
            isA<DartbrewException>().having(
              (e) => e.message,
              'message',
              contains('symbolic links'),
            ),
          ),
        );
        final dotDot = PairedLink(
          keys: Directory('${linkDir.path}/../real'),
          port: server.port,
        );
        await expectLater(
          dotDot.upload(host, app),
          throwsA(
            isA<DartbrewException>().having(
              (e) => e.message,
              'message',
              contains('symbolic links'),
            ),
          ),
        );
      } on FileSystemException {
        // Symlinks may require elevation on Windows.
      }
    },
  );

  test('oversized response line and invalid UTF-8 are rejected', () async {
    await writeKey(secret);
    final serving = () async {
      var index = 0;
      await for (final socket in server.take(3)) {
        if (index == 0) {
          socket.write('A' * (dartbrewLinkMaxLineBytes + 16));
        } else if (index == 1) {
          socket.add([0xff, 0xfe, 0x0a]);
        } else {
          socket.write('\n' * (dartbrewLinkMaxQueuedLines + 4));
        }
        index++;
        await socket.flush();
        socket.destroy();
      }
    }();
    await expectLater(
      link.upload(host, app),
      throwsA(
        isA<DartbrewException>().having(
          (e) => e.message,
          'message',
          contains('exceeded maximum length'),
        ),
      ),
    );
    await expectLater(
      link.upload(host, app),
      throwsA(
        isA<DartbrewException>().having(
          (e) => e.message,
          'message',
          contains('Invalid UTF-8'),
        ),
      ),
    );
    await expectLater(
      link.upload(host, app),
      throwsA(
        isA<DartbrewException>().having(
          (e) => e.message,
          'message',
          contains('Too many queued response lines'),
        ),
      ),
    );
    await serving;
  });

  test('server error replies strip terminal escape sequences', () async {
    await writeKey(secret);
    final serving = () async {
      final socket = await server.first;
      socket.write('530 \x1b[31mspoof\x07\r\n');
      await socket.flush();
      socket.destroy();
    }();
    await expectLater(
      link.upload(host, app),
      throwsA(
        isA<DartbrewException>().having(
          (e) => e.message,
          'message',
          'dartbrew-link: 530 ?[31mspoof?',
        ),
      ),
    );
    await serving;
  });

  test(
    'an interrupted run returns without completion and rejects forged LAST',
    () async {
      await writeKey(secret);
      final id = 'a' * 32;
      final other = 'b' * 32;
      final serving = () async {
        var i = 0;
        await for (final socket in server.take(4)) {
          final nonce = '${i + 1}'.padLeft(32, '0');
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            expect(line, 'SITE LAST');
            final reply = switch (i++) {
              0 => '200 ${"0" * 64} $id\r\n',
              1 =>
                '200 ${_tag(secret, nonce, "LAST interrupted:$other")} interrupted:$other\r\n',
              2 =>
                '200 ${_tag(secret, nonce, "LAST interrupted:$id")} interrupted:$id\r\n',
              _ => '200 ${_tag(secret, nonce, "LAST $id")} $id\r\n',
            };
            socket.write(reply);
          }
          socket.destroy();
        }
      }();
      await expectLater(
        link.waitForReturn(host, id),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('Unauthenticated SITE LAST'),
          ),
        ),
      );
      await expectLater(
        link.waitForReturn(host, id),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('before cleanup'),
          ),
        ),
      );
      await link.waitForReturn(host, id);
      await serving;
    },
  );

  test(
    'waitForReturn converts missing key error and respects returnTimeout',
    () async {
      final shortLink = PairedLink(
        keys: keys,
        port: server.port,
        returnTimeout: const Duration(milliseconds: 250),
      );
      await expectLater(
        shortLink.waitForReturn(host, 'a' * 32),
        throwsA(isA<DartbrewException>()),
      );
      await writeKey(secret);
      await expectLater(
        shortLink.waitForReturn(host, 'a' * 32),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('Could not confirm'),
          ),
        ),
      );
    },
  );

  test(
    'non-cached PASV/REST/STOR/COMMIT works on custom port and retries 426',
    () async {
      await writeKey(secret);
      final digest = sha256.convert(utf8.encode('3DSX')).toString();
      final received = <int>[];
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      var putAttempt = 0;

      final serving = () async {
        await for (final socket in server.take(3)) {
          final nonce = 'c' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUT $digest 4') {
              putAttempt++;
              socket.write('200 ${putAttempt == 1 ? 0 : 2}\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line.startsWith('REST ')) {
              socket.write('350 Offset set\r\n');
            } else if (line == 'STOR $digest.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              final bytes = await data.fold<List<int>>(
                [],
                (a, b) => a..addAll(b),
              );
              data.destroy();
              if (putAttempt == 1) {
                received.addAll(bytes.take(2));
                socket.write('426 Interrupted\r\n');
              } else {
                received.addAll(bytes);
                socket.write('226 Complete\r\n');
              }
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              socket.write('200 Launch scheduled\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.upload(host, app);
      await serving;
      expect(putAttempt, 2);
      expect(utf8.decode(received), '3DSX');
    },
  );

  test(
    '452 insufficient space is not retried and bad PASV port is rejected',
    () async {
      await writeKey(secret);
      final digest = sha256.convert(utf8.encode('3DSX')).toString();
      var attempts = 0;
      final serving = () async {
        await for (final socket in server.take(2)) {
          final nonce = 'd' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUT $digest 4') {
              attempts++;
              socket.write(attempts == 1 ? '452 Full\r\n' : '200 0\r\n');
            } else if (line == 'PASV') {
              socket.write('227 Passive (127,0,0,1,300,1)\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await expectLater(
        link.upload(host, app),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'm',
            contains('452'),
          ),
        ),
      );
      expect(attempts, 1);
      await expectLater(
        link.upload(host, app),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'm',
            contains('passive port'),
          ),
        ),
      );
      await serving;
    },
  );

  test(
    'SITE RUN disconnect reports launch unconfirmed without retrying',
    () async {
      await writeKey(secret);
      final digest = sha256.convert(utf8.encode('3DSX')).toString();
      var runCount = 0;
      final serving = () async {
        await for (final socket in server.take(2)) {
          final nonce = 'e' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUT $digest 4') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              runCount++;
              socket.destroy();
              break;
            }
          }
        }
      }();
      await expectLater(
        link.upload(host, app),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('Launch unconfirmed'),
          ),
        ),
      );
      await serving;
      expect(runCount, 1);
    },
  );

  test(
    'cached app launch signs the callback marker and rejects NUL args',
    () async {
      await writeKey(secret);
      final digest = sha256.convert(utf8.encode('3DSX'));
      await expectLater(
        link.upload(host, app, arguments: ['bad\x00arg']),
        throwsA(isA<DartbrewException>()),
      );
      final requests = <String>[];
      final serving = () async {
        await for (final socket in server.take(2)) {
          final nonce = requests.isEmpty ? 'a' * 32 : 'b' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            requests.add(line);
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUT $digest 4') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              final fields = line.split(' ');
              expect(
                fields[2],
                _tag(secret, nonce, 'RUN $digest ${fields.last}'),
              );
              final bytes = <int>[
                for (var i = 0; i < fields.last.length; i += 2)
                  int.parse(fields.last.substring(i, i + 2), radix: 16),
              ];
              expect(
                utf8.decode(bytes),
                'two words\x00猫\x00--dartbrew-link=peer\x00',
              );
              socket.write('200 Launch scheduled\r\n');
            } else {
              socket.write('530 Rejected\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.upload(host, app, arguments: ['two words', '猫']);
      await serving;
      expect(requests.where((s) => s.startsWith('SITE RUN')), hasLength(1));
    },
  );

  test('validateRosalinaArguments rejects oversized blocks and NULs', () {
    expect(
      () => validateRosalinaArguments(['--ctr-run=run_id=${"a" * 32}']),
      returnsNormally,
    );
    expect(
      () => validateRosalinaArguments(['--ctr-args=${"a" * 1000}']),
      throwsA(isA<DartbrewException>()),
    );
    expect(
      () => validateRosalinaArguments(['a\x00b']),
      throwsA(isA<DartbrewException>()),
    );
  });
}
