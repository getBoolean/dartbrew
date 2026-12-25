import 'dart:async';
import 'dart:convert';

// Both Map.toString and the JSON encoder enter polymorphic methods. On ARM11
// the unchecked entry used to point at the preceding cache-miss branch.
@pragma('vm:never-inline')
String _encode(Map<String, Object?> fields) {
  fields['token'] = 'diagnostic';
  final value = fields.toString();
  if (!value.contains('id: case') || !value.contains('token: diagnostic')) {
    throw StateError('Unexpected map $value');
  }
  return jsonEncode(fields);
}

Future<void> main() async {
  for (var i = 0; i < 128; i++) {
    final name = await Future.value('case$i');
    final encoded = _encode({'event': 'start', 'index': i, 'id': name});
    final result = jsonDecode(encoded) as Map<String, Object?>;
    if (result['index'] != i ||
        result['id'] != name ||
        result['token'] != 'diagnostic') {
      throw StateError('Roundtrip failed for $name');
    }
  }
  print('dispatch:128');
}
