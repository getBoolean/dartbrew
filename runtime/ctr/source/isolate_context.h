#ifndef CTR_ISOLATE_CONTEXT_H_
#define CTR_ISOLATE_CONTEXT_H_
#include <atomic>
#include "report.h"
namespace ctr {
// Shared across the main isolate and all lightweight child isolates spawned in
// the same isolate group. Must outlive Dart_Cleanup().
struct IsolateGroupContext {
  // Lightweight isolates multiplex onto the bounded VM ThreadPool rather than
  // creating one OS thread per isolate, so 32 concurrent child isolates stay
  // within CTR's thread/memory budgets while preventing unbounded spawn bombs.
  static constexpr int kMaxLiveChildIsolates = 32;

  Report* report = nullptr;
  const char* script = nullptr;
  std::atomic<int> live_children{0};
  std::atomic<bool> shutting_down{false};

  bool TryAcquireChildSlot() {
    if (shutting_down.load(std::memory_order_acquire)) return false;
    int current = live_children.load(std::memory_order_relaxed);
    while (current < kMaxLiveChildIsolates) {
      if (shutting_down.load(std::memory_order_acquire)) return false;
      if (live_children.compare_exchange_weak(
              current, current + 1, std::memory_order_acq_rel,
              std::memory_order_relaxed)) {
        if (shutting_down.load(std::memory_order_acquire)) {
          live_children.fetch_sub(1, std::memory_order_acq_rel);
          return false;
        }
        return true;
      }
    }
    return false;
  }

  void ReleaseChildSlot() {
    live_children.fetch_sub(1, std::memory_order_acq_rel);
  }

  void BeginShutdown() {
    shutting_down.store(true, std::memory_order_release);
  }
};
}  // namespace ctr
#endif
