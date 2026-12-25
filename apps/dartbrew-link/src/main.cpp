#include <3ds.h>
#include <arpa/inet.h>
#include <malloc.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>

#include "link.h"

extern "C" {
u32 __stacksize__ = 128 * 1024;
}
static bool active = true;
static bool reconnect = false;

bool launch(const ctr::Launch& request) { return ctr::ScheduleLaunch(request); }

bool running() {
  if (!active || reconnect) return false;
  if (!aptMainLoop()) return active = false;
  hidScanInput();
  auto keys = hidKeysDown();
  if (keys & KEY_START) active = false;
  if (keys & KEY_X) reconnect = true;
  return active && !reconnect;
}

uint64_t freeBytes() {
  FS_ArchiveResource info{};
  if (R_FAILED(FSUSER_GetSdmcArchiveResource(&info))) return 0;
  return uint64_t(info.clusterSize) * info.freeClusters;
}
static std::string endpoint, code, pairing;

std::string challenge() {
  u32 words[4];
  if (R_FAILED(psInit())) return {};
  Result rc = PS_GenerateRandomBytes(words, sizeof words);
  psExit();
  if (R_FAILED(rc)) return {};
  char text[33];
  for (int i = 0; i < 4; i++)
    snprintf(text + i * 8, 9, "%08lx", (unsigned long)words[i]);
  return text;
}

static std::string readPairing() {
  FILE* file = fopen("sdmc:/3ds/dartbrew-link/pair.key", "rb");
  if (!file) return {};
  char key[33];
  size_t n = fread(key, 1, sizeof key, file);
  fclose(file);
  return n == 32 ? std::string(key, n) : std::string();
}

// Redraw the 50-column screen so long transfers never scroll the code away.
void status(const std::string& text) {
  consoleClear();
  printf("\n  \x1b[36mdartbrew-link\x1b[0m\n\n");
  if (!endpoint.empty()) {
    printf(
        "  FTP       %s\n\n"
        "  User      link\n\n"
        "  Code      \x1b[33m%s\x1b[0m\n\n"
        "  SD free   %llu MiB\n\n",
        endpoint.c_str(), code.c_str(), freeBytes() >> 20);
  }
  if (!pairing.empty()) printf("  Paired launches are automatic\n\n");
  printf(
      "  X  Reconnect       START  Exit\n\n"
      "  Trusted LAN only\n\n"
      "  %s\n",
      text.c_str());
}

static bool directory(const char* path) {
  if (mkdir(path, 0777) == 0) return true;
  struct stat st {};
  return errno == EEXIST && stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

bool networkChanged(uint32_t address) {
  return static_cast<uint32_t>(gethostid()) != address;
}

int main(int argc, char** argv) {
  const std::string receipt = ctr::LinkReceipt(argc, argv);
  gfxInitDefault();
  consoleInit(GFX_TOP, nullptr);
  u32* buffer = static_cast<u32*>(memalign(4096, 1 << 20));
  if (!buffer || !directory("sdmc:/3ds") ||
      !directory("sdmc:/3ds/dartbrew-link") ||
      !directory("sdmc:/3ds/dartbrew-link/files") ||
      chdir("sdmc:/3ds/dartbrew-link/files") != 0) {
    status("Cannot prepare memory or SD inbox. START exits.");
    while (active) {
      reconnect = false;
      running();
      gspWaitForVBlank();
    }
  }
  while (active) {
    reconnect = false;
    endpoint.clear();
    pairing = readPairing();
    status("Connecting...");
    code = challenge().substr(0, 8);
    if (!code.empty() && R_SUCCEEDED(socInit(buffer, 1 << 20))) {
      uint32_t address = gethostid();
      if (address && address != INADDR_NONE) {
        in_addr ip{address};
        char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &ip, text, sizeof text)) {
          endpoint = std::string(text) + ":" + std::to_string(kPort);
          serve(address, code, pairing, receipt);
        }
      }
      socExit();
    }
    if (!reconnect && active) {
      // Wi-Fi may still be reconnecting after the previous app exited.
      // Discard the dead listener and its code, but retain the run receipt.
      endpoint.clear();
      status("Waiting for network. Retrying...");
      for (int frame = 0; frame < 120 && running(); ++frame) {
        gspWaitForVBlank();
      }
    }
  }
  free(buffer);
  gfxExit();
  return 0;
}

bool approve(const std::string& peer, const std::string& digest,
             const std::vector<std::string>& args) {
  constexpr size_t kMaxShownArgs = 5;
  constexpr size_t kMaxArgChars = 40;
  status("Run from " + peer + "?");
  printf("\n  SHA-256\n  %.32s\n  %.32s\n", digest.c_str(), digest.c_str() + 32);
  bool altered = args.size() > kMaxShownArgs;
  std::string rawArgs;
  for (const auto& arg : args) {
    rawArgs.append(arg);
    rawArgs.push_back('\0');
  }
  printf("\n  Args (%zu)\n", args.size());
  for (size_t i = 0; i < args.size() && i < kMaxShownArgs; ++i) {
    std::string shown;
    for (size_t j = 0; j < args[i].size() && j < kMaxArgChars; ++j) {
      unsigned char c = static_cast<unsigned char>(args[i][j]);
      if (c >= 0x20 && c <= 0x7e) {
        shown.push_back(static_cast<char>(c));
      } else {
        shown.push_back('?');
        altered = true;
      }
    }
    if (args[i].size() > kMaxArgChars) altered = true;
    printf("  [%zu] %s\n", i, shown.c_str());
  }
  if (altered) {
    const std::string argHash = sha256Bytes(rawArgs.data(), rawArgs.size());
    printf("  Truncated/non-ASCII; hash %.16s\n", argHash.c_str());
  }
  printf("\n  A  Launch       B  Reject\n");
  u64 until = osGetTime() + 30000;
  while (running() && osGetTime() < until) {
    if (hidKeysDown() & KEY_A) return true;
    if (hidKeysDown() & KEY_B) break;
    gspWaitForVBlank();
  }
  status("Launch declined. Listening.");
  return false;
}
void finish() { active = false; }
