#include "inflate.h"

#include <limits>
#include <new>

#ifdef __3DS__
#define ZLIB_CONST
#include <zlib.h>
#else
// The toolchain image ships libz.so.1 without development headers.
// Match the exact LP64 z_stream layout from zlib 1.2.x/1.3.x.
extern "C" {
struct z_stream {
  const unsigned char* next_in;
  unsigned int avail_in;
  unsigned long total_in;
  unsigned char* next_out;
  unsigned int avail_out;
  unsigned long total_out;
  const char* msg;
  void* state;
  void* zalloc;
  void* zfree;
  void* opaque;
  int data_type;
  unsigned long adler;
  unsigned long reserved;
};
constexpr int Z_NO_FLUSH = 0;
constexpr int Z_OK = 0;
constexpr int Z_STREAM_END = 1;
constexpr int Z_BUF_ERROR = -5;
int inflateInit_(z_stream* strm, const char* version, int streamSize);
int inflate(z_stream* strm, int flush);
int inflateEnd(z_stream* strm);
}
#endif

ZlibInflater::~ZlibInflater() { release(); }

void ZlibInflater::release() {
  if (stream_) {
    auto* strm = static_cast<z_stream*>(stream_);
    if (initialized_) inflateEnd(strm);
    delete strm;
    stream_ = nullptr;
  }
  initialized_ = false;
  finished_ = false;
  totalIn_ = 0;
  maxInputBytes_ = 0;
  totalOut_ = 0;
  maxOutputBytes_ = 0;
}

bool ZlibInflater::init(uint64_t maxOutputBytes) {
  release();
  auto* strm = new (std::nothrow) z_stream{};
  if (!strm) return false;
  stream_ = strm;
#ifdef __3DS__
  const int rc = inflateInit(strm);
#else
  const int rc =
      inflateInit_(strm, "1.2.11", static_cast<int>(sizeof(z_stream)));
#endif
  if (rc != Z_OK) {
    release();
    return false;
  }
  const uint64_t overhead = (maxOutputBytes >> 4) + 1024;
  constexpr uint64_t kMaxU64 = std::numeric_limits<uint64_t>::max();
  maxInputBytes_ = overhead > kMaxU64 - maxOutputBytes
                       ? kMaxU64
                       : maxOutputBytes + overhead;
  initialized_ = true;
  maxOutputBytes_ = maxOutputBytes;
  return true;
}

bool ZlibInflater::feed(const void* data, size_t size, OutputFn emit,
                        void* context) {
  if (!initialized_ || !stream_ || !emit) {
    release();
    return false;
  }
  if (size == 0) return true;
  if (finished_ || !data || size > maxInputBytes_ - totalIn_) {
    release();
    return false;
  }
  totalIn_ += size;

  auto* strm = static_cast<z_stream*>(stream_);
  static unsigned char outBuf[65536];
  const auto* cursor = static_cast<const unsigned char*>(data);
  size_t remaining = size;
  constexpr size_t kMaxChunk = std::numeric_limits<unsigned int>::max();

  while (remaining > 0) {
    const unsigned int step = static_cast<unsigned int>(
        remaining < kMaxChunk ? remaining : kMaxChunk);
    strm->next_in = cursor;
    strm->avail_in = step;
    remaining -= step;
    cursor += step;

    while (true) {
      strm->next_out = outBuf;
      strm->avail_out = static_cast<unsigned int>(sizeof outBuf);
      const int rc = inflate(strm, Z_NO_FLUSH);
      const size_t produced = sizeof outBuf - strm->avail_out;
      if (produced > 0) {
        if (produced > maxOutputBytes_ - totalOut_ ||
            !emit(context, reinterpret_cast<const char*>(outBuf), produced)) {
          release();
          return false;
        }
        totalOut_ += produced;
      }
      if (rc == Z_STREAM_END) {
        if (strm->avail_in > 0 || remaining > 0) {
          release();
          return false;
        }
        finished_ = true;
        return true;
      }
      if (rc == Z_BUF_ERROR && strm->avail_in == 0) {
        break;
      }
      if (rc != Z_OK) {
        release();
        return false;
      }
      if (strm->avail_in == 0 && strm->avail_out > 0) {
        break;
      }
    }
  }
  return true;
}

bool ZlibInflater::finish(uint64_t* outBytes) {
  if (!initialized_ || !finished_) return false;
  if (outBytes) *outBytes = totalOut_;
  return true;
}
