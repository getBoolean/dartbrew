import 'dart:convert';
import 'dart:typed_data';

import 'channels.dart' show MethodCall, PlatformException;

/// Codec that encodes and decodes messages of type [T] as binary buffers.
abstract interface class MessageCodec<T> {
  Uint8List? encodeMessage(T message);
  T decodeMessage(Uint8List? message);
}

/// Codec that encodes and decodes [MethodCall]s and method envelopes.
abstract interface class MethodCodec {
  Uint8List encodeMethodCall(MethodCall methodCall);
  MethodCall decodeMethodCall(Uint8List? methodCall);
  Uint8List encodeSuccessEnvelope(Object? result);
  Uint8List encodeErrorEnvelope({
    required String code,
    String? message,
    Object? details,
  });
  Object? decodeEnvelope(Uint8List envelope);
}

/// Binary message codec compatible with Flutter's `StandardMessageCodec` wire
/// format (type tags 0–14, host-endian numbers, 4/8-byte typed-data alignment).
final class StandardMessageCodec implements MessageCodec<Object?> {
  const StandardMessageCodec();

  static const _tagNull = 0;
  static const _tagTrue = 1;
  static const _tagFalse = 2;
  static const _tagInt32 = 3;
  static const _tagInt64 = 4;
  // Native plugins can send a large integer as hexadecimal text. Flutter
  // decodes it as a String and never emits this tag from Dart.
  static const _tagLargeInt = 5;
  static const _tagFloat64 = 6;
  static const _tagString = 7;
  static const _tagUint8List = 8;
  static const _tagInt32List = 9;
  static const _tagInt64List = 10;
  static const _tagFloat64List = 11;
  static const _tagList = 12;
  static const _tagMap = 13;
  static const _tagFloat32List = 14;

  static const _maxNestingDepth = 128;

  @override
  Uint8List? encodeMessage(Object? message) {
    if (message == null) return null;
    final writer = _WriteBuffer();
    _writeValue(writer, message, depth: 0);
    return writer.done();
  }

  @override
  Object? decodeMessage(Uint8List? message) {
    if (message == null) return null;
    final reader = _ReadBuffer(message);
    final result = _readValue(reader, depth: 0);
    if (reader.hasRemaining) {
      throw const FormatException('Message corrupted: trailing bytes.');
    }
    return result;
  }

  void _writeValue(_WriteBuffer writer, Object? value, {required int depth}) {
    if (depth > _maxNestingDepth) {
      throw FormatException(
        'Message nesting exceeds maximum depth ($_maxNestingDepth).',
      );
    }
    if (value == null) {
      writer.putUint8(_tagNull);
    } else if (value is bool) {
      writer.putUint8(value ? _tagTrue : _tagFalse);
    } else if (value is int) {
      if (value >= -0x80000000 && value <= 0x7fffffff) {
        writer.putUint8(_tagInt32);
        writer.putInt32(value);
      } else {
        writer.putUint8(_tagInt64);
        writer.putInt64(value);
      }
    } else if (value is double) {
      writer.putUint8(_tagFloat64);
      writer.alignTo(8);
      writer.putFloat64(value);
    } else if (value is String) {
      writer.putUint8(_tagString);
      final bytes = utf8.encode(value);
      _writeSize(writer, bytes.length);
      writer.putBytes(bytes);
    } else if (value is Uint8List) {
      writer.putUint8(_tagUint8List);
      _writeSize(writer, value.length);
      writer.putBytes(value);
    } else if (value is Int32List) {
      writer.putUint8(_tagInt32List);
      _writeSize(writer, value.length);
      writer.alignTo(4);
      writer.putBytes(
        value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
      );
    } else if (value is Int64List) {
      writer.putUint8(_tagInt64List);
      _writeSize(writer, value.length);
      writer.alignTo(8);
      writer.putBytes(
        value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
      );
    } else if (value is Float32List) {
      writer.putUint8(_tagFloat32List);
      _writeSize(writer, value.length);
      writer.alignTo(4);
      writer.putBytes(
        value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
      );
    } else if (value is Float64List) {
      writer.putUint8(_tagFloat64List);
      _writeSize(writer, value.length);
      writer.alignTo(8);
      writer.putBytes(
        value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
      );
    } else if (value is List<Object?>) {
      writer.putUint8(_tagList);
      _writeSize(writer, value.length);
      for (final item in value) {
        _writeValue(writer, item, depth: depth + 1);
      }
    } else if (value is Map<Object?, Object?>) {
      writer.putUint8(_tagMap);
      _writeSize(writer, value.length);
      for (final entry in value.entries) {
        _writeValue(writer, entry.key, depth: depth + 1);
        _writeValue(writer, entry.value, depth: depth + 1);
      }
    } else {
      throw ArgumentError.value(
        value,
        'value',
        'Unsupported StandardMessageCodec value type ${value.runtimeType}',
      );
    }
  }

  Object? _readValue(_ReadBuffer reader, {required int depth}) {
    if (depth > _maxNestingDepth) {
      throw FormatException(
        'Message nesting exceeds maximum depth ($_maxNestingDepth).',
      );
    }
    final type = reader.getUint8();
    return switch (type) {
      _tagNull => null,
      _tagTrue => true,
      _tagFalse => false,
      _tagInt32 => reader.getInt32(),
      _tagInt64 => reader.getInt64(),
      _tagFloat64 => () {
        reader.alignTo(8);
        return reader.getFloat64();
      }(),
      _tagLargeInt ||
      _tagString => utf8.decode(reader.getUint8List(_readSize(reader))),
      _tagUint8List => reader.getUint8List(_readSize(reader)),
      _tagInt32List => () {
        final len = _readSize(reader);
        reader.alignTo(4);
        return reader.getInt32List(len);
      }(),
      _tagInt64List => () {
        final len = _readSize(reader);
        reader.alignTo(8);
        return reader.getInt64List(len);
      }(),
      _tagFloat32List => () {
        final len = _readSize(reader);
        reader.alignTo(4);
        return reader.getFloat32List(len);
      }(),
      _tagFloat64List => () {
        final len = _readSize(reader);
        reader.alignTo(8);
        return reader.getFloat64List(len);
      }(),
      _tagList => () {
        final len = _readSize(reader);
        if (len > reader.remaining) {
          throw const FormatException('List length exceeds remaining bytes.');
        }
        return <Object?>[
          for (var i = 0; i < len; i++) _readValue(reader, depth: depth + 1),
        ];
      }(),
      _tagMap => () {
        final len = _readSize(reader);
        if (len * 2 > reader.remaining) {
          throw const FormatException('Map length exceeds remaining bytes.');
        }
        final map = <Object?, Object?>{};
        for (var i = 0; i < len; i++) {
          final key = _readValue(reader, depth: depth + 1);
          final val = _readValue(reader, depth: depth + 1);
          map[key] = val;
        }
        return map;
      }(),
      _ => throw FormatException('Unknown StandardMessageCodec tag: $type'),
    };
  }

  static void _writeSize(_WriteBuffer writer, int value) {
    if (value < 0) {
      throw ArgumentError.value(value, 'value', 'Size must be non-negative');
    }
    if (value < 254) {
      writer.putUint8(value);
    } else if (value <= 0xffff) {
      writer.putUint8(254);
      writer.putUint16(value);
    } else if (value <= 0xffffffff) {
      writer.putUint8(255);
      writer.putUint32(value);
    } else {
      throw ArgumentError.value(value, 'value', 'Size exceeds uint32 max');
    }
  }

  static int _readSize(_ReadBuffer reader) {
    final first = reader.getUint8();
    return switch (first) {
      < 254 => first,
      254 => reader.getUint16(),
      255 => reader.getUint32(),
      _ => throw StateError('Unreachable size prefix $first'),
    };
  }
}

/// Method codec compatible with Flutter's `StandardMethodCodec` envelope format.
final class StandardMethodCodec implements MethodCodec {
  final StandardMessageCodec messageCodec;

  const StandardMethodCodec([this.messageCodec = const StandardMessageCodec()]);

  @override
  Uint8List encodeMethodCall(MethodCall methodCall) {
    final writer = _WriteBuffer();
    messageCodec._writeValue(writer, methodCall.method, depth: 0);
    messageCodec._writeValue(writer, methodCall.arguments, depth: 0);
    return writer.done();
  }

  @override
  MethodCall decodeMethodCall(Uint8List? methodCall) {
    if (methodCall == null) {
      throw const FormatException('Null method call envelope.');
    }
    final reader = _ReadBuffer(methodCall);
    final method = messageCodec._readValue(reader, depth: 0);
    final arguments = messageCodec._readValue(reader, depth: 0);
    if (method is! String || reader.hasRemaining) {
      throw const FormatException('Invalid method call envelope.');
    }
    return MethodCall(method, arguments);
  }

  @override
  Uint8List encodeSuccessEnvelope(Object? result) {
    final writer = _WriteBuffer()..putUint8(0);
    messageCodec._writeValue(writer, result, depth: 0);
    return writer.done();
  }

  @override
  Uint8List encodeErrorEnvelope({
    required String code,
    String? message,
    Object? details,
  }) {
    final writer = _WriteBuffer()..putUint8(1);
    messageCodec._writeValue(writer, code, depth: 0);
    messageCodec._writeValue(writer, message, depth: 0);
    messageCodec._writeValue(writer, details, depth: 0);
    return writer.done();
  }

  @override
  Object? decodeEnvelope(Uint8List envelope) {
    if (envelope.isEmpty) {
      throw const FormatException('Empty reply envelope.');
    }
    final reader = _ReadBuffer(envelope);
    final status = reader.getUint8();
    if (status == 0) {
      final result = messageCodec._readValue(reader, depth: 0);
      if (reader.hasRemaining) {
        throw const FormatException('Trailing bytes in success envelope.');
      }
      return result;
    }
    if (status == 1) {
      final code = messageCodec._readValue(reader, depth: 0);
      final message = messageCodec._readValue(reader, depth: 0);
      final details = messageCodec._readValue(reader, depth: 0);
      final stacktrace = reader.hasRemaining
          ? messageCodec._readValue(reader, depth: 0)
          : null;
      if (code is! String ||
          (message != null && message is! String) ||
          (stacktrace != null && stacktrace is! String) ||
          reader.hasRemaining) {
        throw const FormatException('Invalid error envelope.');
      }
      throw PlatformException(
        code: code,
        message: message as String?,
        details: details,
        stacktrace: stacktrace as String?,
      );
    }
    throw FormatException('Invalid reply envelope status byte: $status');
  }
}

final class _WriteBuffer {
  Uint8List _buffer = Uint8List(64);
  late ByteData _view = ByteData.sublistView(_buffer);
  int _length = 0;

  void _ensure(int extra) {
    final needed = _length + extra;
    if (needed <= _buffer.length) return;
    var next = _buffer.length * 2;
    while (next < needed) {
      next *= 2;
    }
    final grown = Uint8List(next)..setRange(0, _length, _buffer);
    _buffer = grown;
    _view = ByteData.sublistView(_buffer);
  }

  void putUint8(int value) {
    _ensure(1);
    _buffer[_length++] = value;
  }

  void putUint16(int value) {
    _ensure(2);
    _view.setUint16(_length, value, Endian.host);
    _length += 2;
  }

  void putUint32(int value) {
    _ensure(4);
    _view.setUint32(_length, value, Endian.host);
    _length += 4;
  }

  void putInt32(int value) {
    _ensure(4);
    _view.setInt32(_length, value, Endian.host);
    _length += 4;
  }

  void putInt64(int value) {
    _ensure(8);
    _view.setInt64(_length, value, Endian.host);
    _length += 8;
  }

  void putFloat64(double value) {
    _ensure(8);
    _view.setFloat64(_length, value, Endian.host);
    _length += 8;
  }

  void alignTo(int alignment) {
    final mod = _length % alignment;
    if (mod == 0) return;
    final pad = alignment - mod;
    _ensure(pad);
    _buffer.fillRange(_length, _length + pad, 0);
    _length += pad;
  }

  void putBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    _ensure(bytes.length);
    _buffer.setRange(_length, _length + bytes.length, bytes);
    _length += bytes.length;
  }

  Uint8List done() => Uint8List.fromList(_buffer.sublist(0, _length));
}

final class _ReadBuffer {
  final Uint8List _bytes;
  final ByteData _data;
  int _offset = 0;

  _ReadBuffer(this._bytes) : _data = ByteData.sublistView(_bytes);

  int get remaining => _bytes.length - _offset;
  bool get hasRemaining => _offset < _bytes.length;

  void _require(int count) {
    if (count < 0 || count > remaining) {
      throw const FormatException('Unexpected end of message buffer.');
    }
  }

  int getUint8() {
    _require(1);
    return _bytes[_offset++];
  }

  int getUint16() {
    _require(2);
    final v = _data.getUint16(_offset, Endian.host);
    _offset += 2;
    return v;
  }

  int getUint32() {
    _require(4);
    final v = _data.getUint32(_offset, Endian.host);
    _offset += 4;
    return v;
  }

  int getInt32() {
    _require(4);
    final v = _data.getInt32(_offset, Endian.host);
    _offset += 4;
    return v;
  }

  int getInt64() {
    _require(8);
    final v = _data.getInt64(_offset, Endian.host);
    _offset += 8;
    return v;
  }

  double getFloat64() {
    _require(8);
    final v = _data.getFloat64(_offset, Endian.host);
    _offset += 8;
    return v;
  }

  void alignTo(int alignment) {
    final mod = _offset % alignment;
    if (mod == 0) return;
    final pad = alignment - mod;
    _require(pad);
    _offset += pad;
  }

  Uint8List getUint8List(int count) {
    _require(count);
    final out = Uint8List.fromList(_bytes.sublist(_offset, _offset + count));
    _offset += count;
    return out;
  }

  Int32List getInt32List(int count) {
    final byteLen = count * 4;
    _require(byteLen);
    final out = Int32List(count);
    for (var i = 0; i < count; i++) {
      out[i] = _data.getInt32(_offset + i * 4, Endian.host);
    }
    _offset += byteLen;
    return out;
  }

  Int64List getInt64List(int count) {
    final byteLen = count * 8;
    _require(byteLen);
    final out = Int64List(count);
    for (var i = 0; i < count; i++) {
      out[i] = _data.getInt64(_offset + i * 8, Endian.host);
    }
    _offset += byteLen;
    return out;
  }

  Float32List getFloat32List(int count) {
    final byteLen = count * 4;
    _require(byteLen);
    final out = Float32List(count);
    for (var i = 0; i < count; i++) {
      out[i] = _data.getFloat32(_offset + i * 4, Endian.host);
    }
    _offset += byteLen;
    return out;
  }

  Float64List getFloat64List(int count) {
    final byteLen = count * 8;
    _require(byteLen);
    final out = Float64List(count);
    for (var i = 0; i < count; i++) {
      out[i] = _data.getFloat64(_offset + i * 8, Endian.host);
    }
    _offset += byteLen;
    return out;
  }
}
