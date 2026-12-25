#include <bit>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <limits>
#include <random>

#include "vm/ctr_double_helpers.h"

namespace {

template <typename T, typename Bits>
void Check(T (*add)(T, T), T (*sub)(T, T)) {
  auto equal = [](T actual, T expected) {
    if (std::isnan(expected)) {
      assert(std::isnan(actual));
    } else {
      assert(std::bit_cast<Bits>(actual) == std::bit_cast<Bits>(expected));
    }
  };
  auto check = [&](T a, T b) {
    equal(add(a, b), a + b);
    equal(sub(a, b), a - b);
  };
  using Limits = std::numeric_limits<T>;
  const T edges[] = {
      T{0}, -T{0}, T{1}, -T{1}, Limits::epsilon() / 2, Limits::denorm_min(),
      Limits::min(), std::nextafter(Limits::min(), T{0}), Limits::max(),
      Limits::infinity(), Limits::quiet_NaN(), static_cast<T>(0.7),
      std::nextafter(T{1}, T{0}), static_cast<T>(4294967296.0),
  };
  for (T a : edges) {
    for (T b : edges) {
      check(a, b);
      check(-a, b);
      check(a, -b);
      check(-a, -b);
    }
  }

  // Exercise cancellation and half-way cases as well as unrelated exponents.
  std::mt19937_64 rng(0x437472);
  for (int i = 0; i < 100000; ++i) {
    const T a = std::bit_cast<T>(static_cast<Bits>(rng()));
    const T b = std::bit_cast<T>(static_cast<Bits>(rng()));
    check(a, b);
    check(a, std::nextafter(a, b));
    check(a, std::ldexp(a, -Limits::digits));
  }
}

}  // namespace

int main() {
  Check<float, uint32_t>(CtrFloatAdd, CtrFloatSub);
  Check<double, uint64_t>(CtrDoubleAdd, CtrDoubleSub);
}
