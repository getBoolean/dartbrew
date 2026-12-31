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

  // 1b. VM Service JIT reserves extra native C-heap headroom.
  {
    const auto fallback =
        ctr::ComputeHeapBudget(std::nullopt, /*precompiled=*/false,
                               /*vm_service_enabled=*/true);
    assert(fallback.old_gen_mb == ctr::kFallbackVmServiceJitOldGenMb);
    assert(fallback.old_gen_mb == 16);
    assert(fallback.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);

    const auto n3ds_jit =
        ctr::ComputeHeapBudget(70u * kMiB, false, true);
    assert(n3ds_jit.old_gen_mb == 18);
    assert(n3ds_jit.new_gen_semi_mb == 4);
    assert(n3ds_jit.old_gen_mb + 2 * n3ds_jit.new_gen_semi_mb +
               ctr::kJitNativeReserveMb + ctr::kVmServiceNativeReserveMb <=
           70);

    const auto below_thresh =
        ctr::ComputeHeapBudget(63u * kMiB, false, true);
    assert(below_thresh.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(below_thresh.old_gen_mb == 15);
    const auto at_thresh =
        ctr::ComputeHeapBudget(64u * kMiB, false, true);
    assert(at_thresh.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
    assert(at_thresh.old_gen_mb == 12);

    const auto exhausted = ctr::ComputeHeapBudget(size_t{0}, false, true);
    assert(exhausted.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(exhausted.old_gen_mb == ctr::kMinOldGenHeapMb);
    const auto tiny = ctr::ComputeHeapBudget(40u * kMiB, false, true);
    assert(tiny.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(tiny.old_gen_mb == ctr::kMinOldGenHeapMb);

    // AOT ignores vm_service_enabled in both fallback and measured branches.
    const auto aot_fallback_no_vm =
        ctr::ComputeHeapBudget(std::nullopt, true, false);
    const auto aot_fallback_vm =
        ctr::ComputeHeapBudget(std::nullopt, true, true);
    assert(aot_fallback_vm.old_gen_mb == aot_fallback_no_vm.old_gen_mb);
    assert(aot_fallback_vm.new_gen_semi_mb ==
           aot_fallback_no_vm.new_gen_semi_mb);
    for (const size_t avail : {size_t{0}, 40u * kMiB, 50u * kMiB, 63u * kMiB,
                               64u * kMiB, 70u * kMiB, 128u * kMiB}) {
      const auto no_vm = ctr::ComputeHeapBudget(avail, true, false);
      const auto with_vm = ctr::ComputeHeapBudget(avail, true, true);
      assert(with_vm.old_gen_mb == no_vm.old_gen_mb);
      assert(with_vm.new_gen_semi_mb == no_vm.new_gen_semi_mb);
    }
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

  // 4. Boundary transitions around kMinOldGenHeapMb, kMaxOldGenHeapMb, and
  //    kLargeNewGenThresholdMb (switching from kSmallNewGenSemiMb to
  //    kLargeNewGenSemiMb).
  {
    // AOT min boundary (reserve 20 + 2*2 backing = 24): 31->8 (clamped), 32->8, 33->9.
    assert(ctr::ComputeHeapBudget(31u * kMiB, true).old_gen_mb == ctr::kMinOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(32u * kMiB, true).old_gen_mb == ctr::kMinOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(33u * kMiB, true).old_gen_mb == ctr::kMinOldGenHeapMb + 1);
    // JIT min boundary (reserve 28 + 2*2 backing = 32): 39->8 (clamped), 40->8, 41->9.
    assert(ctr::ComputeHeapBudget(39u * kMiB, false).old_gen_mb == ctr::kMinOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(40u * kMiB, false).old_gen_mb == ctr::kMinOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(41u * kMiB, false).old_gen_mb == ctr::kMinOldGenHeapMb + 1);

    // kLargeNewGenThresholdMb (48 MiB), including sub-MiB truncation.
    const auto below_thresh_aot = ctr::ComputeHeapBudget(48u * kMiB - 1u, true);
    assert(below_thresh_aot.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(below_thresh_aot.old_gen_mb == 23);
    const auto at_thresh_aot = ctr::ComputeHeapBudget(48u * kMiB, true);
    assert(at_thresh_aot.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
    assert(at_thresh_aot.old_gen_mb == 20);
    const auto below_thresh_jit = ctr::ComputeHeapBudget(47u * kMiB, false);
    assert(below_thresh_jit.new_gen_semi_mb == ctr::kSmallNewGenSemiMb);
    assert(below_thresh_jit.old_gen_mb == 15);
    const auto at_thresh_jit = ctr::ComputeHeapBudget(48u * kMiB, false);
    assert(at_thresh_jit.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
    assert(at_thresh_jit.old_gen_mb == 12);

    // kMaxOldGenHeapMb (24 MiB) boundary with large new-gen (2*4 backing = 8).
    assert(ctr::ComputeHeapBudget(51u * kMiB, true).old_gen_mb == 23);
    assert(ctr::ComputeHeapBudget(52u * kMiB, true).old_gen_mb == ctr::kMaxOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(53u * kMiB, true).old_gen_mb == ctr::kMaxOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(59u * kMiB, false).old_gen_mb == 23);
    assert(ctr::ComputeHeapBudget(60u * kMiB, false).old_gen_mb == ctr::kMaxOldGenHeapMb);
    assert(ctr::ComputeHeapBudget(61u * kMiB, false).old_gen_mb == ctr::kMaxOldGenHeapMb);
  }

  // 5. Very large heap clamps cleanly to kMaxOldGenHeapMb.
  {
    const auto huge = ctr::ComputeHeapBudget(512u * kMiB, true);
    assert(huge.old_gen_mb == ctr::kMaxOldGenHeapMb);
    assert(huge.new_gen_semi_mb == ctr::kLargeNewGenSemiMb);
  }

  // 6. Flag formatting produces exact Dart VM flags.
  {
    const auto flags = ctr::FormatHeapFlags(ctr::HeapBudget{24, 4});
    assert(std::strcmp(flags.old_gen, "--old_gen_heap_size=24") == 0);
    assert(std::strcmp(flags.new_gen, "--new_gen_semi_max_size=4") == 0);
  }

  // 7. Isolate cap constant matches documented 32-child limit.
  assert(ctr::kMaxLiveChildIsolates == 32);

  const ctr::HeapBudget constrained{18, 2};
  assert(ctr::FitsHeapBudget("--old_gen_heap_size=18", constrained));
  assert(ctr::FitsHeapBudget("--old_gen_heap_size=8", constrained));
  assert(ctr::FitsHeapBudget("--old-gen_heap-size=8", constrained));
  assert(ctr::FitsHeapBudget("--new-gen-semi-max-size=1", constrained));
  assert(ctr::FitsHeapBudget("--new_gen_semi_max_size=2", constrained));
  assert(ctr::FitsHeapBudget("--inline_alloc=false", constrained));
  assert(ctr::FitsHeapBudget("-old_gen_heap_size=99", constrained));
  assert(ctr::FitsHeapBudget("positional", constrained));
  // Missing '=', empty value, negative, overflow (> 2 digits).
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size", constrained));
  assert(!ctr::FitsHeapBudget("--old-gen-heap-size", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=-1", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=-1", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=100", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=008", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=999999", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=100", constrained));
  // Exact kMinOldGenHeapMb and budget upper bounds.
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=7", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=19", constrained));
  assert(!ctr::FitsHeapBudget("--old-gen-heap-size=20", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen-heap-size=0", constrained));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=NaN", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=0", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=3", constrained));
  assert(!ctr::FitsHeapBudget("--new_gen_semi_max_size=4", constrained));
  const ctr::HeapBudget min_budget{ctr::kMinOldGenHeapMb, ctr::kSmallNewGenSemiMb};
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=7", min_budget));
  assert(ctr::FitsHeapBudget("--old_gen_heap_size=8", min_budget));
  assert(!ctr::FitsHeapBudget("--old_gen_heap_size=9", min_budget));

  std::printf("CTR resource limits host tests passed\n");
  return 0;
}
