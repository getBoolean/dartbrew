#pragma once
#include <sys/stat.h>

#include <cstdint>
#include <cstdio>
#include <string>

struct ResolvedPath {
  std::string virtualPath;
  std::string nativePath;
};

std::string joinNative(const std::string& parent, const std::string& leaf);
int statEntry(const std::string& nativePath, struct stat& st);
FILE* openRegularFile(const std::string& nativePath, bool writable,
                      struct stat& st);
FILE* openUploadPartial(const std::string& nativePath, bool append);
FILE* openTempWriteStream(const std::string& parentNative,
                          const std::string& avoidLeaf, uint32_t& counter,
                          std::string& tempNative);
bool replaceFileOverwriteSafe(const std::string& srcNative,
                              const std::string& dstNative,
                              const std::string& parentNative,
                              uint32_t& counter);

class VirtualFs {
 public:
  explicit VirtualFs(std::string root);

  bool resolve(const std::string& cwd, const std::string& rawArg,
               ResolvedPath& out) const;
  ResolvedPath parentOf(const ResolvedPath& path) const;
  bool resolveInbox(const std::string& filename, ResolvedPath& out) const;
  bool verifyNoSymlinks(const ResolvedPath& path, bool allowMissingLeaf) const;

  static bool isForbiddenVirtual(const std::string& virtualPath);
  static bool isProtectedDir(const std::string& virtualPath);
  static bool isSameVirtualCaseInsensitive(const std::string& a,
                                           const std::string& b);
  static bool isDescendantOrEqual(const std::string& path,
                                  const std::string& ancestor);
  static std::string baseName(const std::string& virtualPath);
  static std::string parentVirtual(const std::string& virtualPath);

 private:
  std::string toNative(const std::string& virtualPath) const;
  std::string root_;
};
