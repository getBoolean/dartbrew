#include "kernel_loader.h"

#include <unistd.h>

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

void WriteBytes(const std::string& path, const uint8_t* data, size_t size) {
  FILE* file = std::fopen(path.c_str(), "wb");
  assert(file != nullptr);
  if (size > 0) assert(std::fwrite(data, 1, size, file) == size);
  assert(std::fclose(file) == 0);
}

void TestSha256Vectors() {
  assert(ctr::Sha256Hex(nullptr, 0) ==
         "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  assert(ctr::Sha256Hex(nullptr, 10) == ctr::Sha256Hex(nullptr, 0));
  const uint8_t empty[] = {0};
  assert(ctr::Sha256Hex(empty, 0) ==
         "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  const char* abc = "abc";
  assert(ctr::Sha256Hex(reinterpret_cast<const uint8_t*>(abc), 3) ==
         "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  const char* nist56 =
      "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq";
  assert(ctr::Sha256Hex(reinterpret_cast<const uint8_t*>(nist56),
                        std::strlen(nist56)) ==
         "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
  std::vector<uint8_t> million_a(1000000, 'a');
  assert(ctr::Sha256Hex(million_a.data(), million_a.size()) ==
         "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
}

void TestDigestAndMagic() {
  const std::string valid(64, 'a');
  assert(ctr::IsValidKernelDigest(valid));
  assert(!ctr::IsValidKernelDigest(std::string(63, 'a')));
  assert(!ctr::IsValidKernelDigest(std::string(64, 'A')));
  assert(!ctr::IsValidKernelDigest("../" + std::string(61, 'a')));
  const uint8_t magic[] = {0x90, 0xAB, 0xCD, 0xEF, 0x01};
  assert(ctr::IsKernelMagic(magic, sizeof(magic)));
  assert(!ctr::IsKernelMagic(magic, 3));
  const uint8_t bad_magic[] = {0x90, 0xAB, 0xCD, 0xEE};
  assert(!ctr::IsKernelMagic(bad_magic, sizeof(bad_magic)));
}

void TestLoadVerifiedExternalKernel() {
  char tmpl[] = "/tmp/ctr-kernel-loader-XXXXXX";
  char* dir = mkdtemp(tmpl);
  assert(dir != nullptr);
  const std::string inbox(dir);

  const uint8_t valid_bytes[] = {0x90, 0xAB, 0xCD, 0xEF, 'd', 'i', 'l', 'l'};
  const std::string valid_digest =
      ctr::Sha256Hex(valid_bytes, sizeof(valid_bytes));
  const std::string valid_path = inbox + "/" + valid_digest + ".dill";
  WriteBytes(valid_path, valid_bytes, sizeof(valid_bytes));

  ctr::ExternalKernelResult result;
  assert(ctr::LoadVerifiedExternalKernel(inbox, valid_digest, &result));
  assert(result.size == static_cast<intptr_t>(sizeof(valid_bytes)));
  assert(std::memcmp(result.bytes.get(), valid_bytes, sizeof(valid_bytes)) ==
         0);

  // Tampered file matching neither magic nor digest, and valid-magic tamper.
  const uint8_t bad_content[] = {0x90, 0xAB, 0xCD, 0xEF, 'e', 'v', 'i', 'l'};
  WriteBytes(valid_path, bad_content, sizeof(bad_content));
  assert(!ctr::LoadVerifiedExternalKernel(inbox, valid_digest, &result));
  assert(result.error == "External kernel SHA-256 mismatch");
  assert(result.bytes == nullptr && result.size == 0);

  // Bad magic even with matching SHA-256.
  const uint8_t wrong_magic[] = {0x00, 0x01, 0x02, 0x03, 'x'};
  const std::string wrong_magic_digest =
      ctr::Sha256Hex(wrong_magic, sizeof(wrong_magic));
  const std::string wrong_magic_path =
      inbox + "/" + wrong_magic_digest + ".dill";
  WriteBytes(wrong_magic_path, wrong_magic, sizeof(wrong_magic));
  assert(!ctr::LoadVerifiedExternalKernel(inbox, wrong_magic_digest, &result));
  assert(result.error == "Invalid external kernel magic");

  // Missing file and invalid digest (traversal attempt).
  const std::string missing_digest(64, '0');
  assert(!ctr::LoadVerifiedExternalKernel(inbox, missing_digest, &result));
  assert(!ctr::LoadVerifiedExternalKernel(inbox, "../evil", &result));
  assert(result.error == "Invalid external kernel SHA-256 digest");

  // Oversize (> 16 MiB).
  const std::vector<uint8_t> oversize(
      static_cast<size_t>(ctr::kMaxExternalKernelBytes) + 1, 0x90);
  const std::string oversize_digest(64, '1');
  const std::string oversize_path = inbox + "/" + oversize_digest + ".dill";
  WriteBytes(oversize_path, oversize.data(), oversize.size());
  assert(!ctr::LoadVerifiedExternalKernel(inbox, oversize_digest, &result));
  assert(result.error == "External kernel size is out of allowed bounds");

  // Host symlink refusal.
  WriteBytes(valid_path, valid_bytes, sizeof(valid_bytes));
  const std::string sym_digest(64, '2');
  const std::string sym_path = inbox + "/" + sym_digest + ".dill";
  assert(symlink(valid_path.c_str(), sym_path.c_str()) == 0);
  assert(!ctr::LoadVerifiedExternalKernel(inbox, sym_digest, &result));
  assert(result.error == "Cannot open external kernel file");

  unlink(sym_path.c_str());
  unlink(oversize_path.c_str());
  unlink(wrong_magic_path.c_str());
  unlink(valid_path.c_str());
  rmdir(dir);
}

}  // namespace

int main() {
  TestSha256Vectors();
  TestDigestAndMagic();
  TestLoadVerifiedExternalKernel();
  return 0;
}
