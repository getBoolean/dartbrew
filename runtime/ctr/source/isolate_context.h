#ifndef CTR_ISOLATE_CONTEXT_H_
#define CTR_ISOLATE_CONTEXT_H_
#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <unordered_set>
#include "report.h"
#include "resource_limits.h"
#include "sync.h"
namespace ctr {
struct KernelBuffer {
  std::unique_ptr<uint8_t[]> bytes;
  intptr_t size = 0;
};

// Shared across the main isolate and all lightweight child isolates spawned in
// the same isolate group. The root application context must outlive
// Dart_Cleanup(); per-generation and child-group contexts are heap-allocated
// and freed in Embedder::CleanupGroup().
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
  bool is_app_generation = false;
  std::string kernel_uri;
  std::string romfs_root;
  std::string package_config_uri;
  std::string package_config_json;
  std::shared_ptr<const KernelBuffer> kernel;
  std::atomic<int> live_children{0};
  std::atomic<bool> shutting_down{false};
  std::atomic<bool> restarting{false};
  Mutex children_mutex_;
  std::unordered_set<void*> active_children_;

  bool IsStoppingOrRestarting() const {
    return shutting_down.load(std::memory_order_acquire) ||
           restarting.load(std::memory_order_acquire);
  }

  bool TryAcquireChildSlot() {
    if (IsStoppingOrRestarting()) return false;
    int current = live_children.load(std::memory_order_relaxed);
    while (current < kMaxLiveChildIsolates) {
      if (IsStoppingOrRestarting()) return false;
      if (live_children.compare_exchange_weak(
              current, current + 1, std::memory_order_acq_rel,
              std::memory_order_relaxed)) {
        if (IsStoppingOrRestarting()) {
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

  void BeginRestart() { restarting.store(true, std::memory_order_release); }

  void EndRestart() { restarting.store(false, std::memory_order_release); }

  void RegisterChildIsolate(void* isolate) {
    if (isolate == nullptr) return;
    Lock lock(children_mutex_);
    active_children_.insert(isolate);
  }

  void UnregisterChildIsolate(void* isolate) {
    if (isolate == nullptr) return;
    Lock lock(children_mutex_);
    active_children_.erase(isolate);
  }

  // Invokes |kill| for each registered active child while holding
  // |children_mutex_| so ShutdownChildIsolate cannot let the VM free a child
  // handle concurrently with |kill|.
  template <typename KillFn>
  void KillActiveChildren(KillFn&& kill) {
    Lock lock(children_mutex_);
    for (void* child : active_children_) {
      kill(child);
    }
  }
};
}  // namespace ctr
#endif
