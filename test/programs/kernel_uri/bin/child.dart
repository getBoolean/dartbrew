import 'dart:isolate';

Future<void> main(List<String> arguments, Object? message) async {
  final answer = await Isolate.run(() => 6 * 7);
  (message! as SendPort).send('${arguments.single}:$answer');
}
