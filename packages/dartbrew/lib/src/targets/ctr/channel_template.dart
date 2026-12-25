import 'dart:io';

import '../../../sdk_manifest.dart' show ctrChannelPackageFiles;
import '../../sdk/sdk.dart';

/// Creates a portable example including the sealed channel package from [sdk].
/// Read every input before the create command writes to the destination.
Map<String, String> channelTemplate(String name, NativeSdk sdk) => {
  for (final relative in ctrChannelPackageFiles)
    'vendor/dartbrew_channels/$relative': File(
      sdk.asset('packages/dartbrew_channels/$relative'),
    ).readAsStringSync(),
  'pubspec.yaml':
      '''
name: $name
description: An asynchronous Dart and C channel example for CTR.
publish_to: none
environment:
  sdk: '>=3.11.0 <4.0.0'
dependencies:
  dartbrew_channels:
    path: vendor/dartbrew_channels
dev_dependencies:
  test: ^1.33.0

dartbrew:
  title: $name
  native:
    sources:
      - native/echo.c
    include_packages:
      - dartbrew_channels
''',
  'native/echo.c': r'''
#include "dartbrew_channel.h"

// Reply with the original StandardMessageCodec bytes. The bridge copies
// the data, so the request buffer need only live through this callback.
static void Echo(const uint8_t* data, size_t length, uint64_t reply_id,
                 void* user_data) {
  (void)user_data;
  dartbrew_channel_reply(reply_id, data, length);
}

int32_t register_echo(void) {
  return dartbrew_channel_set_handler("example/echo", Echo, NULL);
}
''',
  'lib/$name.dart': r'''
import 'dart:ffi';

import 'package:dartbrew_channels/dartbrew_channels.dart';

@Native<Int32 Function()>(symbol: 'register_echo')
external int _registerEcho();

/// Sends a value to the C handler linked into the CTR application.
Future<Object?> echo(Object? value) async {
  final messenger = FfiBinaryMessenger();
  try {
    if (_registerEcho() == 0) throw StateError('Could not register echo');
    final channel = BasicMessageChannel<Object?>(
      'example/echo',
      const StandardMessageCodec(),
      messenger: messenger,
    );
    return await channel.send(value).timeout(const Duration(seconds: 5));
  } finally {
    messenger.close();
  }
}
''',
  'bin/main.dart':
      '''
import 'package:$name/$name.dart';

Future<void> main() async {
  final reply = await echo('Hello from $name');
  print('Native echo: \$reply');
}
''',
  'test/${name}_test.dart':
      '''
import 'dart:io';

import 'package:dartbrew_channels/dartbrew_channels.dart';
import 'package:$name/$name.dart';
import 'package:test/test.dart';

void main() {
  const message = <String, Object?>{'answer': 42, 'ready': true};

  test('the message survives encoding and decoding', () {
    const codec = StandardMessageCodec();
    expect(codec.decodeMessage(codec.encodeMessage(message)), message);
  });

  if (Platform.operatingSystem == 'ctr') {
    test('the linked C handler echoes the message', () async {
      expect(await echo(message), message);
    });
  }
}
''',
  'README.md':
      '''
# $name

Run `dartbrew run bin/main.dart` on CTR or `dartbrew run -d azahar bin/main.dart`
in the emulator. The app sends a string to `native/echo.c` on `example/echo`.
The C handler returns the encoded bytes. Dart awaits the reply and prints it.

Run `dartbrew test` to exercise the codec and the linked C handler on CTR.
On the host, `dart test` checks only the codec.

The SDK copied the channel package into `vendor/dartbrew_channels`. Its build
hook compiles the native message bridge when you build for CTR.
''',
  'analysis_options.yaml': '''
analyzer:
  language:
    strict-casts: true
    strict-inference: true
    strict-raw-types: true
''',
  '.gitignore': '.dart_tool/\nbuild/\n',
};
