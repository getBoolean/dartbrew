#include "resource_limits.h"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <optional>

int main() {
  constexpr size_t kMiB = 1024u * 1024u;

  // 1. Unavailable heap span (std::nullopt) returns safe AOT/JIT fallbacks.
  {
    const auto aot = ctr::ComputeHeapBudget(std::nullopt, /*precompiled=*/true);
    assert(aot.old_gen_mb == ctr::kFallbackAotOldGenMb);
    assert(aot.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);

    const auto jit =
        ctr::ComputeHeapBudget(std::nullopt, /*precompiled=*/false);
    assert(jit.old_gen_mb == ctr::kFallbackJitOldGenMb);
    assert(jit.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
  }

  // 2. Exhausted (0 bytes) or small heap clamps down to minimum (never
  //    returns the larger fallback and never underflows unsigned arithmetic).
  {
    const auto exhausted_aot = ctr::ComputeHeapBudget(size_t{0}, true);
    assert(exhausted_aot.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(exhausted_aot.old_gen_mb == ctr::kMinOldGenHeapMb);

    const auto exhausted_jit = ctr::ComputeHeapBudget(size_t{0}, false);
    assert(exhausted_jit.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(exhausted_jit.old_gen_mb == ctr::kMinOldGenHeapMb);

    const auto tiny_aot = ctr::ComputeHeapBudget(12u * kMiB, true);
    assert(tiny_aot.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(tiny_aot.old_gen_mb == ctr::kMinOldGenHeapMb);

    const auto tiny_jit = ctr::ComputeHeapBudget(20u * kMiB, false);
    assert(tiny_jit.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(tiny_jit.old_gen_mb == ctr::kMinOldGenHeapMb);
  }

  // 3. New 3DS typical ~84 MiB available C heap respects 2x VM backing factor
  //    and leaves >= native reserve MiB for C++ / BoringSSL / threads / .so.
  {
    const auto aot = ctr::ComputeHeapBudget(84u * kMiB, true);
    assert(aot.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
    // (84 - 20 - 16) / 2 = 24 MiB old-gen.
    assert(aot.old_gen_mb == 24);
    assert(2 * aot.old_gen_mb + 4 * aot.new_gen_semi_mb +
               ctr::kAotNativeReserveMb <=
           84);

    const auto jit = ctr::ComputeHeapBudget(84u * kMiB, false);
    assert(jit.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
    // (84 - 28 - 16) / 2 = 20 MiB old-gen.
    assert(jit.old_gen_mb == 20);
    assert(2 * jit.old_gen_mb + 4 * jit.new_gen_semi_mb +
               ctr::kJitNativeReserveMb <=
           84);
  }

  // 4. Very large heap clamps cleanly to kMaxOldGenHeapMb.
  {
    const auto huge = ctr::ComputeHeapBudget(512u * kMiB, true);
    assert(huge.old_gen_mb == ctr::kMaxOldGenHeapMb);
    assert(huge.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
  }

  // 5. Flag formatting produces exact Dart VM flags.
  {
    const auto flags = ctr::FormatHeapFlags(ctr::HeapBudget{24, 4});
    assert(std::strcmp(flags.old_gen, "--old_gen_heap_size=24") == 0);
    assert(std::strcmp(flags.new_gen, "--new_gen_semi_max_size=4") == 0);
  }

  // 6. Isolate cap constant matches documented 32-child limit.
  assert(ctr::kMaxLiveChildIsolates == 32);

  std::printf("CTR resource limits host tests passed\n");
  return 0;
}
