import 'dart:async';
import 'dart:typed_data';

import 'standard_codec.dart';

/// Handler receiving binary messages on a named channel and optionally
/// returning a binary reply.
typedef BinaryMessageHandler = Future<Uint8List?> Function(Uint8List? message);

/// Transport abstraction exchanging named binary messages between Dart and
/// native code.
abstract interface class BinaryMessenger {
  /// Sends [message] to native listeners registered for [channel], returning
  /// the native reply (or null when unhandled).
  Future<Uint8List?> send(String channel, Uint8List? message);

  /// Registers [handler] to receive native-to-Dart messages on [channel].
  /// Pass null to remove the handler.
  void setMessageHandler(String channel, BinaryMessageHandler? handler);
}

/// A named method invocation with optional codec-encoded [arguments].
final class MethodCall {
  final String method;
  final Object? arguments;

  const MethodCall(this.method, [this.arguments]);

  @override
  String toString() => 'MethodCall($method, $arguments)';
}

/// Exception returned by a native method handler.
final class PlatformException implements Exception {
  final String code;
  final String? message;
  final Object? details;

  /// Optional stack trace provided by the native method handler.
  final String? stacktrace;

  const PlatformException({
    required this.code,
    this.message,
    this.details,
    this.stacktrace,
  });

  @override
  String toString() => 'PlatformException($code, $message, $details)';
}

/// Exception thrown when no native handler is registered for a channel or
/// method call.
final class MissingPluginException implements Exception {
  final String message;

  const MissingPluginException(this.message);

  @override
  String toString() => 'MissingPluginException($message)';
}

/// Named asynchronous message channel encoded with [codec].
final class BasicMessageChannel<T> {
  final String name;
  final MessageCodec<T> codec;
  final BinaryMessenger messenger;

  const BasicMessageChannel(this.name, this.codec, {required this.messenger});

  Future<T> send(T message) async {
    final reply = await messenger.send(name, codec.encodeMessage(message));
    return codec.decodeMessage(reply);
  }

  void setMessageHandler(Future<T> Function(T message)? handler) {
    if (handler == null) {
      messenger.setMessageHandler(name, null);
      return;
    }
    messenger.setMessageHandler(name, (Uint8List? message) async {
      final decoded = codec.decodeMessage(message);
      final response = await handler(decoded);
      return codec.encodeMessage(response);
    });
  }
}

/// Named asynchronous method channel using [StandardMethodCodec] by default.
final class MethodChannel {
  final String name;
  final MethodCodec codec;
  final BinaryMessenger messenger;

  const MethodChannel(
    this.name, {
    this.codec = const StandardMethodCodec(),
    required this.messenger,
  });

  Future<T?> invokeMethod<T>(String method, [Object? arguments]) async {
    final reply = await messenger.send(
      name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
    );
    if (reply == null) {
      throw MissingPluginException(
        'No implementation found for method $method on channel $name',
      );
    }
    return codec.decodeEnvelope(reply) as T?;
  }

  void setMethodCallHandler(
    Future<Object?> Function(MethodCall call)? handler,
  ) {
    if (handler == null) {
      messenger.setMessageHandler(name, null);
      return;
    }
    messenger.setMessageHandler(name, (Uint8List? message) async {
      final call = codec.decodeMethodCall(message);
      try {
        final result = await handler(call);
        return codec.encodeSuccessEnvelope(result);
      } on PlatformException catch (error) {
        return codec.encodeErrorEnvelope(
          code: error.code,
          message: error.message,
          details: error.details,
        );
      } on MissingPluginException {
        return null;
      }
    });
  }
}
