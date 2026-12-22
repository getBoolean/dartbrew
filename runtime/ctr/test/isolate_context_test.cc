#include "isolate_context.h"
#include <atomic>
#include <cassert>
#include <thread>
#include <vector>

namespace {
void SingleThreadedCapAndShutdown() {
  ctr::IsolateGroupContext ctx;
  for (int i = 0; i < ctr::IsolateGroupContext::kMaxLiveChildIsolates; ++i) {
    assert(ctx.TryAcquireChildSlot());
  }
  assert(ctx.live_children.load() ==
         ctr::IsolateGroupContext::kMaxLiveChildIsolates);
  assert(!ctx.TryAcquireChildSlot());

  ctx.ReleaseChildSlot();
  assert(ctx.TryAcquireChildSlot());
  assert(!ctx.TryAcquireChildSlot());

  for (int i = 0; i < ctr::IsolateGroupContext::kMaxLiveChildIsolates; ++i) {
    ctx.ReleaseChildSlot();
  }
  assert(ctx.live_children.load() == 0);

  ctx.BeginShutdown();
  assert(!ctx.TryAcquireChildSlot());
  assert(ctx.live_children.load() == 0);
}

void ConcurrentAcquireReleaseNeverExceedsCap() {
  ctr::IsolateGroupContext ctx;
  std::atomic<int> peak{0};
  std::atomic<bool> start{false};
  constexpr int kThreads = 8;
  constexpr int kIterations = 500;
  std::vector<std::thread> workers;
  workers.reserve(kThreads);
  for (int t = 0; t < kThreads; ++t) {
    workers.emplace_back([&]() {
      while (!start.load(std::memory_order_acquire)) {
      }
      for (int i = 0; i < kIterations; ++i) {
        if (ctx.TryAcquireChildSlot()) {
          int live = ctx.live_children.load(std::memory_order_acquire);
          int seen = peak.load(std::memory_order_relaxed);
          while (live > seen && !peak.compare_exchange_weak(seen, live)) {
          }
          assert(live > 0 &&
                 live <= ctr::IsolateGroupContext::kMaxLiveChildIsolates);
          ctx.ReleaseChildSlot();
        }
      }
    });
  }
  start.store(true, std::memory_order_release);
  for (auto& worker : workers) worker.join();
  assert(ctx.live_children.load() == 0);
  assert(peak.load() > 0 &&
         peak.load() <= ctr::IsolateGroupContext::kMaxLiveChildIsolates);
}

void ConcurrentShutdownLeavesZeroChildren() {
  ctr::IsolateGroupContext ctx;
  std::atomic<bool> start{false};
  std::vector<std::thread> workers;
  for (int t = 0; t < 6; ++t) {
    workers.emplace_back([&]() {
      while (!start.load(std::memory_order_acquire)) {
      }
      for (int i = 0; i < 400; ++i) {
        if (ctx.TryAcquireChildSlot()) {
          ctx.ReleaseChildSlot();
        }
      }
    });
  }
  start.store(true, std::memory_order_release);
  ctx.BeginShutdown();
  for (auto& worker : workers) worker.join();
  assert(ctx.live_children.load() == 0);
  assert(!ctx.TryAcquireChildSlot());
}
}  // namespace

int main() {
  SingleThreadedCapAndShutdown();
  ConcurrentAcquireReleaseNeverExceedsCap();
  ConcurrentShutdownLeavesZeroChildren();
}
