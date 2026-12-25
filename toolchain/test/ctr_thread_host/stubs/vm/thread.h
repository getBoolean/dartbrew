// Endpoint only for the native thread adapter test. The target test
// exercises the real VM stack checks and scheduler.
#pragma once
#include <atomic>
#include <cstdlib>

namespace dart {
class Thread {
 public:
  static constexpr int kVMInterrupt = 1;
  void ScheduleInterrupts(int bits) {
    if (bits != kVMInterrupt) std::abort();
    ++interrupts;
  }
  std::atomic<int> interrupts{0};
};
void RegisterCtrMutator(Thread* thread);
void UnregisterCtrMutator(Thread* thread);
}  // namespace dart
