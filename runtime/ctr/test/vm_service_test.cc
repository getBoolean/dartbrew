#include "vm_service.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>
#include "kernel_loader.h"

namespace fs = std::filesystem;

namespace {
struct TempDir {
  fs::path path;
  TempDir() {
    std::string tmpl = "/tmp/ctr-vm-service-test-XXXXXX";
    char* created = mkdtemp(tmpl.data());
    assert(created != nullptr);
    path = created;
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

void WriteBytes(const fs::path& path, const std::vector<uint8_t>& bytes) {
  fs::create_directories(path.parent_path());
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  assert(out);
  out.write(reinterpret_cast<const char*>(bytes.data()),
            static_cast<std::streamsize>(bytes.size()));
  assert(out.good());
}

std::vector<uint8_t> FakeKernel(size_t size = 80) {
  std::vector<uint8_t> bytes(size, 0x11);
  bytes[0] = 0x90;
  bytes[1] = 0xAB;
  bytes[2] = 0xCD;
  bytes[3] = 0xEF;
  return bytes;
}

void PathValidation() {
  std::string canonical;
  std::string error;

  assert(ctr::ValidateRestartKernelPath(
      "sdmc:/dartbrew/tmp", "sdmc:/dartbrew/tmp/reload_1/app.dill", &canonical,
      &error));
  assert(canonical == "sdmc:/dartbrew/tmp/reload_1/app.dill");

  assert(ctr::ValidateRestartKernelPath("/tmp/root/", "/tmp/root/a.dill",
                                        &canonical, &error));
  assert(canonical == "/tmp/root/a.dill");

  // Reject empty or NUL-containing inputs.
  std::string with_nul = "/tmp/root/a.dill";
  with_nul.push_back('\0');
  with_nul += "x";
  assert(!ctr::ValidateRestartKernelPath("", "/a.dill", &canonical, &error));
  assert(!ctr::ValidateRestartKernelPath("/tmp/root", "", &canonical, &error));
  assert(!ctr::ValidateRestartKernelPath("/tmp/root", with_nul, &canonical,
                                         &error));
  std::string root_nul = "/tmp/root";
  root_nul.push_back('\0');
  assert(!ctr::ValidateRestartKernelPath(root_nul, "/tmp/root/a.dill",
                                         &canonical, &error));

  // Reject escaping prefix, equality, traversal, empty segments, backslash.
  const char* bad_paths[] = {
      "/tmp/root",
      "/tmp/root/",
      "/tmp/root2/a.dill",
      "/tmp/other/a.dill",
      "/tmp/root/../other/a.dill",
      "/tmp/root/sub/../a.dill",
      "/tmp/root/./a.dill",
      "/tmp/root//a.dill",
      "/tmp/root/sub/",
      "/tmp/root/sub\\a.dill",
      "relative/a.dill",
  };
  for (const char* bad : bad_paths) {
    assert(!ctr::ValidateRestartKernelPath("/tmp/root", bad, &canonical,
                                           &error));
  }
}

void KernelLoading() {
  TempDir root;
  TempDir outside;
  const fs::path valid_file = root.path / "gen1" / "app.dill";
  const auto valid_bytes = FakeKernel(128);
  WriteBytes(valid_file, valid_bytes);

  std::shared_ptr<const ctr::KernelBuffer> buffer;
  std::string error;
  assert(ctr::LoadRestartKernelFile(root.path.string(), valid_file.string(),
                                    &buffer, &error));
  assert(buffer && buffer->size == static_cast<intptr_t>(valid_bytes.size()));
  assert(std::equal(valid_bytes.begin(), valid_bytes.end(),
                    buffer->bytes.get()));

  // Missing file and directory fail.
  assert(!ctr::LoadRestartKernelFile(
      root.path.string(), (root.path / "missing.dill").string(), &buffer,
      &error));
  assert(!ctr::LoadRestartKernelFile(
      root.path.string(), (root.path / "gen1").string(), &buffer, &error));

  // Outside file rejected even if requested directly.
  const fs::path outside_file = outside.path / "evil.dill";
  WriteBytes(outside_file, valid_bytes);
  assert(!ctr::LoadRestartKernelFile(root.path.string(), outside_file.string(),
                                     &buffer, &error));

  // Symlink leaf inside root rejected.
  const fs::path link_leaf = root.path / "link.dill";
  fs::create_symlink(outside_file, link_leaf);
  assert(!ctr::LoadRestartKernelFile(root.path.string(), link_leaf.string(),
                                     &buffer, &error));

  // Symlink intermediate directory inside root rejected.
  const fs::path link_dir = root.path / "linkdir";
  fs::create_symlink(outside.path, link_dir);
  assert(!ctr::LoadRestartKernelFile(
      root.path.string(), (link_dir / "evil.dill").string(), &buffer, &error));

  // Invalid magic and too-small file rejected.
  const fs::path bad_magic = root.path / "bad.dill";
  WriteBytes(bad_magic, {0x01, 0x02, 0x03, 0x04, 0x05});
  assert(!ctr::LoadRestartKernelFile(root.path.string(), bad_magic.string(),
                                     &buffer, &error));
  const fs::path tiny = root.path / "tiny.dill";
  WriteBytes(tiny, {0x90, 0xAB, 0xCD});
  assert(!ctr::LoadRestartKernelFile(root.path.string(), tiny.string(), &buffer,
                                     &error));

  // Oversize (> 16 MiB) sparse file rejected.
  const fs::path huge = root.path / "huge.dill";
  {
    const int fd = open(huge.c_str(), O_CREAT | O_RDWR, 0600);
    assert(fd >= 0);
    assert(ftruncate(fd, ctr::kMaxExternalKernelBytes + 1) == 0);
    close(fd);
  }
  assert(!ctr::LoadRestartKernelFile(root.path.string(), huge.string(), &buffer,
                                     &error));
}

void ContextInstallAndClear() {
  assert(ctr::CurrentVmServiceContext() == nullptr);
  ctr::VmServiceContext ctx;
  ctx.temp_root = "/tmp/example";
  ctr::InstallVmServiceContext(&ctx);
  assert(ctr::CurrentVmServiceContext() == &ctx);
  ctr::InstallVmServiceContext(nullptr);
  assert(ctr::CurrentVmServiceContext() == nullptr);
}
}  // namespace

int main() {
  PathValidation();
  KernelLoading();
  ContextInstallAndClear();
}
