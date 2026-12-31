import 'dart:io';

import 'package:path/path.dart' as p;

/// How a fake Azahar's launcher reports.
enum FakeAzaharMode {
  /// Connects to the cfg's host line and sends a passing run.
  socket,

  /// Never connects; appends a failing run of an older run ID, then the
  /// current run with [FakeAzahar.journalOutcome], to the journal.
  journal,
  disconnected,
  idle,
  conflict,
}

/// A stub Azahar: a Dart script, started with the current VM by `startStub`,
/// that reads `ctr-runtime-run.cfg` from [sdmc] the way the launcher does,
/// reports as [mode] says, then stays open like Azahar at its game list.
///
/// It writes the app path it was given to `<sdmc>/fake-azahar-app.txt`.
final class FakeAzahar {
  final File script;
  final String sdmc;

  FakeAzahar._(this.script, this.sdmc);

  /// Writes the stub into [directory].
  factory FakeAzahar.create(
    Directory directory, {
    required String sdmc,
    required FakeAzaharMode mode,
    String journalOutcome = 'pass',
  }) {
    final script = File(p.join(directory.path, 'azahar.dart'))
      ..writeAsStringSync(_source(sdmc, mode, journalOutcome));
    return FakeAzahar._(script, sdmc);
  }

  String get appArgument =>
      File(p.join(sdmc, 'fake-azahar-app.txt')).readAsStringSync();
}

String _source(String sdmc, FakeAzaharMode mode, String outcome) =>
    '''
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const sdmc = r'$sdmc';

const List<int> _sha256K = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr32(int value, int shift) =>
    ((value >> shift) | (value << (32 - shift))) & 0xffffffff;

String _sha256Hex(Uint8List bytes) {
  int h0 = 0x6a09e667;
  int h1 = 0xbb67ae85;
  int h2 = 0x3c6ef372;
  int h3 = 0xa54ff53a;
  int h4 = 0x510e527f;
  int h5 = 0x9b05688c;
  int h6 = 0x1f83d9ab;
  int h7 = 0x5be0cd19;
  final int bitLen = bytes.length * 8;
  final int padLen = ((56 - (bytes.length + 1) % 64) + 64) % 64;
  final Uint8List padded = Uint8List(bytes.length + 1 + padLen + 8);
  padded.setRange(0, bytes.length, bytes);
  padded[bytes.length] = 0x80;
  final int highLen = bitLen ~/ 0x100000000;
  final int lowLen = bitLen & 0xffffffff;
  for (int i = 0; i < 4; i++) {
    padded[padded.length - 8 + i] = (highLen >> (24 - 8 * i)) & 0xff;
    padded[padded.length - 4 + i] = (lowLen >> (24 - 8 * i)) & 0xff;
  }
  final List<int> w = List<int>.filled(64, 0);
  for (int offset = 0; offset < padded.length; offset += 64) {
    for (int i = 0; i < 16; i++) {
      final int j = offset + i * 4;
      w[i] = ((padded[j] << 24) |
              (padded[j + 1] << 16) |
              (padded[j + 2] << 8) |
              padded[j + 3]) &
          0xffffffff;
    }
    for (int i = 16; i < 64; i++) {
      final int s0 =
          _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final int s1 =
          _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    int a = h0;
    int b = h1;
    int c = h2;
    int d = h3;
    int e = h4;
    int f = h5;
    int g = h6;
    int h = h7;
    for (int i = 0; i < 64; i++) {
      final int s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final int temp1 = (h + s1 + ch + _sha256K[i] + w[i]) & 0xffffffff;
      final int s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  final List<int> digest = <int>[h0, h1, h2, h3, h4, h5, h6, h7];
  final StringBuffer hex = StringBuffer();
  for (final int word in digest) {
    hex.write(word.toRadixString(16).padLeft(8, '0'));
  }
  return hex.toString();
}

Future<Socket> _connectHost(Map<String, String> cfg) async {
  final host = cfg['host']!.split(':');
  final pin = cfg['host_tls'];
  if (pin != null) {
    return SecureSocket.connect(
      host[0],
      int.parse(host[1]),
      context: SecurityContext(withTrustedRoots: false),
      onBadCertificate: (cert) => _sha256Hex(cert.der) == pin,
    );
  }
  return Socket.connect(host[0], int.parse(host[1]));
}

Future<void> main(List<String> args) async {
  if (!File(args.single).existsSync()) exit(66);
  File('\$sdmc/fake-azahar-app.txt').writeAsStringSync(args.join(' '));
  final cfg = {
    for (final line in File('\$sdmc/ctr-runtime-run.cfg').readAsLinesSync())
      line.substring(0, line.indexOf('=')): line.substring(line.indexOf('=') + 1),
  };
  String record(String runId, Map<String, Object?> fields) =>
      'CTR_RUNTIME \${jsonEncode({...fields, 'run_id': runId})}\\n';
  List<String> run(String runId, String outcome, String text) => [
    record(runId, {
      'event': 'begin',
      'schema': int.parse(cfg['schema']!),
      for (final key in [
        'fixture',
        'mode',
        'compatibility',
        'artifact_sha256',
        'build_id',
        'environment',
      ])
        key: cfg[key],
    }),
    record(runId, {'event': 'output', 'text': text}),
    record(runId, {'event': 'assert', 'name': 'cleanup', 'status': outcome}),
    record(runId, {'event': 'terminal', 'outcome': outcome, 'assertions': 1}),
  ];
  final runId = cfg['run_id']!;
  if ('${mode.name}' == 'socket') {
    final socket = await _connectHost(cfg);
    run(runId, 'pass', 'hello:42').forEach(socket.write);
    await socket.flush();
    await socket.close();
  } else if ('${mode.name}' != 'journal') {
    final socket = await _connectHost(cfg);
    final records = run(runId, '$outcome', 'first');
    final next = record(runId, {'event': 'output', 'text': 'second'});
    socket.write(records.take(2).join());
    socket.write(next.substring(0, next.length ~/ 2));
    await socket.flush();
    if ('${mode.name}' != 'idle') await socket.close();
    if ('${mode.name}' == 'conflict') {
      records[1] = record(runId, {'event': 'output', 'text': 'changed'});
    }
    records.insert(2, next);
    final journal = File('\$sdmc/ctr-runtime.log');
    journal.writeAsStringSync(
      run('0' * 32, 'fail', 'older run').join() + records.take(2).join(),
      mode: FileMode.append, flush: true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    journal.writeAsStringSync(
      records.skip(2).join(), mode: FileMode.append, flush: true,
    );
  } else {
    final journal = File('\$sdmc/ctr-runtime.log');
    journal.writeAsStringSync(
      run('0' * 32, 'fail', 'older run').join(),
      mode: FileMode.append,
      flush: true,
    );
    journal.writeAsStringSync(
      run(runId, '$outcome', 'from the journal').join(),
      mode: FileMode.append,
      flush: true,
    );
  }
  // Azahar returns to its game list and stays open.
  await Future<void>.delayed(const Duration(minutes: 5));
}
''';
