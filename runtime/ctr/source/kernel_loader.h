#ifndef CTR_KERNEL_LOADER_H_
#define CTR_KERNEL_LOADER_H_
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>

namespace ctr {

constexpr intptr_t kMaxExternalKernelBytes = 16 * 1024 * 1024;
constexpr char kExternalKernelInboxDir[] = "sdmc:/3ds/dartbrew-link/files";

struct ExternalKernelResult {
  std::unique_ptr<uint8_t[]> bytes;
  intptr_t size = 0;
  std::string error;
};

// Computes lowercase 64-hex FIPS 180-4 SHA-256 without external libraries.
std::string Sha256Hex(const uint8_t* data, size_t size);

// Returns true iff [sha256_hex] is exactly 64 lowercase ASCII hex characters.
bool IsValidKernelDigest(std::string_view sha256_hex);

// Returns true iff [data] begins with the big-endian Dart kernel magic bytes.
bool IsKernelMagic(const uint8_t* data, size_t size);

// Loads `<inbox_dir>/<expected_sha256>.dill` safely, enforcing size bounds,
// kernel magic, host non-symlink regular-file checks, and constant-time SHA-256
// verification.
bool LoadVerifiedExternalKernel(const std::string& inbox_dir,
                                std::string_view expected_sha256,
                                ExternalKernelResult* out);

}  // namespace ctr

#endif  // CTR_KERNEL_LOADER_H_
