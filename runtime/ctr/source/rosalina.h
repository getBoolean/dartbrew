#pragma once
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#ifdef __3DS__
#include <3ds.h>
#endif

namespace ctr {
using Arguments = std::vector<std::string>;
constexpr char kLinkPath[] = "/3ds/dartbrew-link/dartbrew-link.3dsx";
constexpr char kLinkHostPrefix[] = "--dartbrew-link=";
constexpr char kLinkHostPeer[] = "--dartbrew-link=peer";
constexpr size_t kArgBytes = 1024;

struct Launch {
  std::string path;
  Arguments args;
  bool encode(uint32_t (&block)[kArgBytes / 4]) const;
};

inline bool Launch::encode(uint32_t (&block)[kArgBytes / 4]) const {
  memset(block, 0, sizeof block);
  size_t used = sizeof(uint32_t);
  auto add = [&](const std::string& value) {
    if (value.size() >= sizeof block - used ||
        value.find('\0') != std::string::npos)
      return false;
    memcpy(reinterpret_cast<char*>(block) + used, value.c_str(),
           value.size() + 1);
    used += value.size() + 1;
    ++block[0];
    return true;
  };
  if (!add("sdmc:" + path)) return false;
  for (const auto& arg : args)
    if (!add(arg)) return false;
  return true;
}

// Set a one-shot return target before the application starts. Only replace
// the interruption marker with a receipt after the application has finished.
enum class LinkReturn { interrupted, completed };

inline bool ValidRunId(const std::string& id) {
  return id.size() == 32 &&
         id.find_first_not_of("0123456789abcdef") == std::string::npos;
}

inline Launch ReturnToLink() { return {kLinkPath, {}}; }

inline Launch ReturnToLink(const std::string& id, LinkReturn state) {
  return {kLinkPath, {state == LinkReturn::completed ? "--receipt"
                                                    : "--interrupted",
                      id}};
}

inline std::string LinkReceipt(int argc, char** argv) {
  if (argc != 3 || !ValidRunId(argv[2])) return {};
  if (strcmp(argv[1], "--receipt") == 0) return argv[2];
  if (strcmp(argv[1], "--interrupted") == 0) {
    return std::string("interrupted:") + argv[2];
  }
  return {};
}

#ifdef __3DS__
inline Result ConfigureLoader(Handle loader, u32 command, u32 slot, const void* data,
                        size_t size) {
  u32* words = getThreadCommandBuffer();
  words[0] = IPC_MakeHeader(command, 0, 2);
  words[1] = IPC_Desc_StaticBuffer(size, slot);
  words[2] = reinterpret_cast<uintptr_t>(data);
  Result rc = svcSendSyncRequest(loader);
  return R_FAILED(rc) ? rc : static_cast<Result>(words[1]);
}

inline bool ScheduleLaunch(const Launch& request) {
  uint32_t block[kArgBytes / 4];
  if (!request.encode(block)) return false;
  Handle loader;
  Result rc = svcConnectToPort(&loader, "hb:ldr");
  if (R_FAILED(rc)) return false;
  // Set argv first so failure cannot leave a new target with stale arguments.
  rc = ConfigureLoader(loader, 3, 1, block, sizeof block);
  if (R_SUCCEEDED(rc))
    rc = ConfigureLoader(loader, 2, 0, request.path.c_str(), request.path.size() + 1);
  svcCloseHandle(loader);
  return R_SUCCEEDED(rc);
}
#endif
}  // namespace ctr
