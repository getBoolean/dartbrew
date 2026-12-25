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
std::string mac(const std::string& key, const std::string& message);
std::string challenge();
void serve(uint32_t address, const std::string& password,
           const std::string& key, const std::string& receipt);
bool approve(const std::string& peer, const std::string& digest,
             const std::vector<std::string>& args);
void finish();
