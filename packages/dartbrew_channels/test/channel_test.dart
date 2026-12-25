import 'dart:typed_data';

import 'package:dartbrew_channels/dartbrew_channels.dart';
import 'package:test/test.dart';

final class _InMemoryMessenger implements BinaryMessenger {
  final Map<String, BinaryMessageHandler> nativeHandlers = {};
  final Map<String, BinaryMessageHandler> dartHandlers = {};

  @override
  Future<Uint8List?> send(String channel, Uint8List? message) async {
    final handler = nativeHandlers[channel];
    if (handler == null) return null;
    return handler(message);
  }

  @override
  void setMessageHandler(String channel, BinaryMessageHandler? handler) {
    if (handler == null) {
      dartHandlers.remove(channel);
    } else {
      dartHandlers[channel] = handler;
    }
  }

  Future<Uint8List?> simulateNativeSend(
    String channel,
    Uint8List? message,
  ) async {
    final handler = dartHandlers[channel];
    if (handler == null) return null;
    return handler(message);
  }
}

void main() {
  test('host programs get an explicit error before opening a native port', () {
    expect(FfiBinaryMessenger.new, throwsUnsupportedError);
  });

  group('MethodChannel & BasicMessageChannel', () {
    test('invokes native method and returns decoded result', () async {
      final messenger = _InMemoryMessenger();
      const codec = StandardMethodCodec();
      messenger.nativeHandlers['ctr/math'] = (bytes) async {
        final call = codec.decodeMethodCall(bytes);
        if (call.method == 'add') {
          final args = call.arguments! as List<Object?>;
          return codec.encodeSuccessEnvelope(
            (args[0]! as int) + (args[1]! as int),
          );
        }
        if (call.method == 'fail') {
          return codec.encodeErrorEnvelope(
            code: 'DIV_ZERO',
            message: 'cannot divide by zero',
          );
        }
        return null;
      };

      final channel = MethodChannel('ctr/math', messenger: messenger);
      expect(await channel.invokeMethod<int>('add', <int>[2, 3]), 5);
      await expectLater(
        channel.invokeMethod<int>('fail'),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'DIV_ZERO')
              .having((e) => e.message, 'message', 'cannot divide by zero'),
        ),
      );
      await expectLater(
        channel.invokeMethod<int>('unknown'),
        throwsA(isA<MissingPluginException>()),
      );
    });

    test(
      'receives native-to-Dart events and replies on BasicMessageChannel',
      () async {
        final messenger = _InMemoryMessenger();
        const codec = StandardMessageCodec();
        final channel = BasicMessageChannel<Object?>(
          'ctr/events',
          codec,
          messenger: messenger,
        );
        final received = <Object?>[];
        channel.setMessageHandler((message) async {
          received.add(message);
          return 'ack:$message';
        });

        final replyBytes = await messenger.simulateNativeSend(
          'ctr/events',
          codec.encodeMessage('button-a'),
        );
        expect(received, ['button-a']);
        expect(codec.decodeMessage(replyBytes), 'ack:button-a');
      },
    );
  });
}
