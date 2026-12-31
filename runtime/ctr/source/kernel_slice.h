#ifndef CTR_KERNEL_SLICE_H_
#define CTR_KERNEL_SLICE_H_
#include <cstdint>

namespace ctr {

struct KernelSlices {
  int subprogram_count = 0;
  const uint8_t* platform = nullptr;
  intptr_t platform_size = 0;
  const uint8_t* embedded_app = nullptr;
  intptr_t embedded_app_size = 0;
};

// Parses a single or concatenated Dart kernel binary by walking big-endian
// uint32_t subprogram sizes backwards from EOF (matching
// runtime/vm/kernel_binary.cc). Returns false if the buffer is too small,
// contains invalid magic, has non-positive or overflowing sizes, or does not
// partition cleanly to offset 0.
bool SplitConcatenatedKernel(const uint8_t* bytes,
                             intptr_t size,
                             KernelSlices* out);

}  // namespace ctr

#endif  // CTR_KERNEL_SLICE_H_
