#ifndef CTR_LINK_H_
#define CTR_LINK_H_
#include "stdin_source.h"
#include "sync.h"
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
namespace ctr {
// Byte stream that receives CTR_RUNTIME record lines next to stdout and the journal.
class Sink {
 public:
  virtual bool Write(const char* data, size_t size) = 0;
 protected:
  ~Sink() = default;
};
// The one owner of soc:U and its 1 MiB, 0x1000-aligned buffer, shared by the
// host link and dart:io sockets. It starts before its users and stops after
// them.
class SocketService {
 public:
  ~SocketService() { Stop(); }
  bool Start();
  void Stop();
  bool ready() const { return buffer_ != nullptr; }
  // The failure text after a failed Start: "<step> (<code>)".
  const std::string& error() const { return error_; }
 private:
  uint32_t* buffer_ = nullptr;
  std::string error_;
};
// TCP (or pinned TLS 1.2+) connection to the host that started the run (KTD5)
// over a started SocketService. The launcher sends records; the host sends the
// program's stdin as raw bytes and shuts down its sending side to end it.
class Link final : public Sink, public Source {
 public:
  struct BioState {
    int fd = -1;
    int last_read_errno = 0;
    int last_write_errno = 0;
  };
  ~Link() { Close(); }
  bool Open(const SocketService& service, const uint8_t address[4], uint16_t port,
            std::string* error, std::string_view expected_tls_sha256 = {});
#if defined(__3DS__) || defined(CTR_LINK_POSIX_HOST)
  // Translate between <poll.h> masks and Horizon OS soc:u service bits.
  // libctru forwards pollfd masks verbatim; soc:u uses 0x01/0x08/0x20/0x40/0x80.
  static int ToSocPollEvents(int interests);
  static int FromSocPollEvents(int events);
#endif
#if defined(CTR_LINK_POSIX_HOST)
  bool OpenConnectedFd(int fd, std::string_view expected_tls_sha256,
                       std::string* error);
#endif
  bool Write(const char* data, size_t size) override;
  bool connected() const { return socket_.load(std::memory_order_acquire) >= 0; }
  // Blocks until stdin bytes arrive from the host. Returns the number read,
  // 0 once the host ended its input or StopReading was called, or -1 with
  // errno set.
  intptr_t Read(uint8_t* buffer, intptr_t length) override;
  // Releases readers within one poll slice; later reads return 0.
  void StopReading() override { stopping_.store(true, std::memory_order_release); }
  void ResetReading() override { stopping_.store(false, std::memory_order_release); }
  void Close();
 private:
#if defined(__3DS__) || defined(CTR_LINK_POSIX_HOST)
  bool ConfigureConnectedSocket(int fd, std::string_view expected_tls_sha256,
                                std::string_view prefix, std::string* error);
#endif
  std::atomic<int> socket_{-1};
  std::atomic<bool> stopping_{false};
#if defined(__3DS__) || defined(CTR_LINK_POSIX_HOST)
  // Lock order: write_mutex_ before ssl_mutex_. Read() and Close() never lock
  // write_mutex_, so readers and shutdown never wait behind a blocked Write().
  Mutex write_mutex_;
  Mutex ssl_mutex_;
  void* ssl_ctx_ = nullptr;
  void* ssl_ = nullptr;
  void* bio_method_ = nullptr;
  bool tls_enabled_ = false;
  BioState bio_state_;
#endif
};
}
#endif
