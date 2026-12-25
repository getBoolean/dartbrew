import 'dart:typed_data';

const _tiny = 5e-324;
const _twiceTiny = 1e-323;

// Give the optimizer constant operands in an ordinary runtime method.
@pragma('vm:never-inline')
List<double> foldedResults() {
  final tiny = _tiny;
  final twiceTiny = _twiceTiny;
  return [tiny + tiny, twiceTiny - tiny, tiny * 2.0, twiceTiny / 2.0];
}

@pragma('vm:never-inline')
List<double> runtimeResults(double tiny, double twiceTiny) => [
  tiny + tiny,
  twiceTiny - tiny,
  tiny * 2.0,
  twiceTiny / 2.0,
];

int bits(double value) => (ByteData(8)..setFloat64(0, value)).getUint64(0);

// Crossing 2^32 after aligning the smaller operand used to produce a
// different rounded magnitude when the operands were reversed.
@pragma('vm:never-inline')
void checkRounding(double large, double fraction) {
  if (large - fraction != 4294967295.3 ||
      fraction - large != -4294967295.3 ||
      -large + fraction != -4294967295.3 ||
      large + -fraction != 4294967295.3 ||
      large - 0.9999999999999999 != 4294967295.0 ||
      (large - large).isNegative ||
      !(-0.0 - (large - large)).isNegative) {
    throw StateError('Incorrect binary64 rounding or zero sign');
  }
}

@pragma('vm:never-inline')
void checkVectorLanes(double small, double tiny) {
  final floats = Float32x4(small, -small, small * 2, -small * 2);
  final zeros = Float32x4.zero();
  final mask = floats.greaterThan(zeros);
  final widened = Float64x2.fromFloat32x4(floats);
  final doubles = Float64x2(tiny, -tiny);
  final pair = doubles + doubles;
  final sum = floats + floats;
  if (floats.x != small ||
      mask.signMask != 5 ||
      floats.min(zeros).y != -small ||
      floats.max(zeros).x != small ||
      sum.x != small * 2 ||
      (sum - floats).y != -small ||
      (sum * Float32x4.splat(0.5)).x != small ||
      (sum / Float32x4.splat(2)).x != small ||
      widened.x != small ||
      Float32x4.fromFloat64x2(widened).y != -small ||
      floats.sqrt().x <= 0 ||
      pair.x != _twiceTiny ||
      (pair - doubles).y != -tiny ||
      (pair * Float64x2.splat(0.5)).x != tiny ||
      (pair / Float64x2.splat(2)).x != tiny ||
      doubles.min(Float64x2.zero()).y != -tiny ||
      doubles.max(Float64x2.zero()).x != tiny ||
      doubles.sqrt().x <= 0) {
    throw StateError('Lost a subnormal SIMD lane');
  }
}

void main() {
  // Decode operands at run time so the calls exercise runtime arithmetic.
  final bytes = ByteData(8);
  final tiny = (bytes..setUint64(0, 1)).getFloat64(0);
  final twiceTiny = (bytes..setUint64(0, 2)).getFloat64(0);
  const expected = [2, 1, 2, 1];
  const names = ['add', 'subtract', 'multiply', 'divide'];
  const trials = 20000;
  for (var trial = 0; trial < trials; trial++) {
    final folded = foldedResults();
    final actual = runtimeResults(tiny, twiceTiny);
    for (var i = 0; i < expected.length; i++) {
      final foldedBits = bits(folded[i]);
      final runtimeBits = bits(actual[i]);
      if (foldedBits != expected[i] || runtimeBits != expected[i]) {
        throw StateError(
          '${names[i]}: folded=$foldedBits runtime=$runtimeBits',
        );
      }
      if (trial == trials - 1) print('${names[i]}:$runtimeBits');
    }
  }
  final small = (bytes..setUint32(0, 1)).getFloat32(0);
  if (small != 1.401298464324817e-45) {
    throw StateError('Lost a subnormal Float32 value');
  }
  checkVectorLanes(small, tiny);
  print('simd:ok');
  checkRounding(4294967296.0, 0.7);
  print('rounded:ok');
}
