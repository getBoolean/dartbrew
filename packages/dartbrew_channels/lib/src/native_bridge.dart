import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:typed_data';

import 'channels.dart';

const _kindReplyToDart = 1;
const _kindMessageToDart = 2;
const _maxChannelNameBytes = 256;
const _maxMessageBytes = 4 * 1024 * 1024;

@Native<Int32 Function(Pointer<Void>, Int64)>(symbol: 'dartbrew_channel_init')
external int _nativeInit(Pointer<Void> apiData, int dartPort);

@Native<Void Function()>(symbol: 'dartbrew_channel_shutdown')
external void _nativeShutdown();

@Native<Int32 Function(Pointer<Uint8>, IntPtr, Pointer<Uint8>, IntPtr, Uint64)>(
  symbol: 'dartbrew_channel_send_to_native',
)
external int _nativeSendToNative(
  Pointer<Uint8> channelUtf8,
  int channelLength,
  Pointer<Uint8> data,
  int dataLength,
  int replyId,
);

@Native<Void Function(Uint64, Pointer<Uint8>, IntPtr, Int32)>(
  symbol: 'dartbrew_channel_reply_to_native',
)
external void _nativeReplyToNative(
  int replyId,
  Pointer<Uint8> data,
  int dataLength,
  int hasData,
);

@Native<Pointer<Uint8> Function(IntPtr)>(symbol: 'dartbrew_channel_alloc')
external Pointer<Uint8> _nativeAlloc(int size);

@Native<Void Function(Pointer<Uint8>)>(symbol: 'dartbrew_channel_free')
external void _nativeFree(Pointer<Uint8> ptr);

/// [BinaryMessenger] backed by CTR FFI and `dart_api_dl` (`Dart_PostCObject`).
///
/// Dart-to-native calls invoke `dartbrew_channel_send_to_native` via FFI;
/// native replies and native-to-Dart messages arrive asynchronously from any
/// native thread on an internal [ReceivePort].
final class FfiBinaryMessenger implements BinaryMessenger {
  final ReceivePort _port = ReceivePort();
  final Map<int, Completer<Uint8List?>> _pendingReplies = {};
  final Map<String, BinaryMessageHandler> _handlers = {};
  int _nextReplyId = 1;
  bool _closed = false;

  FfiBinaryMessenger._() {
    _port.listen(_handleNativeEvent);
    final ok = _nativeInit(
      NativeApi.initializeApiDLData,
      _port.sendPort.nativePort,
    );
    if (ok == 0) {
      _port.close();
      throw StateError('Failed to initialize dartbrew native channel bridge.');
    }
  }

  /// Creates and initializes an [FfiBinaryMessenger] connected to the native
  /// `dartbrew_channel` C runtime linked into the application.
  factory FfiBinaryMessenger() {
    if (Platform.operatingSystem != 'ctr') {
      throw UnsupportedError('FfiBinaryMessenger requires the CTR runtime.');
    }
    return FfiBinaryMessenger._();
  }

  @override
  Future<Uint8List?> send(String channel, Uint8List? message) {
    if (_closed) {
      return Future<Uint8List?>.error(
        StateError('FfiBinaryMessenger has been closed.'),
      );
    }
    final channelBytes = utf8.encode(channel);
    if (channelBytes.isEmpty ||
        channelBytes.length > _maxChannelNameBytes ||
        channelBytes.contains(0)) {
      return Future<Uint8List?>.error(
        ArgumentError.value(
          channel,
          'channel',
          'Channel name must be 1..$_maxChannelNameBytes UTF-8 bytes without NUL.',
        ),
      );
    }
    if (message != null && message.length > _maxMessageBytes) {
      return Future<Uint8List?>.error(
        ArgumentError.value(
          message.length,
          'message',
          'Channel message exceeds $_maxMessageBytes bytes.',
        ),
      );
    }
    final replyId = _nextReplyId++;
    final completer = Completer<Uint8List?>();
    _pendingReplies[replyId] = completer;

    Pointer<Uint8> channelPtr = nullptr.cast<Uint8>();
    Pointer<Uint8> dataPtr = nullptr.cast<Uint8>();
    try {
      channelPtr = _copyToNative(channelBytes);
      if (message != null && message.isNotEmpty) {
        dataPtr = _copyToNative(message);
      }
      final dispatched = _nativeSendToNative(
        channelPtr,
        channelBytes.length,
        dataPtr,
        message?.length ?? -1,
        replyId,
      );
      if (dispatched == 0) {
        _pendingReplies.remove(replyId);
        completer.complete(null);
      }
    } catch (error, stackTrace) {
      _pendingReplies.remove(replyId);
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    } finally {
      if (channelPtr != nullptr) _nativeFree(channelPtr);
      if (dataPtr != nullptr) _nativeFree(dataPtr);
    }
    return completer.future;
  }

  @override
  void setMessageHandler(String channel, BinaryMessageHandler? handler) {
    if (handler == null) {
      _handlers.remove(channel);
    } else {
      _handlers[channel] = handler;
    }
  }

  /// Closes the receive port, fails any pending replies, and unregisters the
  /// Dart port from the native bridge.
  void close() {
    if (_closed) return;
    _closed = true;
    _nativeShutdown();
    _port.close();
    for (final completer in _pendingReplies.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('FfiBinaryMessenger closed before reply arrived.'),
        );
      }
    }
    _pendingReplies.clear();
  }

  void _handleNativeEvent(Object? raw) {
    if (raw is! List<Object?> || raw.length < 3) return;
    final kind = raw[0];
    if (kind == _kindReplyToDart) {
      final replyId = raw[1];
      final payload = raw[2];
      if (replyId is! int) return;
      final completer = _pendingReplies.remove(replyId);
      if (completer == null || completer.isCompleted) return;
      completer.complete(payload is Uint8List ? payload : null);
    } else if (kind == _kindMessageToDart && raw.length >= 4) {
      final channel = raw[1];
      final replyId = raw[2];
      final payload = raw[3];
      if (channel is! String || replyId is! int) return;
      unawaited(
        _dispatchIncoming(
          channel,
          replyId,
          payload is Uint8List ? payload : null,
        ),
      );
    }
  }

  Future<void> _dispatchIncoming(
    String channel,
    int replyId,
    Uint8List? payload,
  ) async {
    final handler = _handlers[channel];
    if (handler == null) {
      if (replyId != 0 && !_closed) {
        _nativeReplyToNative(replyId, nullptr.cast<Uint8>(), 0, 0);
      }
      return;
    }
    Uint8List? response;
    try {
      response = await handler(payload);
    } catch (_) {
      response = null;
    }
    if (replyId == 0 || _closed) return;
    if (response == null) {
      _nativeReplyToNative(replyId, nullptr.cast<Uint8>(), 0, 0);
      return;
    }
    Pointer<Uint8> ptr = nullptr.cast<Uint8>();
    var replied = false;
    try {
      if (response.isNotEmpty) {
        ptr = _copyToNative(response);
      }
      _nativeReplyToNative(replyId, ptr, response.length, 1);
      replied = true;
    } catch (_) {
      // Ensure the native waiter is still released on allocation failure.
    } finally {
      if (ptr != nullptr) _nativeFree(ptr);
      if (!replied && !_closed) {
        _nativeReplyToNative(replyId, nullptr.cast<Uint8>(), 0, 0);
      }
    }
  }

  Pointer<Uint8> _copyToNative(List<int> bytes) {
    if (bytes.length > _maxMessageBytes) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'Channel payload exceeds $_maxMessageBytes bytes.',
      );
    }
    final len = bytes.isEmpty ? 1 : bytes.length;
    final ptr = _nativeAlloc(len);
    if (ptr == nullptr) {
      throw StateError('Out of native memory allocating $len bytes.');
    }
    if (bytes.isNotEmpty) {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
    }
    return ptr;
  }
}
