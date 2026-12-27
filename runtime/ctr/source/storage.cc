#include "storage.h"
#include <cstring>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>
#include <vector>
#if !defined(__3DS__)
#include <fcntl.h>
#endif
namespace ctr {
std::string AppFolder(const char* argv0) {
  static const char kSdmc[] = "sdmc:/";
  if (!argv0 || strncmp(argv0, kSdmc, sizeof(kSdmc) - 1)) return {};
  const char* slash = strrchr(argv0, '/');
  // The SD card root keeps its separator.
  const size_t length = slash - argv0 == sizeof(kSdmc) - 2 ? sizeof(kSdmc) - 1 : slash - argv0;
  return std::string(argv0, length);
}
#if defined(__3DS__)
// Removes everything inside the directory |path|. Entries are read before
// any is removed, so removal cannot disturb the directory iteration.
static bool Empty(const std::string& path) {
  DIR* dir = opendir(path.c_str());
  if (!dir) return false;
  std::vector<std::pair<std::string, bool>> entries;
  bool ok = true;
  for (dirent* entry; (entry = readdir(dir));) {
    if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
    std::string child = path + "/" + entry->d_name;
    struct stat info;
    // devkitARM libsysbase.a does not provide lstat, and FAT32 has no symlinks.
    if (stat(child.c_str(), &info) != 0) {
      ok = false;
      continue;
    }
    entries.emplace_back(child, S_ISDIR(info.st_mode));
  }
  closedir(dir);
  for (const auto& [child, directory] : entries)
    ok = (directory ? Empty(child) && rmdir(child.c_str()) == 0 : unlink(child.c_str()) == 0) && ok;
  return ok;
}
#else
// Removes everything inside the open directory |dir_fd|, taking ownership of
// |dir_fd|. Entries are read before any is removed, so removal cannot disturb
// the directory iteration.
static bool EmptyFd(int dir_fd) {
  DIR* dir = fdopendir(dir_fd);
  if (!dir) {
    close(dir_fd);
    return false;
  }
  const int fd = dirfd(dir);
  std::vector<std::pair<std::string, bool>> entries;
  bool ok = true;
  for (dirent* entry; (entry = readdir(dir));) {
    if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
    struct stat info;
    if (fstatat(fd, entry->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
      ok = false;
      continue;
    }
    entries.emplace_back(entry->d_name, S_ISDIR(info.st_mode));
  }
  for (const auto& [name, directory] : entries) {
    if (directory) {
      const int child_fd = openat(fd, name.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
      if (child_fd < 0) {
        ok = false;
      } else {
        ok = EmptyFd(child_fd) && unlinkat(fd, name.c_str(), AT_REMOVEDIR) == 0 && ok;
      }
    } else {
      ok = unlinkat(fd, name.c_str(), 0) == 0 && ok;
    }
  }
  closedir(dir);
  return ok;
}
static bool Empty(const std::string& path) {
  const int fd = open(path.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
  if (fd < 0) return false;
  return EmptyFd(fd);
}
#endif
bool ClearDirectory(const std::string& path) {
  if (path.empty()) return false;
  // Create the parents first: everything up to each separator after a device
  // prefix's root, and strip trailing slashes so POSIX lstat/O_NOFOLLOW check
  // the symlink entry itself rather than resolving it as a directory.
  const size_t device = path.find(":/");
  const size_t root =
      device == std::string::npos ? (path[0] == '/' ? 1 : 0) : device + 2;
  std::string target = path;
  while (target.size() > root && target.back() == '/') target.pop_back();
  for (size_t at = target.find('/', root); at != std::string::npos;
       at = target.find('/', at + 1)) {
    mkdir(target.substr(0, at).c_str(), 0777);
  }
  if (mkdir(target.c_str(), 0777) != 0) {
    struct stat info;
#if defined(__3DS__)
    if (stat(target.c_str(), &info) != 0 || !S_ISDIR(info.st_mode)) return false;
#else
    if (lstat(target.c_str(), &info) != 0 || !S_ISDIR(info.st_mode)) return false;
#endif
  }
  return Empty(target);
}
}
