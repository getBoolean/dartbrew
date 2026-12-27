#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "fs_path.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <string_view>
#include <vector>

namespace {
constexpr size_t kMaxRawPathBytes = 1024;
constexpr size_t kMaxSegmentBytes = 255;
constexpr size_t kMaxVirtualPathBytes = 512;

char asciiLower(char c) {
  return (c >= 'A' && c <= 'Z') ? static_cast<char>(c + ('a' - 'A')) : c;
}

bool iequals(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i) {
    if (asciiLower(a[i]) != asciiLower(b[i])) return false;
  }
  return true;
}

bool isForbiddenChar(unsigned char c) {
  if (c < 0x20 || c == 0x7f) return true;
  switch (c) {
    case '\\':
    case ':':
    case '*':
    case '?':
    case '"':
    case '<':
    case '>':
    case '|':
      return true;
    default:
      return false;
  }
}

bool appendSegments(const std::string& input, bool validate,
                    std::vector<std::string>& out) {
  size_t pos = 0;
  while (pos < input.size()) {
    while (pos < input.size() && input[pos] == '/') ++pos;
    if (pos >= input.size()) break;
    size_t end = input.find('/', pos);
    if (end == std::string::npos) end = input.size();
    const std::string seg = input.substr(pos, end - pos);
    pos = end;
    if (seg == ".") continue;
    if (seg == "..") {
      if (out.empty()) return false;
      out.pop_back();
      continue;
    }
    if (validate) {
      if (seg.size() > kMaxSegmentBytes) return false;
      if (seg.back() == '.' || seg.back() == ' ') return false;
    }
    out.push_back(seg);
  }
  return true;
}

std::string joinVirtual(const std::vector<std::string>& segments) {
  if (segments.empty()) return "/";
  std::string out;
  for (const auto& seg : segments) {
    out.push_back('/');
    out.append(seg);
  }
  return out;
}

bool isFlatSegment(const std::string& name) {
  if (name.empty() || name.size() > kMaxSegmentBytes) return false;
  if (name == "." || name == "..") return false;
  if (name.back() == '.' || name.back() == ' ') return false;
  for (unsigned char c : name) {
    if (c == '/' || isForbiddenChar(c)) return false;
  }
  return true;
}

}  // namespace

std::string joinNative(const std::string& parent, const std::string& leaf) {
  if (parent.empty()) return leaf;
  return parent.back() == '/' ? parent + leaf : parent + "/" + leaf;
}

int statEntry(const std::string& nativePath, struct stat& st) {
#ifdef __3DS__
  return stat(nativePath.c_str(), &st);
#else
  return lstat(nativePath.c_str(), &st);
#endif
}

FILE* openRegularFile(const std::string& nativePath, bool writable,
                      struct stat& st) {
#ifdef __3DS__
  if (stat(nativePath.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) {
    return nullptr;
  }
  return fopen(nativePath.c_str(), writable ? "r+b" : "rb");
#else
  const int flags = (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK;
  const int fd = open(nativePath.c_str(), flags);
  if (fd < 0) return nullptr;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
    close(fd);
    return nullptr;
  }
  FILE* file = fdopen(fd, writable ? "r+b" : "rb");
  if (!file) close(fd);
  return file;
#endif
}

FILE* openUploadPartial(const std::string& nativePath, bool append) {
#ifdef __3DS__
  return fopen(nativePath.c_str(), append ? "ab" : "wb");
#else
  const int flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK |
                    (append ? O_APPEND : O_TRUNC);
  const int fd = open(nativePath.c_str(), flags, 0600);
  if (fd < 0) return nullptr;
  struct stat st {};
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
    close(fd);
    return nullptr;
  }
  FILE* file = fdopen(fd, append ? "ab" : "wb");
  if (!file) close(fd);
  return file;
#endif
}

FILE* openTempWriteStream(const std::string& parentNative,
                          const std::string& avoidLeaf, uint32_t& counter,
                          std::string& tempNative) {
  for (int attempt = 0; attempt < 64; ++attempt) {
    const std::string leaf = ".dartbrew-tmp." + std::to_string(++counter);
    if (!avoidLeaf.empty() && iequals(leaf, avoidLeaf)) continue;
    tempNative = joinNative(parentNative, leaf);
#ifdef __3DS__
    struct stat st {};
    if (stat(tempNative.c_str(), &st) == 0) continue;
    FILE* file = fopen(tempNative.c_str(), "wb");
    if (file) return file;
    return nullptr;
#else
    const int fd = open(tempNative.c_str(),
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK,
                        0600);
    if (fd < 0) {
      if (errno == EEXIST) continue;
      return nullptr;
    }
    FILE* file = fdopen(fd, "wb");
    if (!file) {
      close(fd);
      unlink(tempNative.c_str());
      return nullptr;
    }
    return file;
#endif
  }
  return nullptr;
}

bool replaceFileOverwriteSafe(const std::string& srcNative,
                              const std::string& dstNative,
                              const std::string& parentNative,
                              uint32_t& counter) {
  if (rename(srcNative.c_str(), dstNative.c_str()) == 0) return true;
#ifdef __3DS__
  struct stat st {};
  if (stat(dstNative.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) return false;
  std::string backupNative;
  for (int attempt = 0; attempt < 64; ++attempt) {
    backupNative =
        joinNative(parentNative, ".dartbrew-bak." + std::to_string(++counter));
    struct stat bakSt {};
    if (stat(backupNative.c_str(), &bakSt) != 0) break;
    backupNative.clear();
  }
  if (backupNative.empty()) return false;
  if (rename(dstNative.c_str(), backupNative.c_str()) != 0) return false;
  if (rename(srcNative.c_str(), dstNative.c_str()) == 0) {
    unlink(backupNative.c_str());
    return true;
  }
  rename(backupNative.c_str(), dstNative.c_str());
  return false;
#else
  (void)parentNative;
  (void)counter;
  return false;
#endif
}

VirtualFs::VirtualFs(std::string root) : root_(std::move(root)) {
  while (root_.size() > 1 && root_.back() == '/') {
    root_.pop_back();
  }
}

std::string VirtualFs::toNative(const std::string& virtualPath) const {
  if (virtualPath == "/") {
    return (!root_.empty() && root_.back() == ':') ? root_ + "/" : root_;
  }
  if (root_ == "/") return virtualPath;
  return root_ + virtualPath;
}

bool VirtualFs::isForbiddenVirtual(const std::string& virtualPath) {
  std::vector<std::string> segments;
  if (!appendSegments(virtualPath, false, segments)) return true;
  if (segments.size() >= 2 && iequals(segments[0], "3ds") &&
      segments[1].find('~') != std::string::npos) {
    return true;
  }
  if (segments.size() >= 3 && iequals(segments[0], "3ds") &&
      iequals(segments[1], "dartbrew-link")) {
    if (segments[2].find('~') != std::string::npos) return true;
    if (iequals(segments[2], "pair.key")) return true;
  }
  return false;
}

bool VirtualFs::isProtectedDir(const std::string& virtualPath) {
  std::vector<std::string> segments;
  if (!appendSegments(virtualPath, false, segments)) return true;
  if (segments.empty()) return true;
  if (segments.size() == 1 && iequals(segments[0], "3ds")) return true;
  if (segments.size() == 2 && iequals(segments[0], "3ds") &&
      iequals(segments[1], "dartbrew-link")) {
    return true;
  }
  if (segments.size() == 3 && iequals(segments[0], "3ds") &&
      iequals(segments[1], "dartbrew-link") && iequals(segments[2], "files")) {
    return true;
  }
  return false;
}

bool VirtualFs::isSameVirtualCaseInsensitive(const std::string& a,
                                             const std::string& b) {
  std::vector<std::string> segA;
  std::vector<std::string> segB;
  if (!appendSegments(a, false, segA) || !appendSegments(b, false, segB)) {
    return false;
  }
  if (segA.size() != segB.size()) return false;
  for (size_t i = 0; i < segA.size(); ++i) {
    if (!iequals(segA[i], segB[i])) return false;
  }
  return true;
}

bool VirtualFs::isDescendantOrEqual(const std::string& path,
                                    const std::string& ancestor) {
  std::vector<std::string> pathSegs;
  std::vector<std::string> ancSegs;
  if (!appendSegments(path, false, pathSegs) ||
      !appendSegments(ancestor, false, ancSegs)) {
    return false;
  }
  if (ancSegs.size() > pathSegs.size()) return false;
  for (size_t i = 0; i < ancSegs.size(); ++i) {
#ifdef __3DS__
    if (!iequals(pathSegs[i], ancSegs[i])) return false;
#else
    if (pathSegs[i] != ancSegs[i]) return false;
#endif
  }
  return true;
}

std::string VirtualFs::baseName(const std::string& virtualPath) {
  if (virtualPath == "/") return "/";
  const auto slash = virtualPath.rfind('/');
  return slash == std::string::npos ? virtualPath
                                    : virtualPath.substr(slash + 1);
}

std::string VirtualFs::parentVirtual(const std::string& virtualPath) {
  if (virtualPath.empty() || virtualPath == "/") return "/";
  const auto slash = virtualPath.rfind('/');
  if (slash == std::string::npos || slash == 0) return "/";
  return virtualPath.substr(0, slash);
}

bool VirtualFs::resolve(const std::string& cwd, const std::string& rawArg,
                        ResolvedPath& out) const {
  if (rawArg.empty() || rawArg.size() > kMaxRawPathBytes) return false;
  for (unsigned char c : rawArg) {
    if (isForbiddenChar(c)) return false;
  }
  std::vector<std::string> segments;
  if (rawArg.front() != '/') {
    if (!appendSegments(cwd, true, segments)) return false;
  }
  if (!appendSegments(rawArg, true, segments)) return false;
  const std::string virtualPath = joinVirtual(segments);
  if (virtualPath.size() > kMaxVirtualPathBytes) return false;
  if (isForbiddenVirtual(virtualPath)) return false;
  out.virtualPath = virtualPath;
  out.nativePath = toNative(virtualPath);
  return true;
}

ResolvedPath VirtualFs::parentOf(const ResolvedPath& path) const {
  const std::string parent = parentVirtual(path.virtualPath);
  return {parent, toNative(parent)};
}

bool VirtualFs::resolveInbox(const std::string& filename,
                             ResolvedPath& out) const {
  if (!isFlatSegment(filename)) return false;
  const std::string virtualPath = "/3ds/dartbrew-link/files/" + filename;
  if (virtualPath.size() > kMaxVirtualPathBytes ||
      isForbiddenVirtual(virtualPath)) {
    return false;
  }
  out.virtualPath = virtualPath;
  out.nativePath = toNative(virtualPath);
  return true;
}

bool VirtualFs::verifyNoSymlinks(const ResolvedPath& path,
                                 bool allowMissingLeaf) const {
#ifdef __3DS__
  (void)path;
  (void)allowMissingLeaf;
  return true;
#else
  struct stat st {};
  if (lstat(root_.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) return false;
  std::vector<std::string> segments;
  if (!appendSegments(path.virtualPath, true, segments)) return false;
  std::string current = (root_ == "/") ? "" : root_;
  for (size_t i = 0; i < segments.size(); ++i) {
    current.push_back('/');
    current.append(segments[i]);
    if (lstat(current.c_str(), &st) != 0) {
      if (errno == ENOENT && allowMissingLeaf && i + 1 == segments.size()) {
        return true;
      }
      return false;
    }
    if (S_ISLNK(st.st_mode)) return false;
    if (i + 1 < segments.size() && !S_ISDIR(st.st_mode)) return false;
  }
  return true;
#endif
}
