#include "link.h"
#include <algorithm>
#include <cstdio>
#if defined(__3DS__) || defined(CTR_LINK_POSIX_HOST)
#if defined(__3DS__)
#include <3ds.h>
#include <malloc.h>
#endif
#include <arpa/inet.h>
#include <cerrno>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#endif
namespace ctr {
#if defined(__3DS__)
static constexpr u32 kBufferSize = 0x100000;
bool SocketService::Start() {
  if (buffer_) return true;
  char text[64];
  buffer_ = static_cast<uint32_t*>(memalign(0x1000, kBufferSize));
  if (!buffer_) {
    snprintf(text, sizeof(text), "socket buffer allocation (%ld)", 0L);
    error_ = text;
    return false;
  }
  Result result = socInit(buffer_, kBufferSize);
  if (R_FAILED(result)) {
    free(buffer_);
    buffer_ = nullptr;
    snprintf(text, sizeof(text), "socInit (%ld)", static_cast<long>(result));
    error_ = text;
    return false;
  }
  return true;
}
void SocketService::Stop() {
  if (!buffer_) return;
  socExit();
  free(buffer_);
  buffer_ = nullptr;
}
#else
// Host builds have no soc:U; host checks attach their own Sink to Report or
// call Link::OpenConnectedFd under CTR_LINK_POSIX_HOST.
bool SocketService::Start() {
  error_ = "socket service unavailable on this platform";
  return false;
}
void SocketService::Stop() {}
#endif

#if defined(__3DS__) || defined(CTR_LINK_POSIX_HOST)
namespace {
constexpr int kSliceMs = 100;
constexpr int64_t kDeadlineMs = 10000;
#if defined(__3DS__)
constexpr int kSendFlags = 0;
#else
constexpr int kSendFlags = MSG_NOSIGNAL;
#endif

short ToPollEvents(short events) {
#if defined(__3DS__)
  return static_cast<short>(Link::ToSocPollEvents(events));
#else
  return events;
#endif
}

short FromPollEvents(short revents) {
#if defined(__3DS__)
  return static_cast<short>(Link::FromSocPollEvents(revents));
#else
  return revents;
#endif
}

bool IsLowerHex64(std::string_view text) {
  if (text.size() != 64) return false;
  for (char c : text) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
  }
  return true;
}

std::string HexSha256(const uint8_t digest[SHA256_DIGEST_LENGTH]) {
  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.resize(SHA256_DIGEST_LENGTH * 2);
  for (size_t i = 0; i < SHA256_DIGEST_LENGTH; ++i) {
    out[i * 2] = kHex[digest[i] >> 4];
    out[i * 2 + 1] = kHex[digest[i] & 0x0f];
  }
  return out;
}

int64_t MonotonicMs() {
  struct timespec ts {};
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return -1;
  return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

int RemainingPollMs(int64_t deadline_ms, int* fallback_slices) {
  if (deadline_ms >= 0) {
    const int64_t now_ms = MonotonicMs();
    if (now_ms >= 0) {
      const int64_t remaining = deadline_ms - now_ms;
      if (remaining <= 0) return 0;
      return static_cast<int>(std::min<int64_t>(remaining, kSliceMs));
    }
  }
  if (!fallback_slices || *fallback_slices <= 0) return 0;
  --(*fallback_slices);
  return kSliceMs;
}

bool SetNonBlocking(int fd) {
  const int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0) return false;
  return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

int BioCreate(BIO* bio) {
  BIO_set_init(bio, 1);
  return 1;
}

int BioDestroy(BIO* bio) {
  if (bio) BIO_set_data(bio, nullptr);
  return 1;
}

int BioRead(BIO* bio, char* buf, int len) {
  auto* state = static_cast<Link::BioState*>(BIO_get_data(bio));
  if (!state || state->fd < 0 || !buf || len <= 0) return -1;
  BIO_clear_retry_flags(bio);
  errno = 0;
  const ssize_t received = recv(state->fd, buf, static_cast<size_t>(len), 0);
  if (received >= 0) {
    state->last_read_errno = 0;
    return static_cast<int>(received);
  }
  state->last_read_errno = errno;
  if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
    BIO_set_retry_read(bio);
  }
  return -1;
}

int BioWrite(BIO* bio, const char* buf, int len) {
  auto* state = static_cast<Link::BioState*>(BIO_get_data(bio));
  if (!state || state->fd < 0 || !buf || len < 0) return -1;
  if (len == 0) return 0;
  BIO_clear_retry_flags(bio);
  errno = 0;
  const ssize_t sent = send(state->fd, buf, static_cast<size_t>(len), kSendFlags);
  if (sent >= 0) {
    state->last_write_errno = 0;
    return static_cast<int>(sent);
  }
  state->last_write_errno = errno;
  if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
    BIO_set_retry_write(bio);
  }
  return -1;
}

long BioCtrl(BIO* /*bio*/, int cmd, long /*num*/, void* /*ptr*/) {
  return cmd == BIO_CTRL_FLUSH ? 1 : 0;
}

bool VerifyPeerPin(SSL* ssl, std::string_view expected_sha256) {
  X509* cert = SSL_get_peer_certificate(ssl);
  if (!cert) return false;
  uint8_t* der = nullptr;
  const int der_len = i2d_X509(cert, &der);
  X509_free(cert);
  if (der_len <= 0 || !der) return false;
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256(der, static_cast<size_t>(der_len), digest);
  OPENSSL_free(der);
  const std::string actual = HexSha256(digest);
  return actual.size() == expected_sha256.size() &&
         CRYPTO_memcmp(actual.data(), expected_sha256.data(),
                       expected_sha256.size()) == 0;
}
}  // namespace

bool Link::ConfigureConnectedSocket(int fd, std::string_view expected_tls_sha256,
                                    std::string_view prefix, std::string* error) {
  auto fail_message = [&](const std::string& detail) {
    if (error) {
      *error = std::string(prefix) + detail;
    }
    Close();
    return false;
  };
  if (!SetNonBlocking(fd)) {
    const int code = errno;
    close(fd);
    return fail_message(std::string("fcntl O_NONBLOCK (") +
                        std::to_string(code) + ")");
  }
  Close();
  stopping_.store(false, std::memory_order_release);
  {
    Lock lock(ssl_mutex_);
    socket_.store(fd, std::memory_order_release);
    bio_state_.fd = fd;
    bio_state_.last_read_errno = 0;
    bio_state_.last_write_errno = 0;
    tls_enabled_ = false;
  }
  if (expected_tls_sha256.empty()) {
    return true;
  }

  BIO_METHOD* method = BIO_meth_new(BIO_TYPE_SOURCE_SINK, "ctr_link");
  if (!method) return fail_message("BIO_meth_new failed");
  BIO_meth_set_read(method, BioRead);
  BIO_meth_set_write(method, BioWrite);
  BIO_meth_set_ctrl(method, BioCtrl);
  BIO_meth_set_create(method, BioCreate);
  BIO_meth_set_destroy(method, BioDestroy);

  SSL_CTX* ctx = SSL_CTX_new(TLS_client_method());
  if (!ctx) {
    BIO_meth_free(method);
    return fail_message("SSL_CTX_new failed");
  }
  if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1) {
    SSL_CTX_free(ctx);
    BIO_meth_free(method);
    return fail_message("SSL_CTX_set_min_proto_version failed");
  }
  // The console RTC may be skewed; certificate identity is pinned by SHA-256.
  SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nullptr);
  SSL_CTX_set_mode(
      ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);

  SSL* ssl = SSL_new(ctx);
  if (!ssl) {
    SSL_CTX_free(ctx);
    BIO_meth_free(method);
    return fail_message("SSL_new failed");
  }
  BIO* bio = BIO_new(method);
  if (!bio) {
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    BIO_meth_free(method);
    return fail_message("BIO_new failed");
  }
  BIO_set_data(bio, &bio_state_);
  BIO_set_init(bio, 1);
  SSL_set_bio(ssl, bio, bio);

  {
    Lock lock(ssl_mutex_);
    bio_method_ = method;
    ssl_ctx_ = ctx;
    ssl_ = ssl;
    tls_enabled_ = true;
  }

  const int64_t now_ms = MonotonicMs();
  const int64_t deadline_ms = now_ms >= 0 ? now_ms + kDeadlineMs : -1;
  int fallback_slices = static_cast<int>(kDeadlineMs / kSliceMs);
  for (;;) {
    short events = 0;
    bool handshake_done = false;
    const char* handshake_error = nullptr;
    {
      Lock lock(ssl_mutex_);
      if (!ssl_) {
        handshake_error = "TLS handshake cancelled";
      } else {
        ERR_clear_error();
        const int rc = SSL_connect(static_cast<SSL*>(ssl_));
        if (rc == 1) {
          handshake_done = true;
        } else {
          const int err = SSL_get_error(static_cast<SSL*>(ssl_), rc);
          if (err == SSL_ERROR_WANT_READ) {
            events = POLLIN;
          } else if (err == SSL_ERROR_WANT_WRITE) {
            events = POLLOUT;
          } else {
            handshake_error = "TLS handshake failed";
          }
        }
      }
    }
    if (handshake_done) break;
    if (handshake_error) return fail_message(handshake_error);
    const int wait_ms = RemainingPollMs(deadline_ms, &fallback_slices);
    if (wait_ms <= 0) return fail_message("TLS handshake timed out");
    pollfd ready = {fd, ToPollEvents(events), 0};
    const int pr = poll(&ready, 1, wait_ms);
    if (pr < 0) {
      if (errno == EINTR) continue;
      return fail_message(std::string("TLS handshake poll (") +
                          std::to_string(errno) + ")");
    }
  }

  bool pin_ok = false;
  {
    Lock lock(ssl_mutex_);
    if (ssl_) {
      pin_ok = VerifyPeerPin(static_cast<SSL*>(ssl_), expected_tls_sha256);
    }
  }
  if (!pin_ok) {
    if (error) *error = "CTR host link TLS certificate fingerprint mismatch";
    Close();
    return false;
  }
  return true;
}

bool Link::Open(const SocketService& service, const uint8_t address[4], uint16_t port,
                std::string* error, std::string_view expected_tls_sha256) {
  char text[160];
  const int written = snprintf(text, sizeof(text), "CTR host link to %u.%u.%u.%u:%u failed: ",
                               address[0], address[1], address[2], address[3], port);
  auto fail = [&](const char* detail, long code) {
    if (error) {
      snprintf(text + written, sizeof(text) - written, "%s (%ld)", detail, code);
      *error = text;
    }
    Close();
    return false;
  };
  if (!expected_tls_sha256.empty() && !IsLowerHex64(expected_tls_sha256)) {
    if (error) {
      snprintf(text + written, sizeof(text) - written,
               "invalid TLS SHA-256 fingerprint");
      *error = text;
    }
    return false;
  }
  if (!service.ready()) {
    if (error) {
      // The same text as when the link started soc itself.
      snprintf(text + written, sizeof(text) - written, "%s", service.error().c_str());
      *error = text;
    }
    return false;
  }
  const int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return fail("socket", errno);
  sockaddr_in host = {};
  host.sin_family = AF_INET;
  host.sin_port = htons(port);
  memcpy(&host.sin_addr.s_addr, address, 4);
  if (connect(fd, reinterpret_cast<sockaddr*>(&host), sizeof(host)) < 0) {
    const int code = errno;
    close(fd);
    return fail(strerror(code), code);
  }
  return ConfigureConnectedSocket(fd, expected_tls_sha256, text, error);
}

#if defined(CTR_LINK_POSIX_HOST)
bool Link::OpenConnectedFd(int fd, std::string_view expected_tls_sha256,
                           std::string* error) {
  if (fd < 0) {
    if (error) *error = "CTR host link failed: invalid socket descriptor";
    return false;
  }
  if (!expected_tls_sha256.empty() && !IsLowerHex64(expected_tls_sha256)) {
    if (error) *error = "CTR host link failed: invalid TLS SHA-256 fingerprint";
    close(fd);
    return false;
  }
  return ConfigureConnectedSocket(fd, expected_tls_sha256,
                                  "CTR host link failed: ", error);
}
#endif

bool Link::Write(const char* data, size_t size) {
  if (!data && size > 0) return false;
  Lock write_lock(write_mutex_);
  const int64_t now_ms = MonotonicMs();
  const int64_t deadline_ms = now_ms >= 0 ? now_ms + kDeadlineMs : -1;
  int fallback_slices = static_cast<int>(kDeadlineMs / kSliceMs);
  while (size > 0) {
    int fd = -1;
    short events = 0;
    {
      Lock lock(ssl_mutex_);
      fd = socket_.load(std::memory_order_acquire);
      if (fd < 0) return false;
      if (!tls_enabled_) {
        errno = 0;
        const ssize_t sent = send(fd, data, size, kSendFlags);
        if (sent > 0) {
          data += sent;
          size -= static_cast<size_t>(sent);
          continue;
        }
        if (sent < 0 &&
            (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
          events = POLLOUT;
        } else {
          return false;
        }
      } else {
        if (!ssl_) return false;
        const int chunk =
            size > static_cast<size_t>(INT_MAX) ? INT_MAX : static_cast<int>(size);
        ERR_clear_error();
        const int n = SSL_write(static_cast<SSL*>(ssl_), data, chunk);
        if (n > 0) {
          data += n;
          size -= static_cast<size_t>(n);
          continue;
        }
        const int err = SSL_get_error(static_cast<SSL*>(ssl_), n);
        if (err == SSL_ERROR_WANT_READ) {
          events = POLLIN;
        } else if (err == SSL_ERROR_WANT_WRITE) {
          events = POLLOUT;
        } else {
          return false;
        }
      }
    }
    const int wait_ms = RemainingPollMs(deadline_ms, &fallback_slices);
    if (wait_ms <= 0) return false;
    pollfd ready = {fd, ToPollEvents(events), 0};
    const int pr = poll(&ready, 1, wait_ms);
    if (pr < 0 && errno != EINTR) return false;
  }
  return connected();
}

intptr_t Link::Read(uint8_t* buffer, intptr_t length) {
  if (!buffer || length <= 0) return 0;
  // soc's poll() may wait out its whole timeout before reporting a ready
  // socket (libctru#412), so readers wait in short slices and check for stop.
  while (!stopping_.load(std::memory_order_acquire)) {
    int fd = -1;
    short events = POLLIN;
    bool tls = false;
    {
      Lock lock(ssl_mutex_);
      fd = socket_.load(std::memory_order_acquire);
      if (fd < 0) return 0;
      tls = tls_enabled_;
      if (tls) {
        if (!ssl_) return 0;
        const int to_read =
            length > static_cast<intptr_t>(INT_MAX) ? INT_MAX : static_cast<int>(length);
        bio_state_.last_read_errno = 0;
        ERR_clear_error();
        const int n = SSL_read(static_cast<SSL*>(ssl_), buffer, to_read);
        if (n > 0) return n;
        const int err = SSL_get_error(static_cast<SSL*>(ssl_), n);
        if (err == SSL_ERROR_ZERO_RETURN) return 0;
        if (err == SSL_ERROR_SYSCALL && n == 0 &&
            bio_state_.last_read_errno == 0) {
          // Clean peer TCP FIN (e.g., Dart SecureSocket.close() write-side half-close).
          return 0;
        }
        if (err == SSL_ERROR_WANT_READ) {
          events = POLLIN;
        } else if (err == SSL_ERROR_WANT_WRITE) {
          events = POLLOUT;
        } else {
          const int bio_errno = bio_state_.last_read_errno;
          errno = (err == SSL_ERROR_SYSCALL && bio_errno != 0 &&
                   bio_errno != EAGAIN && bio_errno != EWOULDBLOCK &&
                   bio_errno != EINTR)
                      ? bio_errno
                      : EIO;
          return -1;
        }
      }
    }
    pollfd ready = {fd, ToPollEvents(events), 0};
    const int result = poll(&ready, 1, kSliceMs);
    if (result < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (result == 0 || tls) continue;
    if (stopping_.load(std::memory_order_acquire) ||
        (FromPollEvents(ready.revents) & POLLNVAL) != 0) {
      return 0;
    }
    const ssize_t received = recv(fd, buffer, static_cast<size_t>(length), 0);
    if (received >= 0) return received;
    if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return -1;
  }
  return 0;
}

void Link::Close() {
  stopping_.store(true, std::memory_order_release);
  Lock lock(ssl_mutex_);
  if (ssl_ != nullptr) {
    ERR_clear_error();
    SSL_shutdown(static_cast<SSL*>(ssl_));
    SSL_free(static_cast<SSL*>(ssl_));
    ssl_ = nullptr;
  }
  if (ssl_ctx_ != nullptr) {
    SSL_CTX_free(static_cast<SSL_CTX*>(ssl_ctx_));
    ssl_ctx_ = nullptr;
  }
  if (bio_method_ != nullptr) {
    BIO_meth_free(static_cast<BIO_METHOD*>(bio_method_));
    bio_method_ = nullptr;
  }
  tls_enabled_ = false;
  bio_state_.fd = -1;
  const int fd = socket_.exchange(-1, std::memory_order_acq_rel);
  if (fd >= 0) {
    shutdown(fd, SHUT_WR);
    // Discard stdin the program never read: closing with unread bytes can
    // reset the connection before the host has read the last records.
    constexpr size_t kMaxDrainBytes = 64 * 1024;
    size_t drained = 0;
    char unread[256];
    for (pollfd ready = {fd, ToPollEvents(POLLIN), 0};
         drained < kMaxDrainBytes && poll(&ready, 1, 0) > 0;) {
      if ((FromPollEvents(ready.revents) & POLLIN) == 0) break;
      const ssize_t got = recv(fd, unread, sizeof(unread), 0);
      if (got <= 0) break;
      drained += static_cast<size_t>(got);
    }
    close(fd);
  }
}

int Link::ToSocPollEvents(int interests) {
  return ((interests & POLLIN) ? 0x01 : 0) |
         ((interests & POLLOUT) ? 0x08 : 0);
}

int Link::FromSocPollEvents(int events) {
  return ((events & 0x01) ? POLLIN : 0) |
         ((events & 0x08) ? POLLOUT : 0) |
         ((events & 0x20) ? POLLERR : 0) |
         ((events & 0x40) ? POLLHUP : 0) |
         ((events & 0x80) ? POLLNVAL : 0);
}
#else
bool Link::Open(const SocketService&, const uint8_t[4], uint16_t, std::string* error,
                std::string_view) {
  if (error) *error = "CTR host link is unavailable on this platform";
  return false;
}
bool Link::Write(const char*, size_t) { return false; }
intptr_t Link::Read(uint8_t*, intptr_t) { return 0; }
void Link::Close() {}
#endif
}
