#include "storage.h"
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <dirent.h>
#include <filesystem>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

static bool Exists(const std::string& path) {
  struct stat info;
  return stat(path.c_str(), &info) == 0;
}
static int Entries(const std::string& path) {
  DIR* dir = opendir(path.c_str());
  assert(dir);
  int count = 0;
  for (dirent* entry; (entry = readdir(dir));)
    if (std::string(entry->d_name) != "." && std::string(entry->d_name) != "..") ++count;
  closedir(dir);
  return count;
}
struct TempDirGuard {
  std::filesystem::path path;
  explicit TempDirGuard(const char* tmpl) {
    std::string buf(tmpl);
    char* created = mkdtemp(buf.data());
    assert(created != nullptr);
    path = created;
  }
  ~TempDirGuard() {
    std::error_code ec;
    std::filesystem::remove_all(path, ec);
  }
};

int main() {
  // Directory.current starts in the folder of the application file.
  assert(ctr::AppFolder("sdmc:/3ds/hello.3dsx") == "sdmc:/3ds");
  assert(ctr::AppFolder("sdmc:/apps/demo/demo.3dsx") == "sdmc:/apps/demo");
  assert(ctr::AppFolder("sdmc:/hello.3dsx") == "sdmc:/");
  assert(ctr::AppFolder("sdmc:/") == "sdmc:/");
  assert(ctr::AppFolder("sdmc://3ds/hello.3dsx") == "sdmc://3ds");
  assert(ctr::AppFolder("sdmc:/3ds/") == "sdmc:/3ds");
  assert(ctr::AppFolder("sdmc:relative.3dsx").empty());
  assert(ctr::AppFolder("SDMC:/3ds/hello.3dsx").empty());
  assert(ctr::AppFolder("3dslink:/hello.3dsx").empty());
  assert(ctr::AppFolder("").empty());
  assert(ctr::AppFolder(nullptr).empty());

  // The temporary directory and its parents are created, then emptied at
  // every start.
  TempDirGuard base("/tmp/ctr-storage-XXXXXX");
  const std::string base_dir = base.path.string();
  const std::string temp = base_dir + "/dartbrew/tmp";
  assert(ctr::ClearDirectory(temp));
  assert(Exists(temp) && Entries(temp) == 0);
  assert(mkdir((temp + "/nested").c_str(), 0777) == 0);
  FILE* file = fopen((temp + "/nested/file.txt").c_str(), "w");
  assert(file && fputs("x", file) >= 0 && fclose(file) == 0);
  file = fopen((temp + "/top.txt").c_str(), "w");
  assert(file && fclose(file) == 0);
  assert(ctr::ClearDirectory(temp));
  assert(Exists(temp) && Entries(temp) == 0);

  // Symlinked subdirectories are unlinked without deleting their targets.
  const std::string outside = base_dir + "/outside";
  const std::string outside_file = outside + "/keep.txt";
  const std::string link = temp + "/link";
  assert(mkdir(outside.c_str(), 0777) == 0);
  file = fopen(outside_file.c_str(), "w");
  assert(file && fputs("keep", file) >= 0 && fclose(file) == 0);
  assert(symlink(outside.c_str(), link.c_str()) == 0);
  assert(ctr::ClearDirectory(temp));
  assert(Exists(temp) && Entries(temp) == 0);
  struct stat link_info;
  assert(lstat(link.c_str(), &link_info) != 0);
  assert(Exists(outside_file));

  // ClearDirectory fails when the target path is a symlink to a directory
  // (with or without a trailing slash) and leaves its target untouched.
  const std::string top_link = base_dir + "/top-link";
  assert(symlink(outside.c_str(), top_link.c_str()) == 0);
  assert(!ctr::ClearDirectory(top_link));
  assert(!ctr::ClearDirectory(top_link + "/"));
  assert(lstat(top_link.c_str(), &link_info) == 0 && S_ISLNK(link_info.st_mode));
  assert(Exists(outside_file));
  assert(Entries(outside) == 1);
  assert(!ctr::ClearDirectory(""));

  // ClearDirectory fails when the target path is a regular file (with or
  // without a trailing slash) and leaves the file intact.
  const std::string regular = base_dir + "/regular.txt";
  file = fopen(regular.c_str(), "w");
  assert(file && fputs("data", file) >= 0 && fclose(file) == 0);
  assert(!ctr::ClearDirectory(regular));
  assert(!ctr::ClearDirectory(regular + "/"));
  assert(Exists(regular));
  file = fopen(regular.c_str(), "r");
  assert(file);
  char content[8] = {};
  assert(fread(content, 1, sizeof(content), file) == 4);
  assert(std::string(content, 4) == "data");
  assert(fclose(file) == 0);
}
