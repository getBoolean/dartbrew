#include <arpa/inet.h>

#include <csignal>
#include <fstream>
#include <iostream>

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
int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  serve(htonl(INADDR_LOOPBACK), "12345678", std::string(32, 'k'),
        argc == 2 ? argv[1] : ctr::LinkReceipt(argc, argv));
}
