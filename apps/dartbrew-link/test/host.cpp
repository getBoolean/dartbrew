#include <arpa/inet.h>
#include <sys/stat.h>

#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <memory>
#include <string>

#include "link.h"
static bool active = true;
bool running() { return active; }
bool networkChanged(uint32_t) { return std::ifstream(".offline").good(); }
void finish() { active = false; }
void status(const std::string& message) { std::cout << message << std::endl; }
uint64_t freeBytes() { return 16 * 1024 * 1024; }
bool approve(const std::string&, const std::string&,
             const std::vector<std::string>&) {
  return std::ifstream(".approve").good();
}
bool launch(const ctr::Launch& request) {
  uint32_t block[ctr::kArgBytes / 4];
  if (!request.encode(block)) return false;
  return std::ofstream(".launch", std::ios::binary)
      .write(reinterpret_cast<char*>(block), sizeof block)
      .good();
}
std::string challenge() {
  static unsigned count = 0;
  char result[33];
  snprintf(result, sizeof result, "%032x", ++count);
  return result;
}
static bool ensureDirectory(const std::string& path) {
  if (mkdir(path.c_str(), 0755) == 0) return true;
  struct stat st {};
  return errno == EEXIST && stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}
int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  const char* rawRoot = std::getenv("DARTBREW_LINK_ROOT");
  if (!rawRoot || rawRoot[0] == '\0') rawRoot = ".";
  std::unique_ptr<char, decltype(&std::free)> canonical(
      realpath(rawRoot, nullptr), std::free);
  if (!canonical) {
    std::cerr << "Cannot resolve DARTBREW_LINK_ROOT" << std::endl;
    return 1;
  }
  const std::string root(canonical.get());
  const std::string prefix = (root == "/") ? "" : root;
  if (!ensureDirectory(prefix + "/3ds") ||
      !ensureDirectory(prefix + "/3ds/dartbrew-link") ||
      !ensureDirectory(prefix + "/3ds/dartbrew-link/files")) {
    std::cerr << "Cannot prepare sandbox directories" << std::endl;
    return 1;
  }
  serve(htonl(INADDR_LOOPBACK), "12345678", std::string(32, 'k'),
        argc == 2 ? argv[1] : ctr::LinkReceipt(argc, argv), root);
}
