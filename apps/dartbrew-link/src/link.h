#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include "../../../runtime/ctr/source/rosalina.h"

constexpr char kInbox[] = "/3ds/dartbrew-link/files/";
constexpr int kPort = 17501;
constexpr int kPassivePortCount = 16;

bool running();
bool networkChanged(uint32_t address);
void status(const std::string& message);
uint64_t freeBytes();
bool launch(const ctr::Launch& request);
std::string sha256(const std::string& file);
std::string sha256Bytes(const void* data, size_t size);

class Sha256Stream {
 public:
  Sha256Stream() = default;
  Sha256Stream(const Sha256Stream&) = delete;
  Sha256Stream& operator=(const Sha256Stream&) = delete;
  ~Sha256Stream();

  bool reset();
  bool update(const void* data, size_t size);
  bool seedFromFile(const std::string& path, uint64_t bytes);
  std::string finish();

 private:
  void release();
  void* context_ = nullptr;
  bool active_ = false;
};
std::string mac(const std::string& key, const std::string& message);
std::string challenge();
void serve(uint32_t address, const std::string& password,
           const std::string& key, const std::string& receipt,
           const std::string& root);
bool approve(const std::string& peer, const std::string& digest,
             const std::vector<std::string>& args);
void finish();
