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
    'non-cached PASV/REST/STOR/COMMIT falls back on 502, retries 426, and launches in same session',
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
      var runCount = 0;
      var putzCount = 0;
      final progress = <(int, int)>[];

      final serving = () async {
        await for (final socket in server.take(2)) {
          final nonce = 'c' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest 4') {
              putzCount++;
              socket.write('502 Unsupported\r\n');
            } else if (line == 'SITE PUT $digest 4') {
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
              runCount++;
              socket.write('200 Launch scheduled\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.upload(host, app, onProgress: (s, t) => progress.add((s, t)));
      await serving;
      expect(putzCount, 2);
      expect(putAttempt, 2);
      expect(runCount, 1);
      expect(utf8.decode(received), '3DSX');
      expect(progress.last, (4, 4));
    },
  );

  test(
    'SITE PUTZ uploads zlib-compressed payload and launches in one session',
    () async {
      await writeKey(secret);
      final payload = utf8.encode('3DSX' * 5000);
      final bigApp = await File('${keys.path}/big-probe').writeAsBytes(payload);
      final digest = sha256.convert(payload).toString();
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      final compressed = <int>[];
      final progress = <(int, int)>[];
      var sawRest = false;
      var runCount = 0;
      var connections = 0;

      final serving = () async {
        await for (final socket in server.take(1)) {
          connections++;
          final nonce = 'f' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest ${payload.length}') {
              socket.write('200 0\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line.startsWith('REST ')) {
              sawRest = true;
              socket.write('501 Unexpected REST\r\n');
            } else if (line == 'STOR $digest.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              compressed.addAll(
                await data.fold<List<int>>([], (a, b) => a..addAll(b)),
              );
              data.destroy();
              socket.write('226 Complete\r\n');
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              runCount++;
              socket.write('200 Launch scheduled\r\n');
            } else {
              socket.write('502 Unexpected $line\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.upload(
        host,
        bigApp,
        onProgress: (s, t) => progress.add((s, t)),
      );
      await serving;
      expect(connections, 1);
      expect(sawRest, isFalse);
      expect(runCount, 1);
      expect(compressed.length, lessThan(payload.length));
      expect(ZLibCodec().decode(compressed), payload);
      expect(progress.last, (payload.length, payload.length));
    },
  );

  test(
    'SITE PUTZ streams incompressible >192 KiB payload incrementally before EOF',
    () async {
      await writeKey(secret);
      // Deterministic LCG bytes so level-1 zlib cannot collapse the payload.
      var state = 0x12345678;
      final payload = List<int>.generate(200 * 1024, (_) {
        state = (state * 1103515245 + 12345) & 0x7fffffff;
        return (state >> 16) & 0xff;
      });
      final bigApp = await File(
        '${keys.path}/incompressible',
      ).writeAsBytes(payload);
      final digest = sha256.convert(payload).toString();
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      final received = <int>[];
      final progress = <(int, int)>[];
      var progressOnFirstChunk = -1;

      final serving = () async {
        await for (final socket in server.take(1)) {
          final nonce = '1' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest ${payload.length}') {
              socket.write('200 0\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line == 'STOR $digest.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              await for (final chunk in data) {
                if (received.isEmpty) {
                  progressOnFirstChunk = progress.isEmpty
                      ? 0
                      : progress.last.$1;
                }
                received.addAll(chunk);
              }
              data.destroy();
              socket.write('226 Complete\r\n');
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              socket.write('200 Launch scheduled\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.upload(
        host,
        bigApp,
        onProgress: (s, t) => progress.add((s, t)),
      );
      await serving;
      expect(ZLibCodec().decode(received), payload);
      expect(progress.length, greaterThanOrEqualTo(3));
      expect(progress.first.$1, lessThan(payload.length));
      expect(progress.last, (payload.length, payload.length));
      expect(progressOnFirstChunk, lessThan(payload.length));
    },
  );

  test(
    'SITE PUTZ rejects non-zero resume offset and retries 426 cleanly',
    () async {
      await writeKey(secret);
      final digest = sha256.convert(utf8.encode('3DSX')).toString();
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      var attempt = 0;
      var runCount = 0;

      final serving = () async {
        await for (final socket in server.take(3)) {
          final nonce = '2' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest 4') {
              attempt++;
              socket.write(attempt == 1 ? '200 2\r\n' : '200 0\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line == 'STOR $digest.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              await data.drain<void>();
              data.destroy();
              socket.write(
                attempt == 2 ? '426 Interrupted\r\n' : '226 Complete\r\n',
              );
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              runCount++;
              socket.write('200 Launch scheduled\r\n');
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
            'message',
            contains('Invalid compressed resume offset'),
          ),
        ),
      );
      await link.upload(host, app);
      await serving;
      expect(attempt, 3);
      expect(runCount, 1);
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
            if (line == 'SITE PUTZ $digest 4') {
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
        await for (final socket in server.take(1)) {
          final nonce = 'e' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest 4') {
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
        await for (final socket in server.take(1)) {
          final nonce = 'a' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            requests.add(line);
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $digest 4') {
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

  test(
    'uploadSplitJit stages runner and dill in one session and launches runner',
    () async {
      await writeKey(secret);
      final kernelBytes = [
        0x90,
        0xab,
        0xcd,
        0xef,
        ...utf8.encode('app-kernel'),
      ];
      final kernel = await File(
        '${keys.path}/app.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(utf8.encode('3DSX')).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      final requests = <String>[];
      final serving = () async {
        await for (final socket in server.take(1)) {
          final nonce = 'a' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            requests.add(line);
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $runnerDigest 4') {
              socket.write('200 ready\r\n');
            } else if (line ==
                'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              final fields = line.split(' ');
              expect(fields[3], runnerDigest);
              socket.write('200 Launch scheduled\r\n');
            } else {
              socket.write('530 Unexpected: $line\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await link.uploadSplitJit(
        host,
        runner: app,
        kernel: kernel,
        arguments: const ['--ctr-run=schema=2'],
      );
      await serving;
      expect(requests.where((s) => s.startsWith('SITE PUTZ ')), [
        'SITE PUTZ $runnerDigest 4',
        'SITE PUTZ $kernelDigest ${kernelBytes.length} dill',
      ]);
      expect(requests.where((s) => s.startsWith('SITE RUN ')), hasLength(1));
    },
  );

  test(
    'uploadSplitJit fails loudly with upgrade prompt on older dartbrew-link',
    () async {
      await writeKey(secret);
      final kernelBytes = [0x90, 0xab, 0xcd, 0xef, ...utf8.encode('old-link')];
      final kernel = await File(
        '${keys.path}/old.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(utf8.encode('3DSX')).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      var sessions = 0;
      final serving = () async {
        await for (final socket in server.take(1)) {
          sessions++;
          final nonce = 'a' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $runnerDigest 4') {
              socket.write('200 ready\r\n');
            } else if (line ==
                'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
              socket.write('502 Unsupported\r\n');
            } else if (line ==
                'SITE PUT $kernelDigest ${kernelBytes.length} dill') {
              socket.write('501 Invalid upload arguments\r\n');
            } else {
              socket.write('530 Unexpected\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await expectLater(
        link.uploadSplitJit(host, runner: app, kernel: kernel),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            allOf(contains('older dartbrew-link'), contains('Update')),
          ),
        ),
      );
      await serving;
      expect(sessions, 1);
    },
  );

  test(
    'uploadSplitJit never replays SITE RUN after ambiguous disconnect',
    () async {
      await writeKey(secret);
      final kernelBytes = [0x90, 0xab, 0xcd, 0xef, ...utf8.encode('drop-run')];
      final kernel = await File(
        '${keys.path}/drop.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(utf8.encode('3DSX')).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      var runCount = 0;
      final serving = () async {
        final socket = await server.first;
        final nonce = 'a' * 32;
        socket.write('220 dartbrew-link\r\n');
        await for (final line in _lines(socket)) {
          if (await handleMutualLogin(socket, line, nonce) != null) continue;
          if (line == 'SITE PUTZ $runnerDigest 4' ||
              line == 'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
            socket.write('200 ready\r\n');
          } else if (line.startsWith('SITE RUN ')) {
            runCount++;
            socket.destroy();
            break;
          }
        }
      }();
      await expectLater(
        link.uploadSplitJit(host, runner: app, kernel: kernel),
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
    'uploadSplitJit streams compressed dill with cached runner and scales progress to kernel size',
    () async {
      await writeKey(secret);
      final runnerBytes = List<int>.filled(64 * 1024, 0x41);
      final cachedRunner = await File(
        '${keys.path}/runner.3dsx',
      ).writeAsBytes(runnerBytes);
      final kernelBytes = [0x90, 0xab, 0xcd, 0xef, ...utf8.encode('k' * 2000)];
      final kernel = await File(
        '${keys.path}/warm-runner.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(runnerBytes).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      final received = <int>[];
      final progress = <(int, int)>[];
      var runCount = 0;

      final serving = () async {
        await for (final socket in server.take(1)) {
          final nonce = '3' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $runnerDigest ${runnerBytes.length}') {
              socket.write('200 ready\r\n');
            } else if (line ==
                'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
              socket.write('200 0\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line == 'STOR $kernelDigest.dill.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              received.addAll(
                await data.fold<List<int>>([], (a, b) => a..addAll(b)),
              );
              data.destroy();
              socket.write('226 Complete\r\n');
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              final fields = line.split(' ');
              expect(fields[3], runnerDigest);
              runCount++;
              socket.write('200 Launch scheduled\r\n');
            } else {
              socket.write('530 Unexpected: $line\r\n');
            }
          }
          socket.destroy();
        }
      }();

      await link.uploadSplitJit(
        host,
        runner: cachedRunner,
        kernel: kernel,
        onProgress: (sent, total) => progress.add((sent, total)),
      );
      await serving;
      expect(ZLibCodec().decode(received), kernelBytes);
      expect(runCount, 1);
      expect(progress, isNotEmpty);
      expect(progress.every((p) => p.$2 == kernelBytes.length), isTrue);
      expect(progress.last, (kernelBytes.length, kernelBytes.length));
    },
  );

  test(
    'uploadSplitJit spans runner and kernel progress when both are transferred',
    () async {
      await writeKey(secret);
      final runnerBytes = utf8.encode('R' * 4096);
      final kernelBytes = [0x90, 0xab, 0xcd, 0xef, ...utf8.encode('K' * 2048)];
      final coldRunner = await File(
        '${keys.path}/cold-runner.3dsx',
      ).writeAsBytes(runnerBytes);
      final kernel = await File(
        '${keys.path}/cold-app.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(runnerBytes).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      final totalBytes = runnerBytes.length + kernelBytes.length;
      final dataPort = server.port + 1;
      final dataServer = await ServerSocket.bind(host, dataPort);
      final dataSockets = StreamIterator(dataServer);
      addTearDown(() async {
        await dataSockets.cancel();
        await dataServer.close();
      });
      final receivedRunner = <int>[];
      final receivedKernel = <int>[];
      final progress = <(int, int)>[];

      final serving = () async {
        await for (final socket in server.take(1)) {
          final nonce = '4' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $runnerDigest ${runnerBytes.length}' ||
                line == 'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
              socket.write('200 0\r\n');
            } else if (line == 'PASV') {
              socket.write(
                '227 Passive (127,0,0,1,${dataPort ~/ 256},${dataPort % 256})\r\n',
              );
            } else if (line == 'STOR $runnerDigest.part' ||
                line == 'STOR $kernelDigest.dill.part') {
              socket.write('150 Transferring\r\n');
              expect(await dataSockets.moveNext(), isTrue);
              final data = dataSockets.current;
              final bytes = await data.fold<List<int>>(
                [],
                (a, b) => a..addAll(b),
              );
              data.destroy();
              if (line.endsWith('.dill.part')) {
                receivedKernel.addAll(bytes);
              } else {
                receivedRunner.addAll(bytes);
              }
              socket.write('226 Complete\r\n');
            } else if (line == 'SITE COMMIT') {
              socket.write('200 ready\r\n');
            } else if (line.startsWith('SITE RUN ')) {
              socket.write('200 Launch scheduled\r\n');
            } else {
              socket.write('530 Unexpected: $line\r\n');
            }
          }
          socket.destroy();
        }
      }();

      await link.uploadSplitJit(
        host,
        runner: coldRunner,
        kernel: kernel,
        onProgress: (sent, total) => progress.add((sent, total)),
      );
      await serving;
      expect(ZLibCodec().decode(receivedRunner), runnerBytes);
      expect(ZLibCodec().decode(receivedKernel), kernelBytes);
      expect(progress, isNotEmpty);
      expect(progress.every((p) => p.$2 == totalBytes), isTrue);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i].$1, greaterThanOrEqualTo(progress[i - 1].$1));
      }
      expect(progress.first.$1, runnerBytes.length);
      expect(progress.last, (totalBytes, totalBytes));
    },
  );

  test(
    'uploadSplitJit surfaces direct 501 reply on SITE PUTZ dill without upgrade prompt',
    () async {
      await writeKey(secret);
      final kernelBytes = [0x90, 0xab, 0xcd, 0xef, ...utf8.encode('bad-putz')];
      final kernel = await File(
        '${keys.path}/bad-putz.dill',
      ).writeAsBytes(kernelBytes);
      final runnerDigest = sha256.convert(utf8.encode('3DSX')).toString();
      final kernelDigest = sha256.convert(kernelBytes).toString();
      var sawPlainPut = false;
      final serving = () async {
        await for (final socket in server.take(1)) {
          final nonce = '5' * 32;
          socket.write('220 dartbrew-link\r\n');
          await for (final line in _lines(socket)) {
            if (await handleMutualLogin(socket, line, nonce) != null) continue;
            if (line == 'SITE PUTZ $runnerDigest 4') {
              socket.write('200 ready\r\n');
            } else if (line ==
                'SITE PUTZ $kernelDigest ${kernelBytes.length} dill') {
              socket.write('501 Invalid kernel size\r\n');
            } else if (line.startsWith('SITE PUT ')) {
              sawPlainPut = true;
              socket.write('501 Should not fallback\r\n');
            } else {
              socket.write('530 Unexpected\r\n');
            }
          }
          socket.destroy();
        }
      }();
      await expectLater(
        link.uploadSplitJit(host, runner: app, kernel: kernel),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('501 Invalid kernel size'),
              isNot(contains('older dartbrew-link')),
            ),
          ),
        ),
      );
      await serving;
      expect(sawPlainPut, isFalse);
    },
  );
}
