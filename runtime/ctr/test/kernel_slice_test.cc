#include "kernel_slice.h"
#include <cassert>
#include <cstdint>
#include <cstring>
#include <vector>

namespace {
std::vector<uint8_t> MakeSubprogram(size_t size,
                                    uint8_t fill,
                                    uint32_t magic = 0x90ABCDEFu,
                                    uint32_t footer = 0) {
  std::vector<uint8_t> bytes(size, fill);
  if (size >= 4) {
    bytes[0] = static_cast<uint8_t>((magic >> 24) & 0xFFu);
    bytes[1] = static_cast<uint8_t>((magic >> 16) & 0xFFu);
    bytes[2] = static_cast<uint8_t>((magic >> 8) & 0xFFu);
    bytes[3] = static_cast<uint8_t>(magic & 0xFFu);
  }
  const uint32_t written_footer =
      footer != 0 ? footer : static_cast<uint32_t>(size);
  if (size >= 4) {
    bytes[size - 4] = static_cast<uint8_t>((written_footer >> 24) & 0xFFu);
    bytes[size - 3] = static_cast<uint8_t>((written_footer >> 16) & 0xFFu);
    bytes[size - 2] = static_cast<uint8_t>((written_footer >> 8) & 0xFFu);
    bytes[size - 1] = static_cast<uint8_t>(written_footer & 0xFFu);
  }
  return bytes;
}

void SingleSubprogram() {
  const auto sub = MakeSubprogram(70, 0x11);
  ctr::KernelSlices slices;
  assert(ctr::SplitConcatenatedKernel(sub.data(),
                                      static_cast<intptr_t>(sub.size()),
                                      &slices));
  assert(slices.subprogram_count == 1);
  assert(slices.platform == sub.data());
  assert(slices.platform_size == 70);
  assert(slices.embedded_app == nullptr);
  assert(slices.embedded_app_size == 0);
}

void TwoSubprograms() {
  const auto platform = MakeSubprogram(96, 0x22);
  const auto app = MakeSubprogram(80, 0x33);
  std::vector<uint8_t> combined;
  combined.insert(combined.end(), platform.begin(), platform.end());
  combined.insert(combined.end(), app.begin(), app.end());

  ctr::KernelSlices slices;
  assert(ctr::SplitConcatenatedKernel(combined.data(),
                                      static_cast<intptr_t>(combined.size()),
                                      &slices));
  assert(slices.subprogram_count == 2);
  assert(slices.platform == combined.data());
  assert(slices.platform_size == 96);
  assert(slices.embedded_app == combined.data() + 96);
  assert(slices.embedded_app_size == 80);
  assert(std::memcmp(slices.platform, platform.data(), platform.size()) == 0);
  assert(std::memcmp(slices.embedded_app, app.data(), app.size()) == 0);
}

void ThreeSubprograms() {
  const auto platform = MakeSubprogram(74, 0x41);
  const auto app_a = MakeSubprogram(82, 0x42);
  const auto app_b = MakeSubprogram(90, 0x43);
  std::vector<uint8_t> combined;
  combined.insert(combined.end(), platform.begin(), platform.end());
  combined.insert(combined.end(), app_a.begin(), app_a.end());
  combined.insert(combined.end(), app_b.begin(), app_b.end());

  ctr::KernelSlices slices;
  assert(ctr::SplitConcatenatedKernel(combined.data(),
                                      static_cast<intptr_t>(combined.size()),
                                      &slices));
  assert(slices.subprogram_count == 3);
  assert(slices.platform == combined.data());
  assert(slices.platform_size == 74);
  assert(slices.embedded_app == combined.data() + 74);
  assert(slices.embedded_app_size == 82 + 90);
}

void RejectsInvalidInputs() {
  ctr::KernelSlices slices;
  const auto valid = MakeSubprogram(70, 0x55);

  // Null pointers and too-short buffers.
  assert(!ctr::SplitConcatenatedKernel(nullptr, 70, &slices));
  assert(!ctr::SplitConcatenatedKernel(valid.data(), 70, nullptr));
  assert(!ctr::SplitConcatenatedKernel(valid.data(), 69, &slices));
  assert(!ctr::SplitConcatenatedKernel(valid.data(), 0, &slices));
  assert(!ctr::SplitConcatenatedKernel(valid.data(), -1, &slices));

  // Bad magic in single subprogram.
  const auto bad_magic = MakeSubprogram(70, 0x55, 0xDEADBEEFu);
  assert(!ctr::SplitConcatenatedKernel(bad_magic.data(), 70, &slices));

  // Bad magic in second subprogram.
  const auto bad_second = MakeSubprogram(70, 0x66, 0x12345678u);
  std::vector<uint8_t> two_bad;
  two_bad.insert(two_bad.end(), valid.begin(), valid.end());
  two_bad.insert(two_bad.end(), bad_second.begin(), bad_second.end());
  assert(!ctr::SplitConcatenatedKernel(
      two_bad.data(), static_cast<intptr_t>(two_bad.size()), &slices));

  // Footer size 0.
  auto zero_footer = valid;
  zero_footer[66] = zero_footer[67] = zero_footer[68] = zero_footer[69] = 0;
  assert(!ctr::SplitConcatenatedKernel(zero_footer.data(), 70, &slices));

  // Footer larger than buffer / UINT32_MAX overflow check.
  const auto too_big = MakeSubprogram(70, 0x55, 0x90ABCDEFu, 71);
  assert(!ctr::SplitConcatenatedKernel(too_big.data(), 70, &slices));
  const auto max_footer = MakeSubprogram(70, 0x55, 0x90ABCDEFu, 0xFFFFFFFFu);
  assert(!ctr::SplitConcatenatedKernel(max_footer.data(), 70, &slices));

  // Subprogram smaller than minimum header/footer.
  const auto tiny_sub = MakeSubprogram(10, 0x77);
  std::vector<uint8_t> with_tiny;
  with_tiny.insert(with_tiny.end(), valid.begin(), valid.end());
  with_tiny.insert(with_tiny.end(), tiny_sub.begin(), tiny_sub.end());
  assert(!ctr::SplitConcatenatedKernel(
      with_tiny.data(), static_cast<intptr_t>(with_tiny.size()), &slices));

  // Extra unconsumed prefix bytes (sum != size).
  std::vector<uint8_t> prefix_garbage(10, 0xAA);
  prefix_garbage.insert(prefix_garbage.end(), valid.begin(), valid.end());
  assert(!ctr::SplitConcatenatedKernel(
      prefix_garbage.data(), static_cast<intptr_t>(prefix_garbage.size()),
      &slices));
}
}  // namespace

int main() {
  SingleSubprogram();
  TwoSubprograms();
  ThreeSubprograms();
  RejectsInvalidInputs();
}
