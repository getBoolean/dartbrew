#include <bit>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstring>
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

void CheckCompare() {
  using Limits = std::numeric_limits<double>;
  const double denorm = Limits::denorm_min();
  const double twice_denorm = denorm * 2.0;
  const double qnan = Limits::quiet_NaN();
  const double snan = Limits::signaling_NaN();

  // Explicit subnormal, signed-zero, and NaN cases.
  assert(CtrDoubleCompare(0.0, denorm) == -1);
  assert(CtrDoubleCompare(denorm, 0.0) == 1);
  assert(CtrDoubleCompare(-denorm, 0.0) == -1);
  assert(CtrDoubleCompare(0.0, -denorm) == 1);
  assert(CtrDoubleCompare(-0.0, 0.0) == 0);
  assert(CtrDoubleCompare(0.0, -0.0) == 0);
  assert(CtrDoubleCompare(denorm, twice_denorm) == -1);
  assert(CtrDoubleCompare(twice_denorm, denorm) == 1);
  assert(CtrDoubleCompare(qnan, 0.0) == 2);
  assert(CtrDoubleCompare(0.0, qnan) == 2);
  assert(CtrDoubleCompare(snan, qnan) == 2);
  assert(CtrDoubleCompare(snan, snan) == 2);

  const double edges[] = {
      0.0, -0.0, denorm, twice_denorm, -denorm, -twice_denorm,
      Limits::min(), -Limits::min(), Limits::max(), -Limits::max(),
      Limits::infinity(), -Limits::infinity(), qnan, snan, 1.0, -1.0,
  };
  auto expected_compare = [](double a, double b) -> int {
    if (std::isnan(a) || std::isnan(b)) return 2;
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
  };
  for (double a : edges) {
    for (double b : edges) {
      assert(CtrDoubleCompare(a, b) == expected_compare(a, b));
    }
  }
  std::mt19937_64 rng(0x437473);
  for (int i = 0; i < 100000; ++i) {
    const double a = std::bit_cast<double>(rng());
    const double b = std::bit_cast<double>(rng());
    assert(CtrDoubleCompare(a, b) == expected_compare(a, b));
  }
}

void CheckTryDoubleToInt64() {
  using Limits = std::numeric_limits<double>;
  constexpr int64_t kSentinel = 0x123456789abcdefLL;
  constexpr double kMinInt64 = -9223372036854775808.0;
  constexpr double kMaxInt64Exclusive = 9223372036854775808.0;
  constexpr double kMaxExactInt64Double = 9223372036854774784.0;

  auto expect_ok = [&](double input, int64_t expected) {
    int64_t out = kSentinel;
    assert(CtrTryDoubleToInt64(input, &out));
    assert(out == expected);
  };
  auto expect_fail = [&](double input) {
    int64_t out = kSentinel;
    assert(!CtrTryDoubleToInt64(input, &out));
    assert(out == kSentinel);
  };

  expect_ok(0.0, 0);
  expect_ok(-0.0, 0);
  expect_ok(42.0, 42);
  expect_ok(-42.0, -42);
  expect_ok(kMinInt64, std::numeric_limits<int64_t>::min());
  assert(std::nextafter(kMaxInt64Exclusive, 0.0) == kMaxExactInt64Double);
  expect_ok(kMaxExactInt64Double, 9223372036854774784LL);

  expect_fail(Limits::denorm_min());
  expect_fail(-Limits::denorm_min());
  expect_fail(1.5);
  expect_fail(-1.5);
  expect_fail(kMaxInt64Exclusive);
  expect_fail(std::nextafter(kMinInt64, -Limits::infinity()));
  expect_fail(1e100);
  expect_fail(-1e100);
  expect_fail(Limits::infinity());
  expect_fail(-Limits::infinity());
  expect_fail(Limits::quiet_NaN());
  expect_fail(Limits::signaling_NaN());
}

void CheckFloatHelpers() {
  using FLimits = std::numeric_limits<float>;
  const float denorm = FLimits::denorm_min();
  const float edges[] = {
      0.0f, -0.0f, denorm, -denorm, denorm * 2.0f, FLimits::min(),
      FLimits::max(), FLimits::infinity(), -FLimits::infinity(),
      FLimits::quiet_NaN(), 1.0f, -2.5f,
  };
  auto equal_float = [](float actual, float expected) {
    if (std::isnan(expected)) {
      assert(std::isnan(actual));
    } else {
      assert(std::bit_cast<uint32_t>(actual) ==
             std::bit_cast<uint32_t>(expected));
    }
  };
  auto equal_double = [](double actual, double expected) {
    if (std::isnan(expected)) {
      assert(std::isnan(actual));
    } else {
      assert(std::bit_cast<uint64_t>(actual) ==
             std::bit_cast<uint64_t>(expected));
    }
  };
  for (float a : edges) {
    const double widened = CtrWidenFloat(a);
    equal_float(CtrNarrowDouble(widened), a);
    uint32_t slot[2] = {0, 0};
    std::memcpy(slot, &a, sizeof(a));
    CtrFloatConvert(slot, /*narrow=*/0);
    double from_slot = 0.0;
    std::memcpy(&from_slot, slot, sizeof(from_slot));
    equal_double(from_slot, widened);
    CtrFloatConvert(slot, /*narrow=*/1);
    float narrowed_slot = 0.0f;
    std::memcpy(&narrowed_slot, slot, sizeof(narrowed_slot));
    equal_float(narrowed_slot, a);
    for (float b : edges) {
      equal_float(CtrFloatMul(a, b), a * b);
      equal_float(CtrFloatDiv(a, b), a / b);
    }
  }

  // Non-exact double -> float narrowing (underflow, subnormal, ties, overflow, NaN).
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(5e-324)) == 0x00000000u);
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(-5e-324)) == 0x80000000u);
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(1.401298464324817e-45)) ==
         std::bit_cast<uint32_t>(FLimits::denorm_min()));
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(1.0 + 0x1p-24)) ==
         0x3f800000u);
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(1.0 + 0x1p-24 + 0x1p-52)) ==
         0x3f800001u);
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(1.0 + 0x1p-23 + 0x1p-24)) ==
         0x3f800002u);
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(1e39)) ==
         std::bit_cast<uint32_t>(FLimits::infinity()));
  assert(std::bit_cast<uint32_t>(CtrNarrowDouble(-1e39)) ==
         std::bit_cast<uint32_t>(-FLimits::infinity()));
  assert(std::isnan(CtrNarrowDouble(std::numeric_limits<double>::quiet_NaN())));
}

}  // namespace

int main() {
  Check<float, uint32_t>(CtrFloatAdd, CtrFloatSub);
  Check<double, uint64_t>(CtrDoubleAdd, CtrDoubleSub);
  CheckCompare();
  CheckTryDoubleToInt64();
  CheckFloatHelpers();
}
