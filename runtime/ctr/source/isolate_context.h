#ifndef CTR_ISOLATE_CONTEXT_H_
#define CTR_ISOLATE_CONTEXT_H_
#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include "report.h"
#include "resource_limits.h"
namespace ctr {
// Shared across the main isolate and all lightweight child isolates spawned in
// the same isolate group. Must outlive Dart_Cleanup().
struct IsolateGroupContext {
  static constexpr int kMaxLiveChildIsolates = ctr::kMaxLiveChildIsolates;

  Report* report = nullptr;
  const char* script = nullptr;
  Runner* runner = nullptr;
  // The VM passes the spawning isolate's data to the group creator even
  // when it runs on a worker thread with no current isolate.
  struct CallbackData {
    IsolateGroupContext* group;
  };
  CallbackData primary{this};
  CallbackData lightweight{this};
  IsolateGroupContext* application = this;
  // Set once on the application before starting the VM. New groups and
  // lightweight children inherit the same standalone launcher settings.
  bool disable_exit = false;
  bool compile_all = false;
  std::string kernel_uri;
  std::unique_ptr<uint8_t[]> kernel;
  intptr_t kernel_size = 0;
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
