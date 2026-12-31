#include "kernel_slice.h"

namespace ctr {
namespace {

constexpr intptr_t kMinKernelSize = 70;
constexpr uint32_t kKernelMagic = 0x90ABCDEFu;

uint32_t ReadBigEndianU32(const uint8_t* data) {
  return (static_cast<uint32_t>(data[0]) << 24) |
         (static_cast<uint32_t>(data[1]) << 16) |
         (static_cast<uint32_t>(data[2]) << 8) |
         static_cast<uint32_t>(data[3]);
}

}  // namespace

bool SplitConcatenatedKernel(const uint8_t* bytes,
                             intptr_t size,
                             KernelSlices* out) {
  if (bytes == nullptr || out == nullptr || size < kMinKernelSize) {
    return false;
  }
  *out = {};

  intptr_t cursor = size;
  intptr_t first_size = 0;
  int subprogram_count = 0;

  while (cursor > 0) {
    if (cursor < 4) {
      return false;
    }
    const uint32_t sub_size = ReadBigEndianU32(bytes + cursor - 4);
    if (sub_size < static_cast<uint32_t>(kMinKernelSize) ||
        static_cast<uint64_t>(sub_size) > static_cast<uint64_t>(cursor)) {
      return false;
    }
    const intptr_t start = cursor - static_cast<intptr_t>(sub_size);
    if (ReadBigEndianU32(bytes + start) != kKernelMagic) {
      return false;
    }
    first_size = static_cast<intptr_t>(sub_size);
    cursor = start;
    ++subprogram_count;
  }

  if (subprogram_count < 1 || cursor != 0 || first_size < kMinKernelSize) {
    return false;
  }

  out->subprogram_count = subprogram_count;
  out->platform = bytes;
  out->platform_size = first_size;
  if (subprogram_count >= 2) {
    out->embedded_app = bytes + first_size;
    out->embedded_app_size = size - first_size;
  }
  return true;
}

}  // namespace ctr
