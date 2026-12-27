#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include <arpa/inet.h>
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <memory>

#include "fs_path.h"
#include "inflate.h"
#include "link.h"

namespace {
using SteadyClock = std::chrono::steady_clock;

constexpr uint64_t kMaxFileBytes = 128 * 1024 * 1024;
constexpr uint64_t kMaxKernelBytes = 16 * 1024 * 1024;
constexpr uint64_t kMaxFtpOffset = static_cast<uint64_t>(INT32_MAX);
constexpr uint64_t kFreeSpaceReserve = 1024 * 1024;
constexpr auto kPreAuthTimeout = std::chrono::seconds(5);
constexpr auto kTransferTimeout = std::chrono::seconds(15);
constexpr auto kCommandIdleTimeout = std::chrono::seconds(120);
constexpr auto kFinalReplyWait = std::chrono::seconds(2);

char gTransferBuf[65536];
char gIoBuf[65536];

int remainingPollMs(SteadyClock::time_point deadline) {
  auto left = std::chrono::duration_cast<std::chrono::milliseconds>(
                  deadline - SteadyClock::now())
                  .count();
  if (left <= 0) return 0;
  return static_cast<int>(std::min<long long>(left, 50));
}

bool equalConstantTime(const std::string& left, const std::string& right) {
  const size_t maxLen = std::max(left.size(), right.size());
  unsigned diff = left.size() ^ right.size();
  for (size_t i = 0; i < maxLen; ++i) {
    unsigned char a = i < left.size() ? static_cast<unsigned char>(left[i]) : 0;
    unsigned char b =
        i < right.size() ? static_cast<unsigned char>(right[i]) : 0;
    diff |= a ^ b;
  }
  return diff == 0;
}

std::string toUpperAscii(std::string value) {
  for (char& c : value) {
    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - ('a' - 'A'));
  }
  return value;
}

struct Socket {
  int fd = -1;
  Socket() = default;
  Socket(const Socket&) = delete;
  ~Socket() { reset(); }
  bool reset(int next = -1) {
    if (fd >= 0) close(fd);
    fd = next;
    if (fd >= 0 && fcntl(fd, F_SETFL, O_NONBLOCK) < 0) {
      close(fd);
      fd = -1;
    }
    return fd >= 0;
  }
  bool listenOn(uint32_t ip, int port) {
    if (!reset(socket(AF_INET, SOCK_STREAM, 0))) return false;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = ip;
    addr.sin_port = htons(port);
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    return bind(fd, (sockaddr*)&addr, sizeof addr) == 0 && listen(fd, 2) == 0;
  }
  bool waitUntil(short event, SteadyClock::time_point deadline) {
    pollfd p{fd, event, 0};
    while (fd >= 0 && running()) {
      int slice = remainingPollMs(deadline);
      if (slice <= 0) return false;
      int n = poll(&p, 1, slice);
      if (n > 0) return (p.revents & (event | POLLHUP | POLLERR)) != 0;
      if (n < 0 && errno != EINTR) return false;
    }
    return false;
  }
  bool waitFor(short event,
               SteadyClock::duration duration = kTransferTimeout) {
    return waitUntil(event, SteadyClock::now() + duration);
  }
  bool acceptFrom(Socket& listener, sockaddr_in& peer) {
    socklen_t len = sizeof peer;
    return reset(accept(listener.fd, (sockaddr*)&peer, &len));
  }
  bool writeAll(const std::string& s) { return writeAll(s.data(), s.size()); }
  bool writeAll(const std::string& s, SteadyClock::time_point deadline) {
    return writeAll(s.data(), s.size(), deadline);
  }
  bool writeAll(const char* data, size_t size) {
    return writeAll(data, size, SteadyClock::now() + kTransferTimeout);
  }
  // SOC can reset a socket on close while the last writes are still queued.
  // Send EOF first and wait for the receiving FTP client to close its half.
  bool finishDownload() {
    if (shutdown(fd, SHUT_WR) != 0) return false;
    const auto deadline = SteadyClock::now() + kTransferTimeout;
    while (waitUntil(POLLIN, deadline)) {
      char byte;
      int n = recv(fd, &byte, 1, 0);
      if (n == 0) return true;
      if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        continue;
      }
      return false;
    }
    return false;
  }
  bool writeAll(const char* data, size_t size,
                SteadyClock::time_point deadline) {
    while (size && waitUntil(POLLOUT, deadline)) {
      int n = send(fd, data, size, 0);
      if (n > 0) {
        data += n;
        size -= n;
        continue;
      }
      if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        continue;
      }
      return false;
    }
    return size == 0;
  }
};

bool safeHash(const std::string& hash) {
  return hash.size() == 64 &&
         hash.find_first_not_of("0123456789abcdef") == std::string::npos;
}

bool safeListName(const std::string& name) {
  if (name.empty() || name == "." || name == "..") return false;
  for (unsigned char c : name) {
    if (c < 0x20 || c == 0x7f) return false;
  }
  return true;
}

int64_t length(const std::string& nativePath) {
  struct stat s {};
  return statEntry(nativePath, s) == 0 && S_ISREG(s.st_mode) ? s.st_size : -1;
}

bool parseNumber(const std::string& value, uint64_t maxVal, uint64_t& out) {
  if (value.empty() || value.size() > 10) return false;
  uint64_t acc = 0;
  for (unsigned char c : value) {
    if (c < '0' || c > '9') return false;
    acc = acc * 10 + static_cast<uint64_t>(c - '0');
    if (acc > maxVal) return false;
  }
  out = acc;
  return true;
}

std::string take(std::string& line) {
  auto pos = line.find(' ');
  std::string first = line.substr(0, pos);
  line.erase(0, pos == std::string::npos ? pos : pos + 1);
  return first;
}

std::string stripListFlags(std::string arg) {
  while (!arg.empty() && arg.front() == ' ') arg.erase(0, 1);
  while (!arg.empty() && arg.front() == '-') {
    const auto sp = arg.find(' ');
    const std::string token = arg.substr(0, sp);
    if (token == "--") {
      arg.erase(0, sp == std::string::npos ? sp : sp + 1);
      while (!arg.empty() && arg.front() == ' ') arg.erase(0, 1);
      break;
    }
    const bool isFlags =
        token.size() >= 2 &&
        std::all_of(token.begin() + 1, token.end(), [](unsigned char c) {
          return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        });
    if (!isFlags) break;
    arg.erase(0, sp == std::string::npos ? sp : sp + 1);
    while (!arg.empty() && arg.front() == ' ') arg.erase(0, 1);
  }
  return arg;
}

std::string formatListEntry(const std::string& name, const struct stat& st,
                            bool names) {
  if (names) return name + "\r\n";
  static constexpr const char* kMonths[12] = {"Jan", "Feb", "Mar", "Apr",
                                              "May", "Jun", "Jul", "Aug",
                                              "Sep", "Oct", "Nov", "Dec"};
  const bool isDir = S_ISDIR(st.st_mode);
  const uint64_t size =
      isDir ? 0 : static_cast<uint64_t>(std::max<off_t>(0, st.st_size));
  char date[32] = "Jan 01  2000";
  if (tm* utc = gmtime(&st.st_mtime)) {
    if (utc->tm_mon >= 0 && utc->tm_mon < 12) {
      snprintf(date, sizeof date, "%s %02d  %04d", kMonths[utc->tm_mon],
               utc->tm_mday, utc->tm_year + 1900);
    }
  }
  return std::string(isDir ? "drwxr-xr-x 1 link link "
                           : "-rw-r--r-- 1 link link ") +
         std::to_string(size) + " " + date + " " + name + "\r\n";
}

// A matching digest proves that the transfer was intact. Check the 3DSX
// layout separately so truncated or impossible images never reach hb:ldr.
// Both devkitARM and dartbrew emit little-endian words on these hosts.
bool validImage(const std::string& name, int64_t bytes) {
  if (bytes < 32 || bytes > static_cast<int64_t>(kMaxFileBytes)) return false;
  struct stat st {};
  std::unique_ptr<FILE, decltype(&fclose)> file(
      openRegularFile(name, /*writable=*/false, st), fclose);
  uint32_t header[8];
  if (!file || fread(header, sizeof header, 1, file.get()) != 1 ||
      memcmp(header, "3DSX", 4) != 0)
    return false;
  const uint32_t headerSize = header[1] & 0xffff;
  const uint32_t relocSize = header[1] >> 16;
  const uint64_t code = header[4], rodata = header[5], data = header[6];
  const uint64_t bss = header[7], size = bytes;
  if (headerSize < 32 || (headerSize > 32 && headerSize < 44) ||
      relocSize < 8 || relocSize % 4 || code < 4 || bss > data ||
      code > kMaxFileBytes || rodata > kMaxFileBytes - code ||
      data > kMaxFileBytes - code - rodata)
    return false;
  const uint64_t payload = code + rodata + data - bss;
  const uint64_t headerAndRelocs =
      uint64_t(headerSize) + uint64_t(3) * relocSize;
  if (headerAndRelocs > size || payload > size - headerAndRelocs) return false;
  uint64_t end = headerAndRelocs + payload;
  for (uint32_t section = 0; section < 3; ++section) {
    uint64_t offset = uint64_t(headerSize) + uint64_t(section) * relocSize;
    uint32_t counts[2];
    if (offset > size || fseek(file.get(), static_cast<long>(offset), SEEK_SET) ||
        fread(counts, sizeof counts, 1, file.get()) != 1)
      return false;
    uint64_t extra = (uint64_t(counts[0]) + uint64_t(counts[1])) * 4;
    if (extra > size - end) return false;
    end += extra;
  }
  if (headerSize >= 44) {
    uint32_t ext[3];
    if (fseek(file.get(), 32, SEEK_SET) ||
        fread(ext, sizeof ext, 1, file.get()) != 1)
      return false;
    const uint64_t icon = ext[0], iconSize = ext[1], romfs = ext[2];
    if (iconSize && (icon < end || icon > size || iconSize > size - icon))
      return false;
    if (romfs && (romfs < end || romfs >= size)) return false;
  }
  return true;
}

bool validKernel(const std::string& name, int64_t bytes) {
  if (bytes < 4 || bytes > static_cast<int64_t>(kMaxKernelBytes)) return false;
  struct stat st {};
  std::unique_ptr<FILE, decltype(&fclose)> file(
      openRegularFile(name, /*writable=*/false, st), fclose);
  unsigned char magic[4];
  if (!file || fread(magic, 1, sizeof magic, file.get()) != sizeof magic) {
    return false;
  }
  return magic[0] == 0x90 && magic[1] == 0xAB && magic[2] == 0xCD &&
         magic[3] == 0xEF;
}

enum class PayloadKind { app3dsx, kernelDill };

bool validPayload(PayloadKind kind, const std::string& name, int64_t bytes) {
  return kind == PayloadKind::app3dsx ? validImage(name, bytes)
                                      : validKernel(name, bytes);
}

struct Upload {
  std::string digest;
  uint64_t size = 0;
  PayloadKind kind = PayloadKind::app3dsx;
  bool compressed = false;
  bool hashed = false;
  std::string streamedDigest;
  std::string partial() const {
    return digest +
           (kind == PayloadKind::app3dsx ? ".part" : ".dill.part");
  }
  std::string target() const {
    return digest + (kind == PayloadKind::app3dsx ? ".3dsx" : ".dill");
  }
};

struct StreamWriteContext {
  FILE* file = nullptr;
  Sha256Stream* hasher = nullptr;
  uint64_t max = 0;
  uint64_t total = 0;
  bool showProgress = false;
};

bool writeChunk(void* rawContext, const char* data, size_t size) {
  if (!running()) return false;
  auto* ctx = static_cast<StreamWriteContext*>(rawContext);
  if (ctx->total > ctx->max || size > ctx->max - ctx->total) return false;
  if (fwrite(data, 1, size, ctx->file) != size) return false;
  if (ctx->hasher && !ctx->hasher->update(data, size)) return false;
  const uint64_t before = ctx->total;
  ctx->total += size;
  if (ctx->showProgress && (ctx->total >> 20) != (before >> 20)) {
    status(std::to_string(ctx->total >> 20) + " MiB received");
  }
  return true;
}

struct Session {
  const VirtualFs& fs;
  const std::string& key;
  const std::string& receipt;
  std::string nonce;
  std::string cwd = "/";
  ResolvedPath renameFrom;
  bool hasRenameFrom = false;
  uint32_t tempCounter = 0;
  Session(const VirtualFs& fs, const std::string& key,
          const std::string& receipt)
      : fs(fs), key(key), receipt(receipt) {}
  bool matches(const std::string& message, const std::string& tag) const {
    if (nonce.empty() || key.size() != 32 || tag.size() != 64) return false;
    std::string expected = mac(key, nonce + " " + message);
    return expected.size() == tag.size() && equalConstantTime(expected, tag);
  }
  Socket control, passive;
  sockaddr_in peer{};
  Upload upload;
  uint64_t offset = 0;
  std::string verifiedDigest;
  uint64_t verifiedSize = 0;
  time_t verifiedMtime = 0;
  SteadyClock::time_point preAuthDeadline{};
  bool userSeen = false, user = false, authenticated = false;
  void clearVerified() {
    verifiedDigest.clear();
    verifiedSize = 0;
    verifiedMtime = 0;
  }
  void invalidateInboxState() {
    clearVerified();
    upload = {};
  }
  void setVerified(const std::string& digest, const std::string& path) {
    struct stat st {};
    if (statEntry(path, st) == 0 && S_ISREG(st.st_mode)) {
      verifiedDigest = digest;
      verifiedSize = static_cast<uint64_t>(st.st_size);
      verifiedMtime = st.st_mtime;
    } else {
      clearVerified();
    }
  }
  bool reply(const std::string& message) {
    const auto deadline = authenticated
                              ? SteadyClock::now() + kTransferTimeout
                              : preAuthDeadline;
    return control.writeAll(message + "\r\n", deadline);
  }
  int openPassivePort(uint32_t ip) {
    for (int port = kPort + 1; port <= kPort + kPassivePortCount; port++) {
      if (passive.listenOn(ip, port)) return port;
    }
    passive.reset();
    return 0;
  }
  bool changeDirectory(const std::string& arg) {
    ResolvedPath target;
    struct stat st {};
    if (fs.resolve(cwd, arg, target) && fs.verifyNoSymlinks(target, false) &&
        statEntry(target.nativePath, st) == 0 && S_ISDIR(st.st_mode)) {
      cwd = target.virtualPath;
      return reply("250 Directory changed");
    }
    return reply("550 Directory unavailable");
  }

  bool prepare(std::string arg, bool compressed) {
    upload = {};
    offset = 0;
    std::string hash = take(arg);
    std::string sizeToken = take(arg);
    PayloadKind kind = PayloadKind::app3dsx;
    if (!arg.empty()) {
      std::string kindToken = take(arg);
      if (!arg.empty()) return reply("501 Invalid upload arguments");
      if (kindToken == "3dsx") {
        kind = PayloadKind::app3dsx;
      } else if (kindToken == "dill") {
        kind = PayloadKind::kernelDill;
      } else {
        return reply("501 Invalid payload type");
      }
    }
    if (kind == PayloadKind::app3dsx) clearVerified();
    uint64_t size = 0;
    const uint64_t minSize = kind == PayloadKind::app3dsx ? 32 : 4;
    const uint64_t maxSize =
        kind == PayloadKind::app3dsx ? kMaxFileBytes : kMaxKernelBytes;
    if (!safeHash(hash) || !parseNumber(sizeToken, maxSize, size) ||
        size < minSize) {
      return reply("501 Invalid digest or size");
    }
    Upload next{hash, size, kind, compressed, false, {}};
    ResolvedPath target;
    ResolvedPath partial;
    if (!fs.resolveInbox(next.target(), target) ||
        !fs.resolveInbox(next.partial(), partial)) {
      return reply("501 Invalid digest or size");
    }
    if (!fs.verifyNoSymlinks(target, true) ||
        !fs.verifyNoSymlinks(partial, true)) {
      return reply("550 Unavailable");
    }
    if (length(target.nativePath) >= 0) {
      if (length(target.nativePath) != static_cast<int64_t>(size) ||
          !validPayload(kind, target.nativePath, size) ||
          sha256(target.nativePath) != hash) {
        return reply("550 Corrupt destination");
      }
      if (kind == PayloadKind::app3dsx) setVerified(hash, target.nativePath);
      return reply("200 ready");
    }
    if (compressed) {
      remove(partial.nativePath.c_str());
      if (freeBytes() < size + kFreeSpaceReserve) {
        return reply("452 Insufficient SD space");
      }
      upload = std::move(next);
      status("Upload 0 / " + std::to_string(size) + " bytes (zlib)");
      return reply("200 0");
    }
    uint64_t present = std::max<int64_t>(0, length(partial.nativePath));
    if (present > size) return reply("550 Partial too large");
    if (freeBytes() < size - present + kFreeSpaceReserve) {
      return reply("452 Insufficient SD space");
    }
    upload = std::move(next);
    status("Upload " + std::to_string(present) + " / " + std::to_string(size) +
           " bytes");
    return reply("200 " + std::to_string(present));
  }
  bool commit() {
    if (upload.digest.empty()) return reply("550 Incomplete");
    ResolvedPath partial;
    ResolvedPath target;
    if (!fs.resolveInbox(upload.partial(), partial) ||
        !fs.verifyNoSymlinks(partial, false) ||
        length(partial.nativePath) != static_cast<int64_t>(upload.size)) {
      return reply("550 Incomplete");
    }
    if (!fs.resolveInbox(upload.target(), target) ||
        !fs.verifyNoSymlinks(target, true)) {
      return reply("550 Cannot publish");
    }
    status("Checking SD copy...");
    const std::string actual =
        upload.hashed ? upload.streamedDigest : sha256(partial.nativePath);
    if (actual.empty()) return reply("451 Cannot read SD copy");
    if (actual != upload.digest ||
        !validPayload(upload.kind, partial.nativePath, upload.size)) {
      remove(partial.nativePath.c_str());
      upload = {};
      return reply("550 Invalid header or digest");
    }
    if (length(target.nativePath) >= 0 ||
        rename(partial.nativePath.c_str(), target.nativePath.c_str())) {
      return reply("550 Cannot publish");
    }
    if (upload.kind == PayloadKind::app3dsx) {
      setVerified(upload.digest, target.nativePath);
    }
    upload = {};
    status("Verified and saved.");
    return reply("200 ready");
  }
  bool run(std::string arg) {
    if (!nonce.empty()) {
      std::string tag = take(arg);
      if (!matches("RUN " + arg, tag)) {
        return reply("550 Invalid launch signature");
      }
    }
    std::string hash = take(arg);
    if (!safeHash(hash)) return reply("550 Unverified app");
    const std::string name = hash + ".3dsx";
    ResolvedPath target;
    if (!fs.resolveInbox(name, target) || !fs.verifyNoSymlinks(target, false)) {
      return reply("550 Unverified app");
    }
    bool verified = false;
    if (verifiedDigest == hash) {
      struct stat st {};
      if (statEntry(target.nativePath, st) == 0 && S_ISREG(st.st_mode) &&
          static_cast<uint64_t>(st.st_size) == verifiedSize &&
          st.st_mtime == verifiedMtime &&
          validImage(target.nativePath, st.st_size)) {
        verified = true;
      } else {
        clearVerified();
      }
    }
    if (!verified && (!validImage(target.nativePath, length(target.nativePath)) ||
                      sha256(target.nativePath) != hash)) {
      return reply("550 Unverified app");
    }
    ctr::Launch request{std::string(kInbox) + name, {}};
    std::string value;
    constexpr char digits[] = "0123456789abcdef";
    if (arg.size() % 2) return reply("501 Invalid args");
    for (size_t i = 0; i < arg.size(); i += 2) {
      auto a = strchr(digits, arg[i]), b = strchr(digits, arg[i + 1]);
      if (!a || !b) return reply("501 Invalid args");
      char c = static_cast<char>((a - digits) * 16 + (b - digits));
      if (c)
        value += c;
      else {
        request.args.push_back(value);
        value.clear();
      }
    }
    // Resolve this signed marker at the receiver so PCs with several network
    // interfaces always get the same route as the authenticated control socket.
    if (!nonce.empty() && !request.args.empty() &&
        request.args.back() == ctr::kLinkHostPeer) {
      request.args.back() =
          std::string(ctr::kLinkHostPrefix) + inet_ntoa(peer.sin_addr);
    }
    uint32_t block[ctr::kArgBytes / 4];
    if (!value.empty() || !request.encode(block)) {
      return reply("501 Invalid or oversized argv");
    }
    if (nonce.empty() &&
        !approve(inet_ntoa(peer.sin_addr), hash, request.args)) {
      return reply("550 Launch declined");
    }
    if (!launch(request)) return reply("451 Loader failed");
    // Give the peer time to receive the final reply before socExit tears down
    // TCP.
    if (reply("200 Launch scheduled") &&
        control.waitFor(POLLIN, kFinalReplyWait)) {
      char end[16];
      recv(control.fd, end, sizeof end, 0);
    }
    finish();
    return false;
  }
  bool list(Socket& data, const ResolvedPath& target, const struct stat& st,
            bool names) {
    if (S_ISREG(st.st_mode)) {
      const std::string base = VirtualFs::baseName(target.virtualPath);
      if (!safeListName(base)) return true;
      return data.writeAll(formatListEntry(base, st, names));
    }
    if (!S_ISDIR(st.st_mode)) return false;
    auto closeDir = [](DIR* dir) { closedir(dir); };
    std::unique_ptr<DIR, decltype(closeDir)> dir(
        opendir(target.nativePath.c_str()), closeDir);
    if (!dir) return false;
    while (auto entry = readdir(dir.get())) {
      if (!running()) return false;
      std::string name = entry->d_name;
      if (!safeListName(name)) continue;
      const std::string childVirtual =
          target.virtualPath == "/" ? "/" + name
                                    : target.virtualPath + "/" + name;
      if (VirtualFs::isForbiddenVirtual(childVirtual)) continue;
      const std::string childNative = joinNative(target.nativePath, name);
      struct stat childSt {};
      if (statEntry(childNative, childSt) != 0) continue;
      if (!S_ISREG(childSt.st_mode) && !S_ISDIR(childSt.st_mode)) continue;
      if (!data.writeAll(formatListEntry(name, childSt, names))) return false;
    }
    return true;
  }
  bool sendFile(Socket& data, const ResolvedPath& target) {
    struct stat st {};
    std::unique_ptr<FILE, decltype(&fclose)> file(
        openRegularFile(target.nativePath, /*writable=*/false, st), fclose);
    if (!file) return false;
    if (offset > static_cast<uint64_t>(st.st_size)) return false;
    setvbuf(file.get(), gIoBuf, _IOFBF, sizeof gIoBuf);
    if (fseek(file.get(), static_cast<long>(offset), SEEK_SET) != 0) {
      return false;
    }
    while (true) {
      size_t n = fread(gTransferBuf, 1, sizeof gTransferBuf, file.get());
      if (!n) return !ferror(file.get());
      if (!data.writeAll(gTransferBuf, n)) return false;
    }
  }
  bool receiveStream(Socket& data, FILE* file, Sha256Stream* hasher,
                     ZlibInflater* inflater, uint64_t max, uint64_t startOffset,
                     bool showProgress, uint64_t& totalOut) {
    StreamWriteContext writeCtx{file, hasher, max, startOffset, showProgress};
    auto chunkDeadline = SteadyClock::now() + kTransferTimeout;
    bool ok = true;
    while (ok) {
      if (!data.waitUntil(POLLIN, chunkDeadline)) {
        ok = false;
        break;
      }
      int n = recv(data.fd, gTransferBuf, sizeof gTransferBuf, 0);
      if (n < 0 &&
          (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        continue;
      }
      if (n == 0) break;
      if (n < 0) {
        ok = false;
        break;
      }
      if (inflater) {
        if (!inflater->feed(gTransferBuf, static_cast<size_t>(n), writeChunk,
                            &writeCtx)) {
          ok = false;
          break;
        }
      } else if (!writeChunk(&writeCtx, gTransferBuf, static_cast<size_t>(n))) {
        ok = false;
        break;
      }
      chunkDeadline = SteadyClock::now() + kTransferTimeout;
    }
    totalOut = writeCtx.total;
    return ok;
  }
  bool receiveUpload(Socket& data) {
    ResolvedPath partial;
    if (!fs.resolveInbox(upload.partial(), partial) ||
        !fs.verifyNoSymlinks(partial, true)) {
      return false;
    }
    upload.hashed = false;
    upload.streamedDigest.clear();

    uint64_t total = upload.compressed ? 0 : offset;
    if (total > upload.size) return false;

    Sha256Stream hasher;
    ZlibInflater inflater;
    if (!hasher.reset()) return false;
    if (upload.compressed) {
      if (!inflater.init(upload.size)) return false;
    } else if (total > 0 && !hasher.seedFromFile(partial.nativePath, total)) {
      return false;
    }

    FILE* file =
        openUploadPartial(partial.nativePath, offset && !upload.compressed);
    if (!file) return false;
    setvbuf(file, gIoBuf, _IOFBF, sizeof gIoBuf);

    const uint64_t space = freeBytes();
    const uint64_t usable =
        space > kFreeSpaceReserve ? space - kFreeSpaceReserve : 0;
    const uint64_t max = total + std::min(upload.size - total, usable);
    bool ok = receiveStream(data, file, &hasher,
                            upload.compressed ? &inflater : nullptr, max, total,
                            true, total);
    if (ok && upload.compressed) {
      uint64_t finalBytes = 0;
      ok = inflater.finish(&finalBytes) && finalBytes == upload.size;
      total = finalBytes;
    }
    ok = fclose(file) == 0 && ok;
    if (ok && total == upload.size) {
      upload.streamedDigest = hasher.finish();
      upload.hashed = !upload.streamedDigest.empty();
    } else if (upload.compressed) {
      remove(partial.nativePath.c_str());
      upload = {};
    }
    status(ok && total == upload.size ? "Received." : "Upload interrupted.");
    return ok && total == upload.size;
  }
  bool receiveRegular(Socket& data, const ResolvedPath& target) {
    invalidateInboxState();
    const ResolvedPath parent = fs.parentOf(target);
    const uint64_t space = freeBytes();
    const uint64_t usable =
        space > kFreeSpaceReserve ? space - kFreeSpaceReserve : 0;
    if (offset > 0) {
      if (offset > kMaxFtpOffset) return false;
      struct stat st {};
      FILE* file = openRegularFile(target.nativePath, /*writable=*/true, st);
      if (!file) return false;
      if (offset > static_cast<uint64_t>(st.st_size)) {
        fclose(file);
        return false;
      }
      setvbuf(file, gIoBuf, _IOFBF, sizeof gIoBuf);
      if (fseek(file, static_cast<long>(offset), SEEK_SET) != 0 ||
          ftruncate(fileno(file), static_cast<off_t>(offset)) != 0) {
        fclose(file);
        return false;
      }
      const uint64_t max = offset + std::min(kMaxFtpOffset - offset, usable);
      uint64_t total = offset;
      bool ok = receiveStream(data, file, nullptr, nullptr, max, offset, false,
                              total);
      return fclose(file) == 0 && ok;
    }
    std::string tempNative;
    FILE* file =
        openTempWriteStream(parent.nativePath,
                            VirtualFs::baseName(target.virtualPath),
                            tempCounter, tempNative);
    if (!file) return false;
    setvbuf(file, gIoBuf, _IOFBF, sizeof gIoBuf);
    const uint64_t max = std::min(kMaxFtpOffset, usable);
    uint64_t total = 0;
    bool ok = receiveStream(data, file, nullptr, nullptr, max, 0, false, total);
    ok = fclose(file) == 0 && ok;
    if (ok && fs.verifyNoSymlinks(target, true)) {
      struct stat dstSt {};
      const bool dstExists = statEntry(target.nativePath, dstSt) == 0;
      if (!dstExists || S_ISREG(dstSt.st_mode)) {
        if (replaceFileOverwriteSafe(tempNative, target.nativePath,
                                     parent.nativePath, tempCounter)) {
          return true;
        }
      }
    }
    unlink(tempNative.c_str());
    return false;
  }
  bool acceptData(Socket& data) {
    sockaddr_in remote{};
    const auto deadline = SteadyClock::now() + kTransferTimeout;
    bool connected = false;
    while (passive.fd >= 0 && passive.waitUntil(POLLIN, deadline)) {
      if (!data.acceptFrom(passive, remote)) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR ||
            errno == ECONNABORTED) {
          continue;
        }
        break;
      }
      if (remote.sin_addr.s_addr == peer.sin_addr.s_addr) {
        connected = true;
        break;
      }
      // Discard stray peers without aborting the legitimate client's transfer.
      data.reset();
    }
    passive.reset();
    return connected;
  }
  bool transfer(const std::string& cmd, const std::string& arg) {
    auto fail = [&](const char* message) {
      passive.reset();
      offset = 0;
      return reply(message);
    };
    const bool isList = (cmd == "LIST" || cmd == "NLST");
    const bool isStor = (cmd == "STOR");
    const bool isUploadStor = isStor && !upload.digest.empty();
    ResolvedPath target;
    struct stat targetSt {};
    if (isList) {
      std::string rawTarget = stripListFlags(arg);
      if (rawTarget.empty()) rawTarget = cwd;
      if (!fs.resolve(cwd, rawTarget, target) ||
          !fs.verifyNoSymlinks(target, false) ||
          statEntry(target.nativePath, targetSt) != 0 ||
          (!S_ISDIR(targetSt.st_mode) && !S_ISREG(targetSt.st_mode))) {
        return fail("550 Unavailable");
      }
    } else if (isUploadStor) {
      ResolvedPath partial;
      if (arg != upload.partial() ||
          !fs.resolveInbox(upload.partial(), partial) ||
          !fs.verifyNoSymlinks(partial, true)) {
        return fail("550 Invalid upload target");
      }
      const bool validOffset =
          upload.compressed
              ? (offset == 0)
              : (offset <= upload.size &&
                 static_cast<int64_t>(offset) ==
                     std::max<int64_t>(0, length(partial.nativePath)));
      if (!validOffset) {
        return fail("550 Invalid upload target");
      }
    } else if (isStor) {
      if (!fs.resolve(cwd, arg, target) ||
          VirtualFs::isProtectedDir(target.virtualPath) ||
          !fs.verifyNoSymlinks(target, true)) {
        return fail("550 Unavailable");
      }
      const ResolvedPath parent = fs.parentOf(target);
      struct stat parentSt {};
      if (statEntry(parent.nativePath, parentSt) != 0 ||
          !S_ISDIR(parentSt.st_mode)) {
        return fail("550 Unavailable");
      }
      const bool exists = statEntry(target.nativePath, targetSt) == 0;
      if (exists && !S_ISREG(targetSt.st_mode)) {
        return fail("550 Unavailable");
      }
      if (offset > 0 &&
          (!exists || offset > static_cast<uint64_t>(targetSt.st_size))) {
        return fail("550 Invalid offset");
      }
    } else {
      if (!fs.resolve(cwd, arg, target) ||
          !fs.verifyNoSymlinks(target, false) ||
          statEntry(target.nativePath, targetSt) != 0 ||
          !S_ISREG(targetSt.st_mode) ||
          offset > static_cast<uint64_t>(targetSt.st_size)) {
        return fail("550 Unavailable");
      }
    }

    Socket data;
    if (!acceptData(data)) {
      offset = 0;
      return reply("425 Open passive connection");
    }
    if (!reply("150 Transferring")) return false;
    bool ok = isList         ? list(data, target, targetSt, cmd == "NLST")
              : isUploadStor ? receiveUpload(data)
              : isStor       ? receiveRegular(data, target)
                             : sendFile(data, target);
    if (ok && !isStor) ok = data.finishDownload();
    offset = 0;
    data.reset();
    return reply(ok ? "226 Complete" : "426 Transfer failed");
  }
  bool handleRenameTo(const std::string& line) {
    if (!hasRenameFrom) return reply("503 RNFR required first");
    const ResolvedPath src = renameFrom;
    hasRenameFrom = false;
    renameFrom = {};
    invalidateInboxState();
    ResolvedPath dst;
    if (!fs.resolve(cwd, line, dst) ||
        VirtualFs::isProtectedDir(src.virtualPath) ||
        VirtualFs::isProtectedDir(dst.virtualPath) ||
        !fs.verifyNoSymlinks(src, false) ||
        !fs.verifyNoSymlinks(dst, true)) {
      return reply("550 Cannot rename");
    }
    struct stat srcSt {};
    if (statEntry(src.nativePath, srcSt) != 0 ||
        (!S_ISREG(srcSt.st_mode) && !S_ISDIR(srcSt.st_mode))) {
      return reply("550 Cannot rename");
    }
    struct stat dstSt {};
    const bool dstExists = statEntry(dst.nativePath, dstSt) == 0;
#ifdef __3DS__
    const bool sameEntry = VirtualFs::isSameVirtualCaseInsensitive(
        src.virtualPath, dst.virtualPath);
#else
    const bool sameEntry = dstExists && srcSt.st_dev == dstSt.st_dev &&
                           srcSt.st_ino == dstSt.st_ino;
#endif
    if (S_ISDIR(srcSt.st_mode) && !sameEntry &&
        VirtualFs::isDescendantOrEqual(dst.virtualPath, src.virtualPath)) {
      return reply("550 Cannot rename");
    }
    if (dstExists && !sameEntry &&
        (S_ISDIR(srcSt.st_mode) || !S_ISREG(dstSt.st_mode))) {
      return reply("550 Cannot rename");
    }
    if (src.virtualPath == dst.virtualPath) return reply("250 Renamed");
    bool ok = false;
    if (S_ISDIR(srcSt.st_mode) || sameEntry) {
      ok = rename(src.nativePath.c_str(), dst.nativePath.c_str()) == 0;
    } else {
      ok = replaceFileOverwriteSafe(src.nativePath, dst.nativePath,
                                    fs.parentOf(dst).nativePath, tempCounter);
    }
    if (!ok) return reply("550 Cannot rename");
    if (S_ISDIR(srcSt.st_mode) &&
        VirtualFs::isDescendantOrEqual(cwd, src.virtualPath)) {
      cwd = dst.virtualPath + cwd.substr(src.virtualPath.size());
    }
    return reply("250 Renamed");
  }
  bool handleAuth(const std::string& cmd, std::string& line,
                  const std::string& password, bool& handled) {
    handled = true;
    if (cmd == "USER") {
      if (userSeen) {
        reply("530 Login first");
        return false;
      }
      userSeen = true;
      nonce.clear();
      authenticated = false;
      auto userArg = take(line);
      if (userArg == "auto") {
        if (key.size() != 32 || !ctr::ValidRunId(line)) {
          reply("530 Pairing unavailable");
          return false;
        }
        nonce = challenge();
        if (nonce.empty()) return reply("451 No challenge");
        const std::string serverTag = mac(key, line + " " + nonce + " SERVER");
        if (serverTag.size() != 64) {
          nonce.clear();
          return reply("451 No challenge");
        }
        user = true;
        return reply("331 " + nonce + " " + serverTag);
      }
      user = (userArg == "link" && line.empty());
      return reply("331 Code required");
    }
    if (cmd == "PASS") {
      if (!user || (nonce.empty() ? !equalConstantTime(line, password)
                                  : !matches("LOGIN", line))) {
        reply("530 Login failed");
        sleep(1);
        return false;
      }
      authenticated = true;
      return reply("230 Welcome");
    }
    handled = false;
    return true;
  }
  bool handleFsCommand(const std::string& cmd, const std::string& line,
                       bool& handled) {
    handled = true;
    if (cmd == "PWD" || cmd == "XPWD") {
      return reply("257 \"" + cwd + "\" is current directory");
    }
    if (cmd == "CWD") return changeDirectory(line);
    if (cmd == "CDUP" || cmd == "XCUP") {
      return cwd == "/" ? reply("250 Directory changed")
                        : changeDirectory("..");
    }
    if (cmd == "MKD" || cmd == "XMKD") {
      ResolvedPath target;
      if (fs.resolve(cwd, line, target) &&
          !VirtualFs::isProtectedDir(target.virtualPath) &&
          fs.verifyNoSymlinks(target, true) &&
          mkdir(target.nativePath.c_str(), 0777) == 0) {
        return reply("257 \"" + target.virtualPath + "\" created");
      }
      return reply("550 Cannot create directory");
    }
    if (cmd == "RMD" || cmd == "XRMD") {
      ResolvedPath target;
      struct stat st {};
      if (!fs.resolve(cwd, line, target) ||
          VirtualFs::isProtectedDir(target.virtualPath) ||
          !fs.verifyNoSymlinks(target, false) ||
          statEntry(target.nativePath, st) != 0 || !S_ISDIR(st.st_mode)) {
        return reply("550 Cannot remove directory");
      }
      invalidateInboxState();
      if (rmdir(target.nativePath.c_str()) != 0) {
        return reply("550 Cannot remove directory");
      }
      if (VirtualFs::isDescendantOrEqual(cwd, target.virtualPath)) {
        cwd = VirtualFs::parentVirtual(target.virtualPath);
      }
      return reply("250 Removed");
    }
    if (cmd == "SIZE") {
      ResolvedPath target;
      struct stat st {};
      if (fs.resolve(cwd, line, target) && fs.verifyNoSymlinks(target, false) &&
          statEntry(target.nativePath, st) == 0 && S_ISREG(st.st_mode)) {
        return reply("213 " + std::to_string(st.st_size));
      }
      return reply("550 Unavailable");
    }
    if (cmd == "DELE") {
      ResolvedPath target;
      struct stat st {};
      invalidateInboxState();
      if (fs.resolve(cwd, line, target) &&
          !VirtualFs::isProtectedDir(target.virtualPath) &&
          fs.verifyNoSymlinks(target, false) &&
          statEntry(target.nativePath, st) == 0 && S_ISREG(st.st_mode) &&
          unlink(target.nativePath.c_str()) == 0) {
        return reply("250 Removed");
      }
      return reply("550 Unavailable");
    }
    if (cmd == "RNFR") {
      ResolvedPath src;
      struct stat st {};
      invalidateInboxState();
      if (fs.resolve(cwd, line, src) &&
          !VirtualFs::isProtectedDir(src.virtualPath) &&
          fs.verifyNoSymlinks(src, false) &&
          statEntry(src.nativePath, st) == 0 &&
          (S_ISREG(st.st_mode) || S_ISDIR(st.st_mode))) {
        renameFrom = src;
        hasRenameFrom = true;
        return reply("350 Ready for destination name");
      }
      return reply("550 Unavailable");
    }
    if (cmd == "RNTO") return handleRenameTo(line);
    handled = false;
    return true;
  }
  bool handleSite(std::string line, bool& handled) {
    const std::string op = toUpperAscii(take(line));
    handled = true;
    if (op == "LAST") {
      if (nonce.empty()) return reply("200 " + receipt);
      const std::string tag = mac(key, nonce + " LAST " + receipt);
      if (tag.size() != 64) return reply("451 Signing failed");
      return reply(receipt.empty() ? "200 " + tag
                                   : "200 " + tag + " " + receipt);
    }
    if (op == "FREE") return reply("200 " + std::to_string(freeBytes()));
    if (op == "PUT") return prepare(line, false);
    if (op == "PUTZ") return prepare(line, true);
    if (op == "COMMIT") return commit();
    if (op == "RUN") return run(line);
    handled = false;
    return true;
  }
  bool command(std::string line, uint32_t ip, const std::string& password) {
    const std::string cmd = toUpperAscii(take(line));
    if (cmd == "QUIT") {
      reply("221 Bye");
      return false;
    }
    bool handled = false;
    const bool authResult = handleAuth(cmd, line, password, handled);
    if (handled) return authResult;
    if (!authenticated) return reply("530 Login first");
    if (cmd != "RNTO") {
      hasRenameFrom = false;
      renameFrom = {};
    }
    if (cmd == "NOOP" || cmd == "TYPE") return reply("200 OK");
    if (cmd == "MODE") {
      return reply(toUpperAscii(line) == "S" ? "200 OK" : "504 Unsupported");
    }
    if (cmd == "STRU") {
      return reply(toUpperAscii(line) == "F" ? "200 OK" : "504 Unsupported");
    }
    if (cmd == "SYST") return reply("215 UNIX Type: L8");
    if (cmd == "FEAT") {
      return reply(
          "211-Features:\r\n"
          " EPSV\r\n"
          " PASV\r\n"
          " REST STREAM\r\n"
          " SIZE\r\n"
          " UTF8\r\n"
          "211 End");
    }
    if (cmd == "OPTS") {
      return reply(toUpperAscii(line) == "UTF8 ON"
                       ? "200 UTF8 set to on"
                       : "501 Unsupported option");
    }
    const bool fsResult = handleFsCommand(cmd, line, handled);
    if (handled) return fsResult;
    if (cmd == "REST") {
      uint64_t nextOffset = 0;
      if (!parseNumber(line, kMaxFtpOffset, nextOffset)) {
        offset = 0;
        return reply("501 Invalid offset");
      }
      if (!upload.digest.empty() && upload.compressed && nextOffset != 0) {
        offset = 0;
        return reply("501 Resume unsupported for compressed upload");
      }
      offset = nextOffset;
      return reply("350 Offset set");
    }
    if (cmd == "PASV") {
      const int port = openPassivePort(ip);
      if (!port) return reply("425 No data port");
      in_addr addr{ip};
      std::string host = inet_ntoa(addr);
      std::replace(host.begin(), host.end(), '.', ',');
      return reply("227 Passive (" + host + "," + std::to_string(port / 256) +
                   "," + std::to_string(port % 256) + ")");
    }
    if (cmd == "EPSV") {
      if (line == "2") {
        return reply("522 Network protocol not supported, use (1)");
      }
      if (!line.empty() && line != "1") {
        return reply("501 Invalid EPSV argument");
      }
      const int port = openPassivePort(ip);
      if (!port) return reply("425 No data port");
      return reply("229 Entering Extended Passive Mode (|||" +
                   std::to_string(port) + "|)");
    }
    if (cmd == "LIST" || cmd == "NLST" || cmd == "STOR" || cmd == "RETR") {
      return transfer(cmd, line);
    }
    if (cmd == "SITE") {
      const bool siteResult = handleSite(line, handled);
      if (handled) return siteResult;
    }
    return reply("502 Unsupported");
  }
  void process(uint32_t ip, const std::string& password) {
    preAuthDeadline = SteadyClock::now() + kPreAuthTimeout;
    if (!reply("220 dartbrew-link")) return;
    std::string line;
    char buffer[512];
    while (true) {
      const auto deadline = authenticated
                                ? SteadyClock::now() + kCommandIdleTimeout
                                : preAuthDeadline;
      if (!control.waitUntil(POLLIN, deadline)) return;
      int n = recv(control.fd, buffer, sizeof buffer, 0);
      if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        continue;
      }
      if (n <= 0) return;
      for (int i = 0; i < n; ++i) {
        if (!authenticated && SteadyClock::now() >= preAuthDeadline) return;
        char c = buffer[i];
        if (c == '\n') {
          if (!line.empty() && line.back() == '\r') line.pop_back();
          if (!command(line, ip, password)) return;
          line.clear();
        } else if (!c || line.size() >= 2200) {
          reply("500 Invalid line");
          return;
        } else
          line += c;
      }
    }
  }
};
}  // namespace

void serve(uint32_t address, const std::string& password,
           const std::string& key, const std::string& receipt,
           const std::string& root) {
  VirtualFs fs(root);
  Socket listener;
  if (!listener.listenOn(address, kPort)) {
    status("Listen failed");
    return;
  }
  status(receipt.rfind("interrupted:", 0) == 0
             ? "Listening. Previous run interrupted."
             : "Listening");
  int idle = 0;
  while (running()) {
    // A closed listener stays pollable. Leave serve() so main can release
    // SOC and rebind, even after an address change during a transfer.
    pollfd pending{listener.fd, POLLIN, 0};
    const int ready = poll(&pending, 1, 50);
    if (ready < 0 && errno == EINTR) continue;
    if (ready < 0 || (ready && !(pending.revents & POLLIN))) return;
    if (ready == 0 && ++idle < 20) continue;
    idle = 0;
    if (networkChanged(address)) return;
    if (!ready) continue;
    Session session(fs, key, receipt);
    if (session.control.acceptFrom(listener, session.peer)) {
      session.process(address, password);
    } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR &&
               errno != ECONNABORTED) {
      return;
    }
  }
}
