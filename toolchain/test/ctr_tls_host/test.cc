// Host tests for CTR POSIX TLS keys (generation-tagged __syscall_tls_* core)
// and POSIX getentropy bounds/error behavior compiled from os_thread_ctr.cc
// and os_ctr.cc.
#include <3ds.h>
#include <atomic>
#include <cassert>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

#include "ctr/runtime_hooks.h"
#include "platform/assert.h"
#include "vm/os_thread.h"

namespace dart {
void Assert::Fail(const char*, ...) const { abort(); }
}  // namespace dart

// Required externs from ctr_thread_host/ctr_sync_host stubs.
extern "C" {
u32 __ctru_heap = 0;
u32 __stacksize__ = 512 * 1024;
const u32 __tdata_align = 8;
}

static std::atomic<int> g_destructor_calls{0};
static std::atomic<int> g_reentrant_calls{0};
static uint32_t g_reentrant_key = 0;

static void CountingDestructor(void* value) {
  auto* flag = static_cast<std::atomic<int>*>(value);
  flag->fetch_add(1, std::memory_order_relaxed);
  g_destructor_calls.fetch_add(1, std::memory_order_relaxed);
}

// Re-sets its own key up to 6 times to prove destructor loop is bounded
// (PTHREAD_DESTRUCTOR_ITERATIONS == 4) and never deadlocks the global lock.
static void ReentrantDestructor(void* value) {
  auto* counter = static_cast<int*>(value);
  (*counter)++;
  g_reentrant_calls.fetch_add(1, std::memory_order_relaxed);
  // Accessing TLS from inside a destructor must not deadlock.
  assert(DartCtrTlsGet(g_reentrant_key) == nullptr);
  if (*counter < 6) {
    assert(DartCtrTlsSet(g_reentrant_key, value) == 0);
  }
}

static void TestMultiThreadIsolationAndCleanup() {
  uint32_t key = 0;
  assert(DartCtrTlsCreate(&key, CountingDestructor) == 0);
  assert(DartCtrTlsGet(key) == nullptr);

  constexpr int kThreads = 8;
  std::atomic<int> flags[kThreads];
  for (auto& f : flags) f.store(0);
  g_destructor_calls.store(0);

  std::vector<std::thread> workers;
  for (int i = 0; i < kThreads; i++) {
    workers.emplace_back([&, i] {
      assert(DartCtrTlsGet(key) == nullptr);
      assert(DartCtrTlsSet(key, &flags[i]) == 0);
      assert(DartCtrTlsGet(key) == &flags[i]);
      DartCtrCleanupThreadTls();
      assert(DartCtrTlsGet(key) == nullptr);
    });
  }
  for (auto& w : workers) w.join();

  assert(g_destructor_calls.load() == kThreads);
  for (int i = 0; i < kThreads; i++) {
    assert(flags[i].load() == 1);
  }
  assert(DartCtrTlsDelete(key) == 0);
}

static void TestKeyDeleteReuseAbaProtection() {
  uint32_t key1 = 0;
  assert(DartCtrTlsCreate(&key1, nullptr) == 0);
  int old_value = 123;
  assert(DartCtrTlsSet(key1, &old_value) == 0);
  assert(DartCtrTlsGet(key1) == &old_value);

  // Delete key1 and allocate key2 which reuses the same slot index.
  assert(DartCtrTlsDelete(key1) == 0);
  assert(DartCtrTlsGet(key1) == nullptr);
  assert(DartCtrTlsSet(key1, &old_value) == EINVAL);

  uint32_t key2 = 0;
  assert(DartCtrTlsCreate(&key2, CountingDestructor) == 0);
  // Prove the freed slot index was actually reused so generation gating is exercised.
  assert(key2 == key1);
  assert(DartCtrTlsGet(key2) == nullptr);

  // Cleanup must NOT invoke CountingDestructor on stale old_value.
  int before = g_destructor_calls.load();
  DartCtrCleanupThreadTls();
  assert(g_destructor_calls.load() == before);

  assert(DartCtrTlsDelete(key2) == 0);
}

static void TestReentrantDestructorBoundedAndLockFree() {
  g_reentrant_calls.store(0);
  assert(DartCtrTlsCreate(&g_reentrant_key, ReentrantDestructor) == 0);
  int count = 0;
  assert(DartCtrTlsSet(g_reentrant_key, &count) == 0);
  DartCtrCleanupThreadTls();
  // POSIX PTHREAD_DESTRUCTOR_ITERATIONS == 4 bounds the loop.
  assert(count == 4);
  assert(g_reentrant_calls.load() == 4);
  assert(DartCtrTlsDelete(g_reentrant_key) == 0);
}

static void TestKeyExhaustionAndValidation() {
  assert(DartCtrTlsCreate(nullptr, nullptr) == EINVAL);
  assert(DartCtrTlsDelete(9999) == EINVAL);
  assert(DartCtrTlsSet(9999, nullptr) == EINVAL);
  assert(DartCtrTlsGet(9999) == nullptr);

  std::vector<uint32_t> keys;
  uint32_t k = 0;
  while (DartCtrTlsCreate(&k, nullptr) == 0) {
    keys.push_back(k);
    assert(keys.size() <= 64);
  }
  assert(keys.size() == 32);
  assert(DartCtrTlsCreate(&k, nullptr) == EAGAIN);

  // Deleting one frees a slot.
  assert(DartCtrTlsDelete(keys.back()) == 0);
  keys.pop_back();
  assert(DartCtrTlsCreate(&k, nullptr) == 0);
  keys.push_back(k);

  for (uint32_t key : keys) {
    assert(DartCtrTlsDelete(key) == 0);
  }
}

static void TestGetEntropyPosixBoundsAndErrors() {
  int err = 0;
  // Zero length succeeds without touching buffer.
  assert(DartCtrGetEntropyPosix(nullptr, 0, &err) == 0);

  // Length > 256 must fail with EIO per POSIX getentropy contract.
  uint8_t large[257] = {};
  err = 0;
  assert(DartCtrGetEntropyPosix(large, sizeof(large), &err) == -1);
  assert(err == EIO);

  // Null buffer with non-zero length must fail with EFAULT.
  err = 0;
  assert(DartCtrGetEntropyPosix(nullptr, 16, &err) == -1);
  assert(err == EFAULT);

  // Valid request fills bytes from ps:ps mock.
  uint8_t buf[32] = {};
  err = 0;
  assert(DartCtrGetEntropyPosix(buf, sizeof(buf), &err) == 0);
  bool any_nonzero = false;
  for (uint8_t b : buf) {
    if (b != 0) any_nonzero = true;
  }
  assert(any_nonzero);

  // Underlying entropy failure propagates EIO and zeroes buffer.
  fixture_entropy_fill = static_cast<Result>(-1);
  memset(buf, 0xAA, sizeof(buf));
  err = 0;
  assert(DartCtrGetEntropyPosix(buf, sizeof(buf), &err) == -1);
  assert(err == EIO);
  for (uint8_t b : buf) {
    assert(b == 0);
  }
  fixture_entropy_fill = 0;
}

int main() {
  TestMultiThreadIsolationAndCleanup();
  TestKeyDeleteReuseAbaProtection();
  TestReentrantDestructorBoundedAndLockFree();
  TestKeyExhaustionAndValidation();
  TestGetEntropyPosixBoundsAndErrors();
  puts("CTR TLS & getentropy host tests passed");
  return 0;
}
