#include <cstdio>
#include <memory>

#include "link.h"
#ifdef __3DS__
#include <mbedtls/md.h>
#include <mbedtls/sha256.h>
#else
// The toolchain image ships the OpenSSL 3 runtime without development headers.
extern "C" {
void* EVP_MD_CTX_new();
void EVP_MD_CTX_free(void*);
const void* EVP_sha256();
unsigned char* HMAC(const void*, const void*, int, const unsigned char*, size_t,
                    unsigned char*, unsigned*);
int EVP_DigestInit_ex(void*, const void*, void*);
int EVP_DigestUpdate(void*, const void*, size_t);
int EVP_DigestFinal_ex(void*, unsigned char*, unsigned*);
}
#endif

static std::string hexDigest(const unsigned char (&digest)[32]) {
  std::string hex;
  for (unsigned char c : digest) {
    constexpr char digits[] = "0123456789abcdef";
    hex += digits[c >> 4];
    hex += digits[c & 15];
  }
  return hex;
}

std::string mac(const std::string& key, const std::string& message) {
  unsigned char digest[32];
  auto data = reinterpret_cast<const unsigned char*>(message.data());
#ifdef __3DS__
  auto md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  if (!md ||
      mbedtls_md_hmac(md, reinterpret_cast<const unsigned char*>(key.data()),
                      key.size(), data, message.size(), digest))
    return {};
#else
  if (!HMAC(EVP_sha256(), key.data(), key.size(), data, message.size(), digest,
            nullptr))
    return {};
#endif
  return hexDigest(digest);
}

std::string sha256Bytes(const void* data, size_t size) {
  unsigned char digest[32];
#ifdef __3DS__
  if (mbedtls_sha256_ret(reinterpret_cast<const unsigned char*>(data), size,
                         digest, 0))
    return {};
#else
  std::unique_ptr<void, decltype(&EVP_MD_CTX_free)> ctx(EVP_MD_CTX_new(),
                                                        EVP_MD_CTX_free);
  if (!ctx || !EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) ||
      (size && !EVP_DigestUpdate(ctx.get(), data, size)) ||
      !EVP_DigestFinal_ex(ctx.get(), digest, nullptr))
    return {};
#endif
  return hexDigest(digest);
}

std::string sha256(const std::string& path) {
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path.c_str(), "rb"),
                                                fclose);
  if (!file) return {};
  unsigned char digest[32];
  static unsigned char data[32768];
#ifdef __3DS__
  mbedtls_sha256_context state;
  mbedtls_sha256_init(&state);
  std::unique_ptr<mbedtls_sha256_context, decltype(&mbedtls_sha256_free)> guard(
      &state, mbedtls_sha256_free);
  if (mbedtls_sha256_starts_ret(&state, 0)) return {};
#else
  std::unique_ptr<void, decltype(&EVP_MD_CTX_free)> ctx(EVP_MD_CTX_new(),
                                                        EVP_MD_CTX_free);
  if (!ctx || !EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr)) return {};
#endif
  while (size_t n = fread(data, 1, sizeof data, file.get())) {
    if (!running()) return {};
#ifdef __3DS__
    if (mbedtls_sha256_update_ret(&state, data, n)) return {};
#else
    if (!EVP_DigestUpdate(ctx.get(), data, n)) return {};
#endif
  }
  if (ferror(file.get())) return {};
#ifdef __3DS__
  if (mbedtls_sha256_finish_ret(&state, digest)) return {};
#else
  if (!EVP_DigestFinal_ex(ctx.get(), digest, nullptr)) return {};
#endif
  return hexDigest(digest);
}
