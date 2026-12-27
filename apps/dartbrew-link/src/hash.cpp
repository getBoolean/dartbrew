#include <cstdio>
#include <limits>
#include <memory>
#include <new>

#include "fs_path.h"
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
  hex.reserve(64);
  for (unsigned char c : digest) {
    constexpr char digits[] = "0123456789abcdef";
    hex += digits[c >> 4];
    hex += digits[c & 15];
  }
  return hex;
}

static bool hashFileBytes(Sha256Stream& stream, const std::string& path,
                          uint64_t limit, bool exact) {
  if (exact && limit == 0) return true;
  struct stat st {};
  std::unique_ptr<FILE, decltype(&fclose)> file(
      openRegularFile(path, /*writable=*/false, st), fclose);
  if (!file) return false;
  static char ioBuf[65536];
  static unsigned char data[65536];
  setvbuf(file.get(), ioBuf, _IOFBF, sizeof ioBuf);
  uint64_t remaining = limit;
  while (remaining > 0) {
    if (!running()) return false;
    const size_t want =
        remaining < sizeof data ? static_cast<size_t>(remaining) : sizeof data;
    const size_t n = fread(data, 1, want, file.get());
    if (n == 0) break;
    if (!stream.update(data, n)) return false;
    remaining -= n;
  }
  if (ferror(file.get())) return false;
  return !exact || remaining == 0;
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

Sha256Stream::~Sha256Stream() { release(); }

void Sha256Stream::release() {
  active_ = false;
  if (!context_) return;
#ifdef __3DS__
  auto* ctx = static_cast<mbedtls_sha256_context*>(context_);
  mbedtls_sha256_free(ctx);
  delete ctx;
#else
  EVP_MD_CTX_free(context_);
#endif
  context_ = nullptr;
}

bool Sha256Stream::reset() {
  release();
#ifdef __3DS__
  auto* ctx = new (std::nothrow) mbedtls_sha256_context;
  if (!ctx) return false;
  mbedtls_sha256_init(ctx);
  context_ = ctx;
  if (mbedtls_sha256_starts_ret(ctx, 0)) {
    release();
    return false;
  }
#else
  context_ = EVP_MD_CTX_new();
  if (!context_ || !EVP_DigestInit_ex(context_, EVP_sha256(), nullptr)) {
    release();
    return false;
  }
#endif
  active_ = true;
  return true;
}

bool Sha256Stream::update(const void* data, size_t size) {
  if (!active_ || !context_) return false;
  if (size == 0) return true;
  if (!data) {
    release();
    return false;
  }
#ifdef __3DS__
  auto* ctx = static_cast<mbedtls_sha256_context*>(context_);
  if (mbedtls_sha256_update_ret(
          ctx, reinterpret_cast<const unsigned char*>(data), size)) {
    release();
    return false;
  }
#else
  if (!EVP_DigestUpdate(context_, data, size)) {
    release();
    return false;
  }
#endif
  return true;
}

bool Sha256Stream::seedFromFile(const std::string& path, uint64_t bytes) {
  if (!active_) return false;
  if (!hashFileBytes(*this, path, bytes, /*exact=*/true)) {
    release();
    return false;
  }
  return true;
}

std::string Sha256Stream::finish() {
  if (!active_ || !context_) return {};
  unsigned char digest[32];
  bool ok = true;
#ifdef __3DS__
  auto* ctx = static_cast<mbedtls_sha256_context*>(context_);
  ok = (mbedtls_sha256_finish_ret(ctx, digest) == 0);
#else
  ok = (EVP_DigestFinal_ex(context_, digest, nullptr) == 1);
#endif
  release();
  return ok ? hexDigest(digest) : std::string();
}

std::string sha256(const std::string& path) {
  Sha256Stream stream;
  if (!stream.reset()) return {};
  if (!hashFileBytes(stream, path, std::numeric_limits<uint64_t>::max(),
                     /*exact=*/false)) {
    return {};
  }
  return stream.finish();
}
