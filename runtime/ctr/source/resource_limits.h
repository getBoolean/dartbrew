#ifndef CTR_RESOURCE_LIMITS_H_
#define CTR_RESOURCE_LIMITS_H_

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <optional>

namespace ctr {

// Lightweight isolates multiplex onto the bounded VM ThreadPool rather than
// creating one OS thread per isolate, so 32 concurrent child isolates stay
// within CTR's thread/memory budgets while preventing unbounded spawn bombs.
inline constexpr int kMaxLiveChildIsolates = 32;

// Minimum and maximum Dart old-gen heap caps (in MiB) enforced via
// --old_gen_heap_size so exhaustion raises a catchable OutOfMemoryError before
// libc/Horizon OS runs out of application heap.
inline constexpr int kMinOldGenHeapMb = 8;
inline constexpr int kMaxOldGenHeapMb = 36;

// Fallback old-gen caps when the C heap span cannot be queried.
inline constexpr int kFallbackAotOldGenMb = 28;
inline constexpr int kFallbackJitOldGenMb = 20;

// New-gen semi-space sizes (in MiB) and available-heap threshold selecting
// between them.
inline constexpr int kLargeNewGenSemiMb = 4;
inline constexpr int kSmallNewGenSemiMb = 2;
inline constexpr int64_t kLargeNewGenThresholdMb = 48;

// C heap reserved (in MiB) for native C++ VM metadata, thread stacks,
// BoringSSL buffers, soc:U, dart:io, and loaded shared objects.
inline constexpr int kAotNativeReserveMb = 20;
inline constexpr int kJitNativeReserveMb = 28;

// VirtualMemory::AllocateAligned allocates (size + alignment - page_size) from
// newlib's heap without trimming sub-segments, so aligned 512 KiB Dart heap
// pages require roughly 2x backing space in the C heap.
inline constexpr int kVirtualMemoryBackingFactor = 2;

struct HeapBudget {
  int old_gen_mb = kFallbackAotOldGenMb;
  int new_gen_semi_mb = kLargeNewGenSemiMb;
};

struct HeapFlagStrings {
  char old_gen[40] = {};
  char new_gen[40] = {};
};

inline HeapBudget ComputeHeapBudget(
    std::optional<size_t> available_c_heap_bytes,
    bool precompiled) {
  if (!available_c_heap_bytes.has_value()) {
    return HeapBudget{
        precompiled ? kFallbackAotOldGenMb : kFallbackJitOldGenMb,
        kLargeNewGenSemiMb,
    };
  }
  const int64_t avail_mb =
      static_cast<int64_t>(*available_c_heap_bytes / (1024u * 1024u));
  const int64_t new_gen_semi_mb = (avail_mb >= kLargeNewGenThresholdMb)
                                      ? kLargeNewGenSemiMb
                                      : kSmallNewGenSemiMb;
  const int64_t reserve_mb =
      precompiled ? kAotNativeReserveMb : kJitNativeReserveMb;
  // Two semi-spaces each need kVirtualMemoryBackingFactor backing space.
  const int64_t new_gen_backing_mb =
      2 * kVirtualMemoryBackingFactor * new_gen_semi_mb;
  const int64_t remaining_mb = avail_mb - reserve_mb - new_gen_backing_mb;
  int64_t old_gen_mb =
      remaining_mb > 0 ? remaining_mb / kVirtualMemoryBackingFactor : 0;
  if (old_gen_mb < kMinOldGenHeapMb) old_gen_mb = kMinOldGenHeapMb;
  if (old_gen_mb > kMaxOldGenHeapMb) old_gen_mb = kMaxOldGenHeapMb;
  return HeapBudget{
      static_cast<int>(old_gen_mb),
      static_cast<int>(new_gen_semi_mb),
  };
}

inline HeapFlagStrings FormatHeapFlags(const HeapBudget& budget) {
  HeapFlagStrings out;
  std::snprintf(out.old_gen, sizeof(out.old_gen), "--old_gen_heap_size=%d",
                budget.old_gen_mb);
  std::snprintf(out.new_gen, sizeof(out.new_gen), "--new_gen_semi_max_size=%d",
                budget.new_gen_semi_mb);
  return out;
}

}  // namespace ctr

#endif  // CTR_RESOURCE_LIMITS_H_
