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
#include <cstdio>
#include <cstring>
#include <memory>

#include "link.h"

namespace {
using SteadyClock = std::chrono::steady_clock;

constexpr uint64_t kMaxFileBytes = 128 * 1024 * 1024;
constexpr uint64_t kFreeSpaceReserve = 1024 * 1024;
constexpr auto kPreAuthTimeout = std::chrono::seconds(5);
constexpr auto kTransferTimeout = std::chrono::seconds(15);
constexpr auto kCommandIdleTimeout = std::chrono::seconds(120);
constexpr auto kFinalReplyWait = std::chrono::seconds(2);
constexpr char kRuntimeLogName[] = "ctr-runtime.log";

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

bool safe(const std::string& name) {
  return !name.empty() && name.size() <= 96 && name.front() != '.' &&
         name.back() != '.' && name.find("..") == std::string::npos &&
         name.find_first_not_of(
             "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
             ".") == std::string::npos;
}

bool resolveReadPath(const std::string& name, std::string& out) {
  if (!safe(name)) return false;
#ifdef __3DS__
  if (name == kRuntimeLogName) {
    out = std::string("sdmc:/") + kRuntimeLogName;
    return true;
  }
#endif
  out = name;
  return true;
}

int64_t length(const std::string& name) {
  struct stat s {};
  return stat(name.c_str(), &s) == 0 && S_ISREG(s.st_mode) ? s.st_size : -1;
}

bool number(const std::string& value, uint64_t& out) {
  if (value.empty() || value.size() > 9 ||
      value.find_first_not_of("0123456789") != std::string::npos)
    return false;
  out = strtoul(value.c_str(), nullptr, 10);
  return out <= kMaxFileBytes;
}

std::string take(std::string& line) {
  auto pos = line.find(' ');
  std::string first = line.substr(0, pos);
  line.erase(0, pos == std::string::npos ? pos : pos + 1);
  return first;
}

// A matching digest proves that the transfer was intact. Check the 3DSX
// layout separately so truncated or impossible images never reach hb:ldr.
// Both devkitARM and dartbrew emit little-endian words on these hosts.
bool validImage(const std::string& name, int64_t bytes) {
  if (bytes < 32 || bytes > static_cast<int64_t>(kMaxFileBytes)) return false;
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(name.c_str(), "rb"),
                                               fclose);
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

struct Upload {
  std::string digest;
  uint64_t size = 0;
  std::string partial() const { return digest + ".part"; }
  std::string target() const { return digest + ".3dsx"; }
};

struct Session {
  const std::string& key;
  const std::string& receipt;
  std::string nonce;
  Session(const std::string& key, const std::string& receipt)
      : key(key), receipt(receipt) {}
  bool matches(const std::string& message, const std::string& tag) const {
    if (nonce.empty() || key.size() != 32 || tag.size() != 64) return false;
    std::string expected = mac(key, nonce + " " + message);
    return expected.size() == tag.size() && equalConstantTime(expected, tag);
  }
  Socket control, passive;
  sockaddr_in peer{};
  Upload upload;
  uint64_t offset = 0;
  SteadyClock::time_point preAuthDeadline{};
  bool userSeen = false, user = false, authenticated = false;
  bool reply(const std::string& message) {
    const auto deadline = authenticated
                              ? SteadyClock::now() + kTransferTimeout
                              : preAuthDeadline;
    return control.writeAll(message + "\r\n", deadline);
  }

  bool prepare(std::string arg) {
    upload = {};
    offset = 0;
    std::string hash = take(arg);
    uint64_t size;
    if (hash.size() != 64 ||
        hash.find_first_not_of("0123456789abcdef") != std::string::npos ||
        !number(arg, size) || size < 32)
      return reply("501 Invalid digest or size");
    Upload next{hash, size};
    if (length(next.target()) >= 0) {
      if (length(next.target()) != static_cast<int64_t>(size) ||
          !validImage(next.target(), size) || sha256(next.target()) != hash)
        return reply("550 Corrupt destination");
      return reply("200 ready");
    }
    uint64_t present = std::max<int64_t>(0, length(next.partial()));
    if (present > size) return reply("550 Partial too large");
    if (freeBytes() < size - present + kFreeSpaceReserve)
      return reply("452 Insufficient SD space");
    upload = next;
    status("Upload " + std::to_string(present) + " / " + std::to_string(size) +
           " bytes");
    return reply("200 " + std::to_string(present));
  }
  bool commit() {
    if (upload.digest.empty() ||
        length(upload.partial()) != static_cast<int64_t>(upload.size))
      return reply("550 Incomplete");
    status("Checking SD copy...");
    const std::string actual = sha256(upload.partial());
    if (actual.empty()) return reply("451 Cannot read SD copy");
    if (actual != upload.digest || !validImage(upload.partial(), upload.size)) {
      remove(upload.partial().c_str());
      return reply("550 Invalid header or digest");
    }
    if (length(upload.target()) >= 0 ||
        rename(upload.partial().c_str(), upload.target().c_str()))
      return reply("550 Cannot publish");
    upload = {};
    status("Verified and saved.");
    return reply("200 ready");
  }
  bool run(std::string arg) {
    if (!nonce.empty()) {
      std::string tag = take(arg);
      if (!matches("RUN " + arg, tag))
        return reply("550 Invalid launch signature");
    }
    std::string hash = take(arg);
    std::string name = hash + ".3dsx";
    if (hash.size() != 64 || !safe(hash) || !validImage(name, length(name)) ||
        sha256(name) != hash)
      return reply("550 Unverified app");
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
    if (!value.empty() || !request.encode(block))
      return reply("501 Invalid or oversized argv");
    if (nonce.empty() && !approve(inet_ntoa(peer.sin_addr), hash, request.args))
      return reply("550 Launch declined");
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
  bool list(Socket& data, bool names) {
    auto closeDir = [](DIR* dir) { closedir(dir); };
    std::unique_ptr<DIR, decltype(closeDir)> dir(opendir("."), closeDir);
    if (!dir) return false;
    while (auto entry = readdir(dir.get())) {
      std::string name = entry->d_name;
      if (!safe(name)) continue;
      auto n = length(name);
      if (n < 0) continue;
      std::string prefix = names ? ""
                                 : "-rw------- 1 link link " +
                                       std::to_string(n) + " Jan 01  2000 ";
      if (!data.writeAll(prefix + name + "\r\n")) return false;
    }
    return true;
  }
  bool copy(Socket& data, std::string name, bool store) {
    static char buffer[16384];
    bool app = store && !upload.digest.empty();
    if (!safe(name)) return false;
    if (store && name == kRuntimeLogName) return false;
    if (app) {
      if (name != upload.partial() ||
          static_cast<int64_t>(offset) != std::max<int64_t>(0, length(name)))
        return false;
    } else if (store && (offset || length(name) >= 0 || name.size() >= 64)) {
      return false;
    }
    std::string target = name;
    if (!store && !resolveReadPath(name, target)) return false;
    std::string path = store && !app ? ".incoming" : target;
    FILE* file = fopen(path.c_str(), store ? (offset ? "ab" : "wb") : "rb");
    if (!file) return false;
    bool ok = store || !fseek(file, static_cast<long>(offset), SEEK_SET);
    uint64_t total = offset;
    uint64_t max = app ? upload.size : kMaxFileBytes;
    if (store) {
      auto space = freeBytes();
      max = std::min(
          max,
          total + (space > kFreeSpaceReserve ? space - kFreeSpaceReserve : 0));
    }
    const auto readDeadline = SteadyClock::now() + kTransferTimeout;
    auto chunkDeadline = readDeadline;
    while (ok) {
      if (store) {
        if (!data.waitUntil(POLLIN, chunkDeadline)) {
          ok = false;
          break;
        }
        int n = recv(data.fd, buffer, sizeof buffer, 0);
        if (n < 0 &&
            (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
          continue;
        }
        if (n == 0) break;
        if (n < 0 || total + static_cast<uint64_t>(n) > max ||
            fwrite(buffer, 1, n, file) != static_cast<size_t>(n)) {
          ok = false;
          break;
        }
        chunkDeadline = SteadyClock::now() + kTransferTimeout;
        total += n;
        if (app && (total >> 20) != ((total - n) >> 20))
          status(std::to_string(total >> 20) + " MiB received");
      } else {
        size_t n = fread(buffer, 1, sizeof buffer, file);
        if (!n) {
          ok = !ferror(file);
          break;
        }
        ok = data.writeAll(buffer, n);
      }
    }
    ok = fclose(file) == 0 && ok;
    if (app)
      status(ok && total == upload.size ? "Received." : "Upload interrupted.");
    if (store && !app) {
      if (ok && !rename(path.c_str(), name.c_str())) return true;
      remove(path.c_str());
      return false;
    }
    return ok && (!app || total == upload.size);
  }
  bool transfer(const std::string& cmd, const std::string& arg) {
    Socket data;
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
    if (!connected) return reply("425 Open passive connection");
    if (!reply("150 Transferring")) return false;
    bool ok = (cmd == "LIST" || cmd == "NLST") ? list(data, cmd == "NLST")
                                               : copy(data, arg, cmd == "STOR");
    if (ok && cmd != "STOR") ok = data.finishDownload();
    offset = 0;
    data.reset();
    return reply(ok ? "226 Complete" : "426 Transfer failed");
  }
  bool command(std::string line, uint32_t ip, const std::string& password) {
    auto cmd = take(line);
    if (cmd == "QUIT") {
      reply("221 Bye");
      return false;
    }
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
        const std::string serverTag =
            mac(key, line + " " + nonce + " SERVER");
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
      if (!user ||
          (nonce.empty() ? !equalConstantTime(line, password)
                         : !matches("LOGIN", line))) {
        reply("530 Login failed");
        sleep(1);
        return false;
      }
      authenticated = true;
      return reply("230 Welcome");
    }
    if (!authenticated) return reply("530 Login first");
    if (cmd == "NOOP" || cmd == "TYPE") return reply("200 OK");
    if (cmd == "SYST") return reply("215 UNIX Type: L8");
    if (cmd == "PWD") return reply("257 \"/\"");
    if (cmd == "CWD" && (line == "/" || line == ".")) return reply("250 Inbox");
    if (cmd == "SIZE") {
      std::string target;
      if (resolveReadPath(line, target) && length(target) >= 0)
        return reply("213 " + std::to_string(length(target)));
      return reply("550 Unavailable");
    }
    if (cmd == "DELE") {
      if (safe(line) && !remove(line.c_str())) return reply("250 Removed");
      return reply("550 Unavailable");
    }
    if (cmd == "REST" && number(line, offset)) return reply("350 Offset set");
    if (cmd == "PASV") {
      for (int port = kPort + 1; port <= kPort + kPassivePortCount; port++) {
        if (!passive.listenOn(ip, port)) continue;
        in_addr addr{ip};
        std::string host = inet_ntoa(addr);
        std::replace(host.begin(), host.end(), '.', ',');
        return reply("227 Passive (" + host + "," + std::to_string(port / 256) +
                     "," + std::to_string(port % 256) + ")");
      }
      passive.reset();
      return reply("425 No data port");
    }
    if (cmd == "LIST" || cmd == "NLST" || cmd == "STOR" || cmd == "RETR")
      return transfer(cmd, line);
    if (cmd == "SITE") {
      auto op = take(line);
      if (op == "LAST") {
        if (nonce.empty()) return reply("200 " + receipt);
        const std::string tag = mac(key, nonce + " LAST " + receipt);
        if (tag.size() != 64) return reply("451 Signing failed");
        return reply(receipt.empty() ? "200 " + tag
                                     : "200 " + tag + " " + receipt);
      }
      if (op == "FREE") return reply("200 " + std::to_string(freeBytes()));
      if (op == "PUT") return prepare(line);
      if (op == "COMMIT") return commit();
      if (op == "RUN") return run(line);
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
           const std::string& key, const std::string& receipt) {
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
    Session session(key, receipt);
    if (session.control.acceptFrom(listener, session.peer)) {
      session.process(address, password);
    } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR &&
               errno != ECONNABORTED) {
      return;
    }
  }
}
