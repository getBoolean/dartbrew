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

  // A 13 MiB JIT kernel leaves about 70 MiB before VM startup on hardware.
  {
    const auto jit = ctr::ComputeHeapBudget(70u * kMiB, false);
    assert(jit.new_gen_semi_mb == 4);
    assert(jit.old_gen_mb == 24);
    assert(jit.old_gen_mb + 2 * jit.new_gen_semi_mb +
               ctr::kJitNativeReserveMb <= 70);
    const auto aot = ctr::ComputeHeapBudget(50u * kMiB, true);
    assert(aot.old_gen_mb == 22);
    assert(aot.new_gen_semi_mb == 4);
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

  const ctr::HeapBudget constrained{18, 2};
  assert(ctr::FitsHeapBudget("--old_gen_heap_size=18", constrained));
  assert(ctr::FitsHeapBudget("--new-gen-semi-max-size=1", constrained));
  assert(ctr::FitsHeapBudget("--inline_alloc=false", constrained));
  assert(!ctr::FitsHeapBudget("--old-gen-heap-size=20", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen-heap-size=0", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=NaN", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=4", constrained));

  std::printf("CTR resource limits host tests passed\n");
  return 0;
}
