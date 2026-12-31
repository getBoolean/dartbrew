import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';

int counter = 0;
int reassembleCount = 0;

String currentLabel() => 'v1';

class BannerState {
  String text() => currentLabel();
}

void _childWorker(SendPort readyPort) {
  final keepAlive = ReceivePort();
  readyPort.send(keepAlive.sendPort);
}

Future<void> main(List<String> args) async {
  developer.registerExtension('ext.dartbrew.reassemble', (
    method,
    params,
  ) async {
    reassembleCount++;
    stdout.writeln('reassemble:$reassembleCount');
    print('reassemble-print:$reassembleCount');
    developer.log(
      'reassembled #$reassembleCount',
      name: 'hot_reload',
      level: 800,
    );
    return developer.ServiceExtensionResponse.result(
      jsonEncode({'reassembleCount': reassembleCount}),
    );
  });

  if (args.contains('--exit-clean')) {
    developer.log('clean exit requested', name: 'hot_reload', level: 800);
    stdout.writeln('clean-exit:ok:exitCode=$exitCode');
    return;
  }

  if (args.contains('--crash')) {
    exitCode = 7;
    final ready = ReceivePort();
    await Isolate.spawn(_childWorker, ready.sendPort);
    await ready.first;
    ready.close();
    stdout.writeln('before-crash:exitCode=7');
    throw StateError('intentional-hot-reload-crash');
  }

  final banner = BannerState();
  stdout.writeln('boot:label=${banner.text()}:exitCode=$exitCode');
  print('boot-print:label=${banner.text()}:exitCode=$exitCode');
  stderr.writeln('boot-stderr:ready');
  developer.log(
    'boot info label=${banner.text()}',
    name: 'hot_reload',
    level: 800,
  );
  developer.log(
    'boot warning label=${banner.text()}',
    name: 'hot_reload',
    level: 900,
  );
  developer.log(
    'boot severe label=${banner.text()}',
    name: 'hot_reload',
    level: 1000,
  );

  Timer.periodic(const Duration(seconds: 1), (_) {
    counter++;
    final label = currentLabel();
    stdout.writeln('tick:$counter:$label:r=$reassembleCount');
    print('tick-print:$counter:$label:r=$reassembleCount');
    developer.log('tick=$counter label=$label', name: 'hot_reload', level: 800);
  });
}
