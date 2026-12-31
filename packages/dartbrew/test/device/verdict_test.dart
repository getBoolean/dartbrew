import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/stream.dart';
import 'package:dartbrew/src/device/verdict.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

typedef Case = ({
  String name,
  Map<String, Object?> identity,
  List<String> lines,
  Observation? observation,
  Outcome outcome,
  String? reason,
  List<String> output,
  int? exitCode,
});

final vectors = _loadVectors();

List<Case> _loadVectors() {
  // Tests run with the package root as the working directory.
  final file = File(
    p.join(Directory.current.path, 'test', 'data', 'verdict_vectors.json'),
  );
  final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  Case parse(Map<String, Object?> c) {
    final expect = c['expect']! as Map<String, Object?>;
    final observation = c['observation'] as String?;
    return (
      name: c['name']! as String,
      identity: c['identity']! as Map<String, Object?>,
      lines: (c['lines']! as List<Object?>).cast<String>(),
      observation: observation == null
          ? null
          : Observation.values.byName(observation),
      outcome: Outcome.values.byName(expect['outcome']! as String),
      reason: expect['reason'] as String?,
      output: (expect['output']! as List<Object?>).cast<String>(),
      exitCode: expect['exit_code'] as int?,
    );
  }

  return [
    for (final c in json['cases']! as List<Object?>)
      parse(c! as Map<String, Object?>),
  ];
}

/// The run identity a vector's `identity` object describes.
RunIdentity runIdentityFrom(Map<String, Object?> json) => RunIdentity(
  schema: json['schema']! as int,
  runId: json['run_id']! as String,
  fixture: json['fixture']! as String,
  mode: BuildMode.values.byName(json['mode']! as String),
  compatibility: json['compatibility']! as String,
  artifactSha256: json['artifact_sha256']! as String,
  buildId: json['build_id']! as String,
  environment: RunEnvironment.values.byName(json['environment']! as String),
);

List<int> journalBytes(List<String> lines) => utf8.encode(lines.join('\n'));

Verdict verdictOf(
  Map<String, Object?> identity,
  List<List<int>> chunks, [
  Observation? observation,
]) {
  final parser = RuntimeLineParser();
  final accumulator = VerdictAccumulator(runIdentityFrom(identity));
  for (final chunk in chunks) {
    parser.feed(chunk).forEach(accumulator.add);
  }
  parser.close().forEach(accumulator.add);
  return accumulator.finish(observation);
}

/// Feeds [lines] whole and returns the output texts offered for printing.
List<String> printedFrom(VerdictAccumulator accumulator, List<String> lines) {
  final parser = RuntimeLineParser();
  return [
    for (final l in parser.feed(utf8.encode('${lines.join('\n')}\n')))
      accumulator.add(l),
  ].whereType<String>().toList();
}

Map<String, Object?> record(Map<String, Object?> identity, String event) => {
  'event': event,
  'run_id': identity['run_id'],
};

String line(Map<String, Object?> record) =>
    '${RuntimeLineParser.prefix}${jsonEncode(record)}';

void main() {
  test('vectors are loaded', () => expect(vectors.length, greaterThan(30)));

  group('vectors', () {
    for (final c in vectors) {
      test(c.name, () {
        final verdict = verdictOf(c.identity, [
          journalBytes(c.lines),
        ], c.observation);
        expect(verdict.outcome, c.outcome);
        expect(verdict.reason, c.reason);
        expect(verdict.output, c.output);
        expect(verdict.exitCode, c.exitCode);
      });

      test('${c.name} (one byte at a time)', () {
        final verdict = verdictOf(c.identity, [
          for (final b in journalBytes(c.lines)) [b],
        ], c.observation);
        expect(verdict.outcome, c.outcome);
        expect(verdict.reason, c.reason);
        expect(verdict.output, c.output);
        expect(verdict.exitCode, c.exitCode);
      });
    }
  });

  test('truncation at every record boundary is incomplete', () {
    final c = vectors.first;
    expect(c.outcome, Outcome.pass);
    for (var count = 0; count < c.lines.length; count++) {
      final verdict = verdictOf(c.identity, [
        journalBytes(c.lines.take(count).toList()),
      ]);
      expect(verdict.outcome, Outcome.incomplete, reason: 'count $count');
    }
  });

  group('older runs', () {
    final identity = vectors.first.identity;
    final lines = vectors.first.lines;
    final older = {...identity, 'run_id': '0' * 32};

    test('before the current begin are ignored', () {
      final accumulator = VerdictAccumulator(runIdentityFrom(identity));
      final printed = printedFrom(accumulator, [
        line({...older, 'event': 'begin'}),
        line({...record(older, 'output'), 'text': 'old'}),
        ...lines,
      ]);
      expect(printed, ['async stack\nline']);
      expect(accumulator.finish().outcome, Outcome.pass);
    });

    test('after the current begin make the verdict incomplete', () {
      final accumulator = VerdictAccumulator(runIdentityFrom(identity));
      final printed = printedFrom(accumulator, [
        lines[0],
        line({...record(older, 'output'), 'text': 'old'}),
        lines[1],
      ]);
      expect(printed, isEmpty);
      final verdict = accumulator.finish();
      expect(verdict.outcome, Outcome.incomplete);
      expect(verdict.reason, 'interleaved run');
    });
  });

  group('parser', () {
    test('output text is offered as each record completes', () {
      final accumulator = VerdictAccumulator(
        runIdentityFrom(vectors.first.identity),
      );
      final parser = RuntimeLineParser();
      final bytes = utf8.encode('${vectors.first.lines.join('\n')}\n');
      final printed = <String>[];
      for (final b in bytes) {
        for (final l in parser.feed([b])) {
          final text = accumulator.add(l);
          if (text != null) printed.add(text);
        }
      }
      expect(printed, ['async stack\nline']);
    });

    test('multi-byte characters split across chunks decode', () {
      final bytes = utf8.encode('CTR_RUNTIME {"text":"hé\u{1F600}"}\n');
      final parser = RuntimeLineParser();
      final out = [
        for (var i = 0; i < bytes.length; i += 3)
          ...parser.feed(bytes.sublist(i, (i + 3).clamp(0, bytes.length))),
      ];
      expect((out.single as RuntimeRecord).fields['text'], 'hé\u{1F600}');
    });

    test('a final line without a line ending is emitted on close', () {
      final parser = RuntimeLineParser();
      expect(parser.feed(utf8.encode('CTR_RUNTIME {"a":1}')), isEmpty);
      expect(parser.close(), hasLength(1));
      expect(parser.close(), isEmpty);
    });
  });

  group('exit codes', () {
    const reportedPass = Verdict(Outcome.pass, null, []);
    const reportedFail = Verdict(Outcome.fail, null, []);
    const stopped = Verdict(Outcome.incomplete, null, []);
    const noTerminal = Verdict(
      Outcome.incomplete,
      'missing begin, cleanup or terminal',
      [],
      noTerminal: true,
    );
    const malformed = Verdict(
      Outcome.incomplete,
      'malformed current-run record',
      [],
    );

    test('pass exits 0 without a message', () {
      for (final end in StreamEnd.values) {
        final exit = exitFor(reportedPass, end);
        expect((exit.code, exit.message), (0, null));
      }
    });

    test('fail exits 255 without a message', () {
      for (final end in StreamEnd.values) {
        final exit = exitFor(reportedFail, end);
        expect((exit.code, exit.message), (255, null));
      }
    });

    test('fail with an exit code exits with that code', () {
      const exited = Verdict(Outcome.fail, null, [], exitCode: 3);
      expect(exitFor(exited, StreamEnd.closed).code, 3);
    });

    test('fail with exit code 0 still exits 255', () {
      const cleanupFailed = Verdict(Outcome.fail, null, [], exitCode: 0);
      expect(exitFor(cleanupFailed, StreamEnd.closed).code, 255);
    });

    test('exit codes a process cannot exit with become 255', () {
      for (final code in [256, -1, 1000]) {
        final verdict = Verdict(Outcome.fail, null, [], exitCode: code);
        expect(exitFor(verdict, StreamEnd.closed).code, 255);
      }
    });

    test('terminal incomplete says it stopped on the console', () {
      final exit = exitFor(stopped, StreamEnd.closed);
      expect((exit.code, exit.message), (1, 'stopped on console'));
    });

    test('no terminal depends on how the stream ended', () {
      expect(exitFor(noTerminal, StreamEnd.closed).message, 'lost connection');
      expect(
        exitFor(noTerminal, StreamEnd.idleTimeout).message,
        'lost connection',
      );
      expect(exitFor(noTerminal, StreamEnd.userTimeout).message, 'timed out');
      final connect = exitFor(noTerminal, StreamEnd.connectTimeout, port: 9);
      expect(connect.code, 1);
      expect(connect.message, contains('firewall'));
      expect(connect.message, contains('port 9'));
    });

    test('rule violations report their reason', () {
      final exit = exitFor(malformed, StreamEnd.closed);
      expect((exit.code, exit.message), (1, 'malformed current-run record'));
    });

    test('an empty journal is a lost connection', () {
      final verdict = VerdictAccumulator(
        runIdentityFrom(vectors.first.identity),
      ).finish();
      expect(exitFor(verdict, StreamEnd.closed).message, 'lost connection');
    });
  });

  group('output streams', () {
    final identity = vectors.first.identity;

    test(
      'addRecord separates stdout and stderr while keeping verdict output',
      () {
        final accumulator = VerdictAccumulator(runIdentityFrom(identity));
        final parser = RuntimeLineParser();
        final lines = [
          vectors.first.lines.first,
          line({...record(identity, 'output'), 'text': 'hello out'}),
          line({
            ...record(identity, 'output'),
            'text': 'hello err',
            'stream': 'stderr',
          }),
          line({
            ...record(identity, 'assert'),
            'name': 'cleanup',
            'status': 'pass',
          }),
          line({
            ...record(identity, 'terminal'),
            'outcome': 'pass',
            'assertions': 1,
          }),
        ];
        final records = <OutputRecord>[];
        for (final parsed in parser.feed(
          utf8.encode('${lines.join('\n')}\n'),
        )) {
          final rec = accumulator.addRecord(parsed);
          if (rec != null) records.add(rec);
        }
        expect(records, [
          (text: 'hello out', stream: OutputStream.stdout),
          (text: 'hello err', stream: OutputStream.stderr),
        ]);
        final verdict = accumulator.finish();
        expect(verdict.outcome, Outcome.pass);
        expect(verdict.output, ['hello out', 'hello err']);
      },
    );

    test('rejects unknown or non-string stream values', () {
      for (final bad in ['stdout', 'other', 2]) {
        final verdict = verdictOf(identity, [
          journalBytes([
            vectors.first.lines.first,
            line({...record(identity, 'output'), 'text': 'bad', 'stream': bad}),
            line({
              ...record(identity, 'assert'),
              'name': 'cleanup',
              'status': 'pass',
            }),
            line({
              ...record(identity, 'terminal'),
              'outcome': 'pass',
              'assertions': 1,
            }),
          ]),
        ]);
        expect(verdict.outcome, Outcome.incomplete, reason: 'stream=$bad');
        expect(verdict.reason, 'invalid output stream');
      }
    });
  });

  group('sink-only control events', () {
    final identity = vectors.first.identity;

    test(
      'vm_service and isolate_state are emitted by addEvent without touching output',
      () {
        final accumulator = VerdictAccumulator(runIdentityFrom(identity));
        final parser = RuntimeLineParser();
        final lines = [
          vectors.first.lines.first,
          line({
            ...record(identity, 'vm_service'),
            'uri': 'http://127.0.0.1:8181/token/',
          }),
          line({...record(identity, 'isolate_state'), 'state': 'running'}),
          line({...record(identity, 'output'), 'text': 'hello'}),
          line({...record(identity, 'isolate_state'), 'state': 'idle'}),
          line({...record(identity, 'isolate_state'), 'state': 'crashed'}),
          line({
            ...record(identity, 'assert'),
            'name': 'cleanup',
            'status': 'pass',
          }),
          line({
            ...record(identity, 'terminal'),
            'outcome': 'pass',
            'assertions': 1,
          }),
        ];
        final events = [
          for (final parsed in parser.feed(
            utf8.encode('${lines.join('\n')}\n'),
          ))
            ?accumulator.addEvent(parsed),
        ];
        expect(events.length, 5);
        expect(
          (events[0] as VmServiceEvent).uri,
          'http://127.0.0.1:8181/token/',
        );
        expect(
          (events[1] as IsolateStateEvent).state,
          IsolateLifecycleState.running,
        );
        expect((events[2] as OutputEvent).record.text, 'hello');
        expect(
          (events[3] as IsolateStateEvent).state,
          IsolateLifecycleState.idle,
        );
        expect(
          (events[4] as IsolateStateEvent).state,
          IsolateLifecycleState.crashed,
        );

        final verdict = accumulator.finish();
        expect(verdict.outcome, Outcome.pass);
        expect(verdict.output, ['hello']);
      },
    );

    test(
      'rejects vm_service and isolate_state before begin or after terminal',
      () {
        final beforeBeginVm = verdictOf(identity, [
          journalBytes([
            line({
              ...record(identity, 'vm_service'),
              'uri': 'http://127.0.0.1:8181/token/',
            }),
          ]),
        ]);
        expect(beforeBeginVm.outcome, Outcome.incomplete);
        expect(beforeBeginVm.reason, 'record before begin');

        final beforeBeginState = verdictOf(identity, [
          journalBytes([
            line({...record(identity, 'isolate_state'), 'state': 'running'}),
          ]),
        ]);
        expect(beforeBeginState.outcome, Outcome.incomplete);
        expect(beforeBeginState.reason, 'record before begin');

        final afterTerminal = verdictOf(identity, [
          journalBytes([
            vectors.first.lines.first,
            line({
              ...record(identity, 'assert'),
              'name': 'cleanup',
              'status': 'pass',
            }),
            line({
              ...record(identity, 'terminal'),
              'outcome': 'pass',
              'assertions': 1,
            }),
            line({
              ...record(identity, 'vm_service'),
              'uri': 'http://127.0.0.1:8181/token/',
            }),
          ]),
        ]);
        expect(afterTerminal.outcome, Outcome.incomplete);
        expect(afterTerminal.reason, 'record after terminal');
      },
    );

    test(
      'rejects malformed vm_service uri and invalid isolate_state values',
      () {
        for (final badUri in [null, '', 42]) {
          final verdict = verdictOf(identity, [
            journalBytes([
              vectors.first.lines.first,
              line({...record(identity, 'vm_service'), 'uri': badUri}),
            ]),
          ]);
          expect(verdict.outcome, Outcome.incomplete, reason: 'uri=$badUri');
        }
        for (final badState in [null, '', 'paused', 1]) {
          final verdict = verdictOf(identity, [
            journalBytes([
              vectors.first.lines.first,
              line({...record(identity, 'isolate_state'), 'state': badState}),
            ]),
          ]);
          expect(
            verdict.outcome,
            Outcome.incomplete,
            reason: 'state=$badState',
          );
        }
      },
    );

    test('validates tls_sha256 pairing with vm_service URI scheme', () {
      final validPin = 'a' * 64;
      final acc = VerdictAccumulator(runIdentityFrom(identity));
      final parser = RuntimeLineParser();
      final lines = [
        vectors.first.lines.first,
        line({
          ...record(identity, 'vm_service'),
          'uri': 'https://127.0.0.1:8181/tok/',
          'tls_sha256': validPin,
        }),
      ];
      final events = [
        for (final parsed in parser.feed(utf8.encode('${lines.join('\n')}\n')))
          ?acc.addEvent(parsed),
      ];
      expect(events, hasLength(1));
      final event = events.single as VmServiceEvent;
      expect(event.uri, 'https://127.0.0.1:8181/tok/');
      expect(event.tlsSha256, validPin);

      // https/wss without tls_sha256 rejected.
      for (final uri in [
        'https://127.0.0.1:8181/tok/',
        'wss://127.0.0.1:8181/tok/ws',
      ]) {
        final verdict = verdictOf(identity, [
          journalBytes([
            vectors.first.lines.first,
            line({...record(identity, 'vm_service'), 'uri': uri}),
          ]),
        ]);
        expect(verdict.outcome, Outcome.incomplete, reason: uri);
        expect(verdict.reason, 'missing vm_service tls_sha256');
      }

      // http/ws with tls_sha256 rejected.
      for (final uri in [
        'http://127.0.0.1:8181/tok/',
        'ws://127.0.0.1:8181/tok/ws',
      ]) {
        final verdict = verdictOf(identity, [
          journalBytes([
            vectors.first.lines.first,
            line({
              ...record(identity, 'vm_service'),
              'uri': uri,
              'tls_sha256': validPin,
            }),
          ]),
        ]);
        expect(verdict.outcome, Outcome.incomplete, reason: uri);
        expect(verdict.reason, 'unexpected vm_service tls_sha256');
      }

      // Invalid tls_sha256 format rejected.
      for (final badPin in [null, '', 'A' * 64, 'a' * 63, 42]) {
        final verdict = verdictOf(identity, [
          journalBytes([
            vectors.first.lines.first,
            line({
              ...record(identity, 'vm_service'),
              'uri': 'https://127.0.0.1:8181/tok/',
              'tls_sha256': badPin,
            }),
          ]),
        ]);
        expect(verdict.outcome, Outcome.incomplete, reason: 'pin=$badPin');
        expect(verdict.reason, 'invalid vm_service tls_sha256');
      }
    });
  });
}
