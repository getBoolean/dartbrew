#ifndef CTR_RESOURCE_LIMITS_H_
#define CTR_RESOURCE_LIMITS_H_

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <optional>
#include <string_view>

namespace ctr {

// Lightweight isolates multiplex onto the bounded VM ThreadPool rather than
// creating one OS thread per isolate, so 32 concurrent child isolates stay
// within CTR's thread/memory budgets while preventing unbounded spawn bombs.
inline constexpr int kMaxLiveChildIsolates = 32;

// Minimum and maximum Dart old-gen heap caps (in MiB) enforced via
// --old_gen_heap_size so exhaustion raises a catchable OutOfMemoryError before
// libc/Horizon OS runs out of application heap.
inline constexpr int kMinOldGenHeapMb = 8;
// Page slabs pack 512 KiB pages while reserving headroom for GC during OOM
// recovery.
inline constexpr int kMaxOldGenHeapMb = 24;

// Fallback old-gen caps when the C heap span cannot be queried.
inline constexpr int kFallbackAotOldGenMb = 24;
inline constexpr int kFallbackJitOldGenMb = 20;
inline constexpr int kFallbackVmServiceJitOldGenMb = 16;

// New-gen semi-space sizes (in MiB) and available-heap threshold selecting
// between them.
inline constexpr int kLargeNewGenSemiMb = 4;
inline constexpr int kSmallNewGenSemiMb = 2;
inline constexpr int64_t kLargeNewGenThresholdMb = 48;

// C heap reserved (in MiB) for native C++ VM metadata, thread stacks,
// BoringSSL buffers, soc:U, dart:io, and loaded shared objects.
inline constexpr int kAotNativeReserveMb = 20;
inline constexpr int kJitNativeReserveMb = 28;
inline constexpr int kVmServiceNativeReserveMb = 16;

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
    bool precompiled,
    bool vm_service_enabled = false) {
  const bool vm_service = vm_service_enabled && !precompiled;
  if (!available_c_heap_bytes.has_value()) {
    return HeapBudget{
        precompiled ? kFallbackAotOldGenMb
                    : (vm_service ? kFallbackVmServiceJitOldGenMb
                                  : kFallbackJitOldGenMb),
        kLargeNewGenSemiMb,
    };
  }
  const int64_t avail_mb =
      static_cast<int64_t>(*available_c_heap_bytes / (1024u * 1024u));
  const int64_t vm_service_reserve_mb =
      vm_service ? kVmServiceNativeReserveMb : 0;
  const int64_t new_gen_semi_mb =
      (avail_mb >= kLargeNewGenThresholdMb + vm_service_reserve_mb)
          ? kLargeNewGenSemiMb
          : kSmallNewGenSemiMb;
  const int64_t reserve_mb =
      (precompiled ? kAotNativeReserveMb : kJitNativeReserveMb) +
      vm_service_reserve_mb;
  // libc owns the alignment padding and can reuse it for native allocations.
  const int64_t new_gen_backing_mb = 2 * new_gen_semi_mb;
  int64_t old_gen_mb = avail_mb - reserve_mb - new_gen_backing_mb;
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

// A test can request less memory than the default. Reject a variant that
// needs more than this particular launch can supply, even if the SDK accepts
// it on machines with a larger C heap. Dart treats '-' and '_' identically.
inline bool FitsHeapBudget(std::string_view flag, const HeapBudget& budget) {
  if (flag.substr(0, 2) != "--") return true;
  flag.remove_prefix(2);
  const auto equals = flag.find('=');
  const auto name = flag.substr(0, equals);
  const auto matches = [name](std::string_view key) {
    if (name.size() != key.size()) return false;
    for (size_t i = 0; i < name.size(); ++i) {
      if ((name[i] == '-' ? '_' : name[i]) != key[i]) return false;
    }
    return true;
  };
  const bool old = matches("old_gen_heap_size");
  if (!old && !matches("new_gen_semi_max_size")) return true;
  if (equals == std::string_view::npos) return false;
  const auto number = flag.substr(equals + 1);
  if (number.empty() || number.size() > 2) return false;
  int mb = 0;
  for (char digit : number) {
    if (digit < '0' || digit > '9') return false;
    mb = 10 * mb + digit - '0';
  }
  return old ? mb >= kMinOldGenHeapMb && mb <= budget.old_gen_mb
             : mb > 0 && mb <= budget.new_gen_semi_mb;
}

}  // namespace ctr

#endif  // CTR_RESOURCE_LIMITS_H_
