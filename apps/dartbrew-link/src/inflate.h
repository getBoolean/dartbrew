#pragma once
#include <cstddef>
#include <cstdint>

class ZlibInflater {
 public:
  using OutputFn = bool (*)(void* context, const char* data, size_t size);

  ZlibInflater() = default;
  ZlibInflater(const ZlibInflater&) = delete;
  ZlibInflater& operator=(const ZlibInflater&) = delete;
  ~ZlibInflater();

  bool init(uint64_t maxOutputBytes);
  bool feed(const void* data, size_t size, OutputFn emit, void* context);
  bool finish(uint64_t* outBytes);

 private:
  void release();
  void* stream_ = nullptr;
  uint64_t maxInputBytes_ = 0;
  uint64_t totalIn_ = 0;
  uint64_t maxOutputBytes_ = 0;
  uint64_t totalOut_ = 0;
  bool initialized_ = false;
  bool finished_ = false;
};
