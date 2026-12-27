#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "kernel_loader.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <array>
#include <cstdio>
#include <cstring>
#include <new>

namespace ctr {
namespace {

constexpr uint32_t kSha256Constants[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu,
    0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u,
    0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u,
    0xc19bf174u, 0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
    0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau, 0x983e5152u,
    0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
    0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu,
    0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u,
    0xd6990624u, 0xf40e3585u, 0x106aa070u, 0x19a4c116u, 0x1e376c08u,
    0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu,
    0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
};

constexpr uint32_t RotateRight(uint32_t value, unsigned bits) {
  return (value >> bits) | (value << (32u - bits));
}

void CompressBlock(std::array<uint32_t, 8>& state, const uint8_t block[64]) {
  uint32_t w[64];
  for (size_t i = 0; i < 16; ++i) {
    const size_t at = i * 4;
    w[i] = (static_cast<uint32_t>(block[at]) << 24) |
           (static_cast<uint32_t>(block[at + 1]) << 16) |
           (static_cast<uint32_t>(block[at + 2]) << 8) |
           static_cast<uint32_t>(block[at + 3]);
  }
  for (size_t i = 16; i < 64; ++i) {
    const uint32_t s0 =
        RotateRight(w[i - 15], 7) ^ RotateRight(w[i - 15], 18) ^
        (w[i - 15] >> 3);
    const uint32_t s1 =
        RotateRight(w[i - 2], 17) ^ RotateRight(w[i - 2], 19) ^
        (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }

  uint32_t a = state[0], b = state[1], c = state[2], d = state[3];
  uint32_t e = state[4], f = state[5], g = state[6], h = state[7];
  for (size_t i = 0; i < 64; ++i) {
    const uint32_t s1 =
        RotateRight(e, 6) ^ RotateRight(e, 11) ^ RotateRight(e, 25);
    const uint32_t ch = (e & f) ^ ((~e) & g);
    const uint32_t temp1 = h + s1 + ch + kSha256Constants[i] + w[i];
    const uint32_t s0 =
        RotateRight(a, 2) ^ RotateRight(a, 13) ^ RotateRight(a, 22);
    const uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    const uint32_t temp2 = s0 + maj;
    h = g;
    g = f;
    f = e;
    e = d + temp1;
    d = c;
    c = b;
    b = a;
    a = temp1 + temp2;
  }
  state[0] += a;
  state[1] += b;
  state[2] += c;
  state[3] += d;
  state[4] += e;
  state[5] += f;
  state[6] += g;
  state[7] += h;
}

bool EqualConstantTime(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  unsigned diff = 0;
  for (size_t i = 0; i < a.size(); ++i) {
    diff |= static_cast<unsigned char>(a[i]) ^ static_cast<unsigned char>(b[i]);
  }
  return diff == 0;
}

FILE* OpenKernelFile(const std::string& path, struct stat* st) {
#if defined(__3DS__)
  if (stat(path.c_str(), st) != 0 || !S_ISREG(st->st_mode)) return nullptr;
  return fopen(path.c_str(), "rb");
#else
  const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return nullptr;
  if (fstat(fd, st) != 0 || !S_ISREG(st->st_mode)) {
    close(fd);
    return nullptr;
  }
  FILE* file = fdopen(fd, "rb");
  if (!file) close(fd);
  return file;
#endif
}

struct FileCloser {
  void operator()(FILE* file) const {
    if (file != nullptr) std::fclose(file);
  }
};

}  // namespace

std::string Sha256Hex(const uint8_t* data, size_t size) {
  if (data == nullptr) size = 0;
  std::array<uint32_t, 8> state = {
      0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
      0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u,
  };
  uint8_t tail[64] = {};
  size_t pos = 0;
  if (data != nullptr) {
    while (size - pos >= 64) {
      CompressBlock(state, data + pos);
      pos += 64;
    }
    const size_t rem = size - pos;
    if (rem > 0) std::memcpy(tail, data + pos, rem);
    tail[rem] = 0x80u;
    if (rem >= 56) {
      CompressBlock(state, tail);
      std::memset(tail, 0, sizeof(tail));
    }
  } else {
    tail[0] = 0x80u;
  }
  const uint64_t bit_len = static_cast<uint64_t>(size) * 8u;
  for (size_t i = 0; i < 8; ++i) {
    tail[56 + i] = static_cast<uint8_t>((bit_len >> (56 - i * 8)) & 0xffu);
  }
  CompressBlock(state, tail);

  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.resize(64);
  for (size_t i = 0; i < 8; ++i) {
    for (size_t j = 0; j < 4; ++j) {
      const uint8_t byte =
          static_cast<uint8_t>((state[i] >> (24 - j * 8)) & 0xffu);
      out[i * 8 + j * 2] = kHex[byte >> 4];
      out[i * 8 + j * 2 + 1] = kHex[byte & 0x0fu];
    }
  }
  return out;
}

bool IsValidKernelDigest(std::string_view sha256_hex) {
  if (sha256_hex.size() != 64) return false;
  for (char c : sha256_hex) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
  }
  return true;
}

bool IsKernelMagic(const uint8_t* data, size_t size) {
  return data != nullptr && size >= 4 && data[0] == 0x90 && data[1] == 0xAB &&
         data[2] == 0xCD && data[3] == 0xEF;
}

bool LoadVerifiedExternalKernel(const std::string& inbox_dir,
                                std::string_view expected_sha256,
                                ExternalKernelResult* out) {
  *out = {};
  if (!IsValidKernelDigest(expected_sha256)) {
    out->error = "Invalid external kernel SHA-256 digest";
    return false;
  }
  const std::string path =
      inbox_dir + "/" + std::string(expected_sha256) + ".dill";
  struct stat st {};
  std::unique_ptr<FILE, FileCloser> file(OpenKernelFile(path, &st));
  if (!file) {
    out->error = "Cannot open external kernel file";
    return false;
  }
  if (st.st_size < 4 ||
      static_cast<int64_t>(st.st_size) > kMaxExternalKernelBytes) {
    out->error = "External kernel size is out of allowed bounds";
    return false;
  }
  const intptr_t size = static_cast<intptr_t>(st.st_size);
  std::unique_ptr<uint8_t[]> buf(new (std::nothrow) uint8_t[size]);
  if (!buf) {
    out->error = "Out of memory loading external kernel";
    return false;
  }
  if (std::fread(buf.get(), 1, static_cast<size_t>(size), file.get()) !=
          static_cast<size_t>(size) ||
      std::fgetc(file.get()) != EOF || std::ferror(file.get()) != 0) {
    out->error = "Failed reading external kernel";
    return false;
  }
  if (!IsKernelMagic(buf.get(), static_cast<size_t>(size))) {
    out->error = "Invalid external kernel magic";
    return false;
  }
  const std::string actual =
      Sha256Hex(buf.get(), static_cast<size_t>(size));
  if (!EqualConstantTime(actual, expected_sha256)) {
    out->error = "External kernel SHA-256 mismatch";
    return false;
  }
  out->bytes = std::move(buf);
  out->size = size;
  return true;
}

}  // namespace ctr
