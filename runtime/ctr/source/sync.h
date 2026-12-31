#ifndef CTR_SYNC_H_
#define CTR_SYNC_H_

#include <cstdint>
#if defined(__3DS__)
#include <3ds.h>
#include <climits>
#else
#include <chrono>
#include <condition_variable>
#include <mutex>
#endif

namespace ctr {
class Mutex {
 public:
#if defined(__3DS__)
  Mutex() { LightLock_Init(&native); }
  void lock() { LightLock_Lock(&native); }
  void unlock() { LightLock_Unlock(&native); }
  LightLock native;
#else
  void lock() { native.lock(); }
  void unlock() { native.unlock(); }
  std::mutex native;
#endif
};
class Lock {
 public:
  explicit Lock(Mutex& mutex) : mutex_(mutex) { mutex_.lock(); }
  ~Lock() { mutex_.unlock(); }

 private:
  Mutex& mutex_;
};
class Condition {
 public:
#if defined(__3DS__)
  Condition() { LightLock_Init(&queue_lock_); }
  void Signal() {
    LightLock_Lock(&queue_lock_);
    Waiter* waiter = head_;
    head_ = nullptr;
    tail_ = nullptr;
    while (waiter != nullptr) {
      Waiter* next = waiter->next;
      waiter->next = nullptr;
      waiter->prev = nullptr;
      waiter->queued = false;
      __atomic_store_n(&waiter->state, 1, __ATOMIC_RELEASE);
      syncArbitrateAddress(&waiter->state, ARBITRATION_SIGNAL, 1);
      waiter = next;
    }
    LightLock_Unlock(&queue_lock_);
  }
  void Wait(Mutex& mutex, int64_t ms = -1) {
    Waiter waiter;
    waiter.queued = true;
    LightLock_Lock(&queue_lock_);
    waiter.prev = tail_;
    waiter.next = nullptr;
    if (tail_ != nullptr) {
      tail_->next = &waiter;
    } else {
      head_ = &waiter;
    }
    tail_ = &waiter;
    LightLock_Unlock(&queue_lock_);

    LightLock_Unlock(&mutex.native);
    if (ms < 0) {
      while (__atomic_load_n(&waiter.state, __ATOMIC_ACQUIRE) == 0) {
        syncArbitrateAddress(&waiter.state, ARBITRATION_WAIT_IF_LESS_THAN, 1);
      }
    } else {
      const int64_t ns =
          ms <= 0 ? 0
                  : (ms > INT64_MAX / 1000000 ? INT64_MAX : ms * 1000000);
      if (__atomic_load_n(&waiter.state, __ATOMIC_ACQUIRE) == 0) {
        syncArbitrateAddressWithTimeout(&waiter.state,
                                        ARBITRATION_WAIT_IF_LESS_THAN_TIMEOUT,
                                        1, ns);
      }
    }

    LightLock_Lock(&queue_lock_);
    if (waiter.queued) {
      if (waiter.prev != nullptr) {
        waiter.prev->next = waiter.next;
      } else {
        head_ = waiter.next;
      }
      if (waiter.next != nullptr) {
        waiter.next->prev = waiter.prev;
      } else {
        tail_ = waiter.prev;
      }
      waiter.queued = false;
    }
    LightLock_Unlock(&queue_lock_);

    LightLock_Lock(&mutex.native);
  }

 private:
  struct Waiter {
    s32 state = 0;
    Waiter* next = nullptr;
    Waiter* prev = nullptr;
    bool queued = false;
  };
  LightLock queue_lock_;
  Waiter* head_ = nullptr;
  Waiter* tail_ = nullptr;
#else
  void Signal() { native_.notify_all(); }
  void Wait(Mutex& mutex, int64_t ms = -1) {
    std::unique_lock<std::mutex> lock(mutex.native, std::adopt_lock);
    if (ms < 0)
      native_.wait(lock);
    else
      native_.wait_for(lock, std::chrono::milliseconds(ms));
    lock.release();
  }

 private:
  std::condition_variable native_;
#endif
};
}  // namespace ctr
#endif
