import 'dart:typed_data';

import 'package:dartbrew_channels/dartbrew_channels.dart';
import 'package:test/test.dart';

void main() {
  const codec = StandardMessageCodec();
  const methodCodec = StandardMethodCodec();

  group('StandardMessageCodec', () {
    test(
      'round-trips null, bools, 32/64-bit ints, doubles, and UTF-8 strings',
      () {
        expect(codec.encodeMessage(null), isNull);
        expect(codec.decodeMessage(null), isNull);

        for (final value in <Object?>[
          true,
          false,
          0,
          -1,
          42,
          0x7fffffff,
          -0x80000000,
          0x80000000,
          -0x80000001,
          0x7fffffffffffffff,
          -0x8000000000000000,
          0.0,
          3.141592653589793,
          -1e100,
          '',
          'hello CTR',
          '日本語 and emoji 🎮',
          'x' * 300, // exercises 254 + uint16 size prefix
        ]) {
          final encoded = codec.encodeMessage(value)!;
          expect(codec.decodeMessage(encoded), equals(value));
        }
      },
    );

    test('matches Flutter StandardMessageCodec wire vectors', () {
      expect(codec.encodeMessage(true), equals(Uint8List.fromList([1])));
      expect(codec.encodeMessage(false), equals(Uint8List.fromList([2])));
      // Little-endian host check for int32 0x01020304:
      if (Endian.host == Endian.little) {
        expect(
          codec.encodeMessage(0x01020304),
          equals(Uint8List.fromList([3, 4, 3, 2, 1])),
        );
        expect(
          codec.encodeMessage('hi'),
          equals(Uint8List.fromList([7, 2, 0x68, 0x69])),
        );
        // Float64 aligns to 8-byte boundary after tag byte 6 (7 zero pad bytes).
        final f = codec.encodeMessage(1.0)!;
        expect(f.length, 16);
        expect(
          f.sublist(0, 8),
          equals(Uint8List.fromList([6, 0, 0, 0, 0, 0, 0, 0])),
        );
      }
    });

    test(
      'round-trips typed lists with 4/8-byte alignment and nested collections',
      () {
        final payload = <Object?, Object?>{
          'u8': Uint8List.fromList([1, 2, 3, 255]),
          'i32': Int32List.fromList([-1, 0, 123456]),
          'i64': Int64List.fromList([-0x100000000, 0, 0x100000000]),
          'f32': Float32List.fromList([1.5, -2.25]),
          'f64': Float64List.fromList([0.5, -99.75]),
          'list': <Object?>[
            null,
            true,
            7,
            'nested',
            <Object?>[1, 2],
          ],
          10: 'int-key',
        };
        final decoded =
            codec.decodeMessage(codec.encodeMessage(payload))!
                as Map<Object?, Object?>;
        expect(decoded['u8'], equals(payload['u8']));
        expect(decoded['i32'], equals(payload['i32']));
        expect(decoded['i64'], equals(payload['i64']));
        expect(decoded['f32'], equals(payload['f32']));
        expect(decoded['f64'], equals(payload['f64']));
        expect(decoded['list'], equals(payload['list']));
        expect(decoded[10], equals('int-key'));
      },
    );

    test(
      'rejects unknown tags, truncated buffers, trailing bytes, and deep nesting',
      () {
        expect(
          () => codec.decodeMessage(Uint8List.fromList([99])),
          throwsFormatException,
        );
        expect(
          () => codec.decodeMessage(Uint8List.fromList([3, 1, 2])),
          throwsFormatException,
        );
        expect(
          () => codec.decodeMessage(Uint8List.fromList([1, 0])),
          throwsFormatException,
        );
        // Crafted list claiming 100000 elements in 4 bytes.
        expect(
          () => codec.decodeMessage(Uint8List.fromList([12, 254, 0xff, 0xff])),
          throwsFormatException,
        );
        // Excessive nesting (> 128).
        final deep = Uint8List.fromList([
          for (var i = 0; i < 140; i++) ...[12, 1],
          0,
        ]);
        expect(() => codec.decodeMessage(deep), throwsFormatException);
      },
    );
  });

  test('a native large integer decodes as hexadecimal text', () {
    const hex = '-123456789abcdef012345';
    final bytes = Uint8List.fromList([5, hex.length, ...hex.codeUnits]);
    expect(codec.decodeMessage(bytes), hex);
    expect(codec.encodeMessage(hex)!.first, 7);
    expect(
      () => codec.decodeMessage(Uint8List.fromList([5, 2, 48])),
      throwsFormatException,
    );
  });

  group('StandardMethodCodec', () {
    test(
      'accepts only an optional string stack after the three error fields',
      () {
        final base = methodCodec.encodeErrorEnvelope(code: 'native');
        final trace = codec.encodeMessage('frame 1')!;
        Object? decode(List<int> suffix) => methodCodec.decodeEnvelope(
          Uint8List.fromList([...base, ...suffix]),
        );
        for (final extra in [
          <int>[],
          [0],
          trace,
        ]) {
          expect(
            () => decode(extra),
            throwsA(
              isA<PlatformException>().having(
                (e) => e.stacktrace,
                'stacktrace',
                extra == trace ? 'frame 1' : null,
              ),
            ),
          );
        }
        for (final invalid in [
          [1],
          [7, 1],
          [...trace, 0],
          [0, 0],
        ]) {
          expect(() => decode(invalid), throwsFormatException);
        }
      },
    );

    test(
      'round-trips method calls, success envelopes, and PlatformException envelopes',
      () {
        final callBytes = methodCodec.encodeMethodCall(
          const MethodCall('add', <Object?>[2, 3]),
        );
        final call = methodCodec.decodeMethodCall(callBytes);
        expect(call.method, 'add');
        expect(call.arguments, equals(<Object?>[2, 3]));

        final okBytes = methodCodec.encodeSuccessEnvelope(5);
        expect(methodCodec.decodeEnvelope(okBytes), 5);

        final errBytes = methodCodec.encodeErrorEnvelope(
          code: 'E_BAD',
          message: 'bad argument',
          details: <Object?>['x'],
        );
        expect(
          () => methodCodec.decodeEnvelope(errBytes),
          throwsA(
            isA<PlatformException>()
                .having((e) => e.code, 'code', 'E_BAD')
                .having((e) => e.message, 'message', 'bad argument')
                .having((e) => e.details, 'details', <Object?>['x']),
          ),
        );
      },
    );
  });
}
