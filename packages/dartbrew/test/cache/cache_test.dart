import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartbrew/src/cache/cache.dart';
import 'package:dartbrew/src/cache/cache_lock.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Future<void> _abandonBuild((String, SendPort) request) async {
  final (path, started) = request;
  await NativeCache(Directory(path)).getOrBuild('sample', (stage) async {
    File(p.join(stage.path, 'partial')).writeAsStringSync('partial');
    started.send(true);
    await ReceivePort().first;
  });
}

Future<void> _buildWithOpenOutput((String, SendPort) request) async {
  final (root, ready) = request;
  await BuildProcesses.scoped(startProcess, (processes) async {
    await NativeCache(Directory(root)).getOrBuild('sample', (stage) async {
      final tool = await processes.start('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r"$file = [IO.File]::Open('runtime.o', 'Create', 'Write', 'None');"
            r"[Console]::WriteLine('open'); Start-Sleep -Seconds 30; $file.Dispose()",
      ], workingDirectory: stage.path);
      await tool.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'open');
      ready.send(true);
      await tool.exitCode;
    }, windowsJobName: processes.windowsJobName);
  });
}

void main() {
  late Directory root;
  late NativeCache cache;
  setUp(() {
    root = Directory.systemTemp.createTempSync('dartbrew-cache-test-');
    cache = NativeCache(root);
    addTearDown(() => root.deleteSync(recursive: true));
  });

  test('only publishes a completed build and reuses it', () async {
    final entry = await cache.getOrBuild('a', (work) async {
      File(p.join(work.path, 'runtime.a')).writeAsStringSync('complete');
    });
    expect(
      File(p.join(entry.path, 'runtime.a')).readAsStringSync(),
      'complete',
    );
    final reused = await cache.getOrBuild('a', (_) async => fail('rebuilt'));
    expect(reused.path, entry.path);
  });

  test('refuses non-directory cache entry', () async {
    File(p.join(root.path, 'bad')).writeAsStringSync('not a directory');
    await expectLater(
      cache.getOrBuild('bad', (_) async => fail('should not build')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('supports relative native cache root paths', () async {
    final parent = Directory('.dart_tool')..createSync(recursive: true);
    final relDir = parent.createTempSync('dartbrew-cache-rel-');
    addTearDown(() => relDir.deleteSync(recursive: true));
    final relativeRoot = p.relative(relDir.path);
    expect(p.isAbsolute(relativeRoot), isFalse);
    final relativeCache = NativeCache(Directory(relativeRoot));
    final entry = await relativeCache.getOrBuild('rel', (work) async {
      File(p.join(work.path, 'runtime.a')).writeAsStringSync('relative');
    });
    expect(
      File(p.join(entry.path, 'runtime.a')).readAsStringSync(),
      'relative',
    );
    final reused = await relativeCache.getOrBuild(
      'rel',
      (_) async => fail('rebuilt'),
    );
    expect(reused.path, entry.path);
  });

  test('refuses directory placed at lockfile path', () async {
    Directory(
      p.join(root.path, '.locks', 'dirlock'),
    ).createSync(recursive: true);
    await expectLater(
      cache.getOrBuild('dirlock', (_) async => fail('should not build')),
      throwsA(isA<FileSystemException>()),
    );
  });

  Map<String, String> userCacheEnv(Directory baseDir) {
    if (Platform.isWindows) {
      return {'LOCALAPPDATA': baseDir.path};
    }
    if (Platform.isMacOS) {
      Directory(
        p.join(baseDir.path, 'Library', 'Caches'),
      ).createSync(recursive: true);
      return {'HOME': baseDir.path};
    }
    return {'XDG_CACHE_HOME': baseDir.path};
  }

  String userCacheLocation(Directory baseDir) {
    if (Platform.isMacOS) {
      return p.join(baseDir.path, 'Library', 'Caches');
    }
    return baseDir.path;
  }

  if (Platform.isWindows) {
    void createLink(String flag, String linkPath, String targetPath) {
      final result = Process.runSync('cmd', [
        '/c',
        'mklink',
        flag,
        linkPath,
        targetPath,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }

    void removeJunctionOnTearDown(String path) {
      addTearDown(() {
        final link = Link(path);
        if (link.existsSync()) link.deleteSync();
      });
    }

    test('refuses Windows junction as cache root', () async {
      final target = Directory(p.join(root.path, 'target'))..createSync();
      final junctionPath = p.join(root.path, 'root-junction');
      createLink('/J', junctionPath, target.path);
      removeJunctionOnTearDown(junctionPath);
      await expectLater(
        NativeCache(
          Directory(junctionPath),
        ).getOrBuild('a', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.listSync(), isEmpty);
    });

    test('refuses Windows junction as .locks directory', () async {
      final target = Directory(p.join(root.path, 'locks-target'))..createSync();
      final locksPath = p.join(root.path, '.locks');
      createLink('/J', locksPath, target.path);
      removeJunctionOnTearDown(locksPath);
      await expectLater(
        cache.getOrBuild('a', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.listSync(), isEmpty);
    });

    test(
      'refuses Windows junction at NativeCache.forUser dartbrew parent',
      () async {
        final base = Directory(p.join(root.path, 'local'))..createSync();
        final env = userCacheEnv(base);
        final target = Directory(p.join(root.path, 'target'))..createSync();
        final dartbrewPath = p.join(userCacheLocation(base), 'dartbrew');
        createLink('/J', dartbrewPath, target.path);
        removeJunctionOnTearDown(dartbrewPath);
        await expectLater(
          NativeCache.forUser(
            environment: env,
          ).getOrBuild('a', (_) async => fail('should not build')),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.listSync(), isEmpty);
      },
    );

    test('refuses Windows hardlink at lockfile path', () async {
      final external = File(p.join(root.path, 'external.txt'))
        ..writeAsStringSync('keep');
      final locksDir = Directory(p.join(root.path, '.locks'))..createSync();
      final hardlinkPath = p.join(locksDir.path, 'hardlink');
      createLink('/H', hardlinkPath, external.path);
      await expectLater(
        cache.getOrBuild('hardlink', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(external.readAsStringSync(), 'keep');
    });

    test(
      'withCacheLock directly refuses junctions, hardlinks, and invalid Windows paths',
      () async {
        final target = Directory(p.join(root.path, 'target'))..createSync();
        final rootJunction = p.join(root.path, 'direct-root-j');
        createLink('/J', rootJunction, target.path);
        removeJunctionOnTearDown(rootJunction);
        await expectLater(
          withCacheLock(
            Directory(rootJunction),
            const ['.locks', 'k'],
            null,
            null,
            () async => fail('should not run'),
            checkAnchorNotLink: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.listSync(), isEmpty);

        final directBase = Directory(p.join(root.path, 'direct-base'))
          ..createSync();
        final locksJunction = p.join(directBase.path, '.locks');
        createLink('/J', locksJunction, target.path);
        removeJunctionOnTearDown(locksJunction);
        await expectLater(
          withCacheLock(
            directBase,
            const ['.locks', 'k'],
            null,
            null,
            () async => fail('should not run'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.listSync(), isEmpty);

        final external = File(p.join(root.path, 'direct-external.txt'))
          ..writeAsStringSync('keep');
        final realLocks = Directory(p.join(root.path, 'real-locks'))
          ..createSync();
        createLink('/H', p.join(realLocks.path, 'k'), external.path);
        await expectLater(
          withCacheLock(
            root,
            const ['real-locks', 'k'],
            null,
            null,
            () async => fail('should not run'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(external.readAsStringSync(), 'keep');

        for (final badAnchor in [
          r'\\.\NUL',
          r'\\?\pipe\dartbrew-test',
          r'\\?\GLOBALROOT\Device\HarddiskVolume1',
        ]) {
          await expectLater(
            withCacheLock(
              Directory(badAnchor),
              const ['k'],
              null,
              null,
              () async => fail('should not run'),
            ),
            throwsA(isA<FileSystemException>()),
          );
        }
        for (final badSegment in ['bad.', 'bad ']) {
          await expectLater(
            withCacheLock(
              root,
              [badSegment],
              null,
              null,
              () async => fail('should not run'),
            ),
            throwsA(isA<FileSystemException>()),
          );
        }
      },
    );

    test(
      'withCacheLock pins intermediate directory against rename on Windows',
      () async {
        final locksDir = Directory(p.join(root.path, '.locks'))..createSync();
        final movedPath = p.join(root.path, '.locks-moved');
        await withCacheLock(
          root,
          const ['.locks', 'pinned'],
          null,
          null,
          () async {
            expect(
              () => locksDir.renameSync(movedPath),
              throwsA(isA<FileSystemException>()),
            );
          },
        );
        expect(locksDir.existsSync(), isTrue);
        expect(Directory(movedPath).existsSync(), isFalse);
      },
    );
  }

  if (!Platform.isWindows) {
    test('refuses symlink as cache root', () async {
      final target = Directory(p.join(root.path, 'target'))..createSync();
      final link = Link(p.join(root.path, 'root-link'))
        ..createSync(target.path);
      await expectLater(
        NativeCache(
          Directory(link.path),
        ).getOrBuild('a', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.listSync(), isEmpty);
    });

    test('refuses symlink as .locks directory', () async {
      final target = Directory(p.join(root.path, 'locks-target'))..createSync();
      Link(p.join(root.path, '.locks')).createSync(target.path);
      await expectLater(
        cache.getOrBuild('a', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.listSync(), isEmpty);
    });

    test('refuses symlink at NativeCache.forUser dartbrew parent', () async {
      final base = Directory(p.join(root.path, 'xdg'))..createSync();
      final env = userCacheEnv(base);
      final target = Directory(p.join(root.path, 'target'))..createSync();
      Link(p.join(userCacheLocation(base), 'dartbrew')).createSync(target.path);
      await expectLater(
        NativeCache.forUser(
          environment: env,
        ).getOrBuild('a', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.listSync(), isEmpty);
    });

    test('refuses symlink at lockfile path', () async {
      final external = File(p.join(root.path, 'external.txt'))
        ..writeAsStringSync('keep');
      final locksDir = Directory(p.join(root.path, '.locks'))..createSync();
      Link(p.join(locksDir.path, 'symlink')).createSync(external.path);
      await expectLater(
        cache.getOrBuild('symlink', (_) async => fail('should not build')),
        throwsA(isA<FileSystemException>()),
      );
      expect(external.readAsStringSync(), 'keep');
    });

    test(
      'withCacheLock directly refuses symlinks, hardlinks, and FIFOs',
      () async {
        final target = Directory(p.join(root.path, 'target'))..createSync();
        final rootLink = Link(p.join(root.path, 'direct-root-link'))
          ..createSync(target.path);
        await expectLater(
          withCacheLock(
            Directory(rootLink.path),
            const ['.locks', 'k'],
            null,
            null,
            () async => fail('should not run'),
            checkAnchorNotLink: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.listSync(), isEmpty);

        final directBase = Directory(p.join(root.path, 'direct-base'))
          ..createSync();
        Link(p.join(directBase.path, '.locks')).createSync(target.path);
        await expectLater(
          withCacheLock(
            directBase,
            const ['.locks', 'k'],
            null,
            null,
            () async => fail('should not run'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(target.listSync(), isEmpty);

        final external = File(p.join(root.path, 'direct-external.txt'))
          ..writeAsStringSync('keep');
        final realLocks = Directory(p.join(root.path, 'real-locks'))
          ..createSync();
        final symLeaf = p.join(realLocks.path, 'sym');
        Link(symLeaf).createSync(external.path);
        await expectLater(
          withCacheLock(
            root,
            const ['real-locks', 'sym'],
            null,
            null,
            () async => fail('should not run'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(external.readAsStringSync(), 'keep');

        final hardLeaf = p.join(realLocks.path, 'hard');
        final lnResult = Process.runSync('ln', [external.path, hardLeaf]);
        expect(lnResult.exitCode, 0, reason: '${lnResult.stderr}');
        await expectLater(
          withCacheLock(
            root,
            const ['real-locks', 'hard'],
            null,
            null,
            () async => fail('should not run'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(external.readAsStringSync(), 'keep');

        final fifoLeaf = p.join(realLocks.path, 'fifo');
        final fifoResult = Process.runSync('mkfifo', [fifoLeaf]);
        expect(fifoResult.exitCode, 0, reason: '${fifoResult.stderr}');
        await expectLater(
          withCacheLock(
            root,
            const ['real-locks', 'fifo'],
            null,
            null,
            () async => fail('should not run'),
          ).timeout(const Duration(seconds: 5)),
          throwsA(isA<FileSystemException>()),
        );
      },
    );
  }

  test('failure after writing leaves no reusable entry or scratch', () async {
    await expectLater(
      cache.getOrBuild('a', (work) async {
        File(p.join(work.path, 'half')).writeAsStringSync('');
        throw const FileSystemException('interrupted');
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(root.listSync().map((f) => p.basename(f.path)), ['.locks']);
  });

  test(
    'only one builder runs for concurrent misses in the same isolate',
    () async {
      final entered = Completer<void>();
      final finish = Completer<void>();
      final first = cache.getOrBuild('a', (work) async {
        File(p.join(work.path, 'artifact')).writeAsStringSync('one');
        entered.complete();
        await finish.future;
      });
      await entered.future;
      final second = cache.getOrBuild(
        'a',
        (_) async => fail('duplicate builder'),
      );
      finish.complete();
      final winner = await first;
      expect((await second).path, winner.path);
      expect(File(p.join(winner.path, 'artifact')).readAsStringSync(), 'one');
    },
  );

  test(
    'an interrupted waiter neither runs nor cancels the active builder',
    () async {
      final started = Completer<void>(), finish = Completer<void>();
      final first = cache.getOrBuild('a', (dir) async {
        started.complete();
        await finish.future;
        File(p.join(dir.path, 'artifact')).writeAsStringSync('complete');
      });
      await started.future;
      var interrupted = false;
      final waiting = cache.getOrBuild(
        'a',
        (_) async => fail('duplicate build'),
        checkCancelled: () {
          if (interrupted) throw StateError('interrupted');
        },
      );
      interrupted = true;
      try {
        await expectLater(waiting, throwsStateError);
      } finally {
        finish.complete();
      }
      expect(
        File(p.join((await first).path, 'artifact')).readAsStringSync(),
        'complete',
      );
    },
  );

  for (final (description, build) in [
    (
      'a killed builder isolate releases its lock in the live VM',
      _abandonBuild,
    ),
    if (Platform.isWindows)
      (
        'waiter recovers staging held open by a dead builder’s native tool',
        _buildWithOpenOutput,
      ),
  ]) {
    test(description, () async {
      final started = ReceivePort();
      final exited = ReceivePort();
      addTearDown(started.close);
      addTearDown(exited.close);
      final owner = await Isolate.spawn(build, (
        root.path,
        started.sendPort,
      ), onExit: exited.sendPort);
      addTearDown(() => owner.kill(priority: Isolate.immediate));
      await started.first.timeout(const Duration(seconds: 15));
      final contended = Completer<void>();
      var checks = 0;
      final waiter = cache.getOrBuild(
        'sample',
        (stage) async {
          File(p.join(stage.path, 'complete')).writeAsStringSync('replacement');
        },
        checkCancelled: () {
          if (++checks == 3) contended.complete();
        },
      );
      await contended.future.timeout(const Duration(seconds: 10));
      owner.kill(priority: Isolate.immediate);
      await exited.first.timeout(const Duration(seconds: 10));
      final entry = await waiter.timeout(const Duration(seconds: 10));
      expect(
        File(p.join(entry.path, 'complete')).readAsStringSync(),
        'replacement',
      );
      expect(
        root.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['.locks', 'sample']),
      );
    });
  }

  Future<({Process process, StreamIterator<String> output})> worker(
    String label, {
    bool hold = false,
  }) async {
    final proc = await Process.start(Platform.resolvedExecutable, [
      File('test/support/cache_worker.dart').absolute.path,
      root.path,
      label,
      if (hold) 'hold',
    ]);
    final errors = proc.stderr.transform(utf8.decoder).join();
    final output = StreamIterator(
      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    addTearDown(() async {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      await output.cancel();
      final message = await errors;
      if (message.isNotEmpty) fail(message);
    });
    return (process: proc, output: output);
  }

  Future<void> next(StreamIterator<String> output, String expected) async {
    expect(
      await output.moveNext().timeout(const Duration(seconds: 20)),
      isTrue,
    );
    expect(output.current, expected);
  }

  for (final crash in [false, true]) {
    test(
      crash
          ? 'waiter recovers after another process dies mid-build'
          : 'two processes on the same miss compile once',
      () async {
        final first = await worker('owner', hold: true);
        await next(first.output, 'building');
        final second = await worker('waiter');
        await next(second.output, 'contended');
        if (crash) {
          first.process.kill(ProcessSignal.sigkill);
          await first.process.exitCode;
          await next(second.output, 'building');
          await next(second.output, 'read:waiter');
        } else {
          first.process.stdin.writeln('finish');
          await first.process.stdin.flush();
          await next(first.output, 'read:owner');
          await next(second.output, 'read:owner');
        }
        expect(await second.process.exitCode, 0);
        expect(
          root.listSync().map((f) => p.basename(f.path)),
          unorderedEquals(['.locks', 'sample']),
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
