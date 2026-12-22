#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#include "dart_api_dl.h"
#include "dartbrew_channel.h"

// Minimal host stub for Dart_InitializeApiDL / Dart_PostCObject_DL so we can
// unit-test dartbrew_channel.c input validation and concurrency invariants.
namespace {

std::atomic<bool> g_post_succeeds{true};
std::atomic<int> g_handler_calls{0};
std::atomic<int> g_reply_calls{0};
std::atomic<bool> g_last_reply_has_data{false};
std::atomic<size_t> g_last_reply_len{0};

bool StubPostCObject(Dart_Port_DL /*port*/, Dart_CObject* /*message*/) {
  return g_post_succeeds.load(std::memory_order_acquire);
}

void CountingHandler(const uint8_t* /*data*/,
                     size_t /*length*/,
                     uint64_t /*reply_id*/,
                     void* /*userdata*/) {
  g_handler_calls.fetch_add(1, std::memory_order_relaxed);
}

void RecordingReply(const uint8_t* data,
                    size_t length,
                    bool has_data,
                    void* /*userdata*/) {
  g_reply_calls.fetch_add(1, std::memory_order_relaxed);
  g_last_reply_has_data.store(has_data, std::memory_order_relaxed);
  g_last_reply_len.store(length, std::memory_order_relaxed);
  if (has_data && length > 0) {
    assert(data != nullptr);
  }
}

void AtomicReplyCounter(const uint8_t* /*data*/,
                        size_t /*length*/,
                        bool /*has_data*/,
                        void* userdata) {
  auto* counter = static_cast<std::atomic<int>*>(userdata);
  counter->fetch_add(1, std::memory_order_relaxed);
}

}  // namespace

extern "C" {
Dart_PostCObject_Type Dart_PostCObject_DL = nullptr;

intptr_t Dart_InitializeApiDL(void* /*data*/) {
  Dart_PostCObject_DL = StubPostCObject;
  return 0;
}
}

static void TestInputValidation() {
  int dummy_dl = 1;
  assert(dartbrew_channel_init(&dummy_dl, 42) == 1);
  assert(dartbrew_channel_set_handler("ctr/math", CountingHandler, nullptr));

  // Reject NULL buffer with positive length.
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/math"), 8, nullptr, 4, 1) ==
         0);
  // Reject negative data_length below -1.
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/math"), 8, nullptr, -2, 1) ==
         0);
  // Reject embedded NUL byte attempting channel spoofing.
  const uint8_t spoofed[] = {'c', 't', 'r', '/', 'm', 'a', 't', 'h',
                             '\0', 'x'};
  assert(dartbrew_channel_send_to_native(spoofed, sizeof(spoofed), nullptr, -1,
                                         1) == 0);
  assert(g_handler_calls.load() == 0);

  // Valid null payload (-1) and empty payload (0) succeed.
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/math"), 8, nullptr, -1, 1) ==
         1);
  assert(g_handler_calls.load() == 1);

  // Invalid reply_to_native payload (has_data=1, data=NULL, len>0) must be
  // normalized to has_data=false, data=NULL, len=0.
  g_post_succeeds.store(true);
  g_reply_calls.store(0);
  assert(dartbrew_channel_send_to_dart("ctr/events", nullptr, 0, RecordingReply,
                                       nullptr));
  // Reply id is 1 (first native reply id).
  dartbrew_channel_reply_to_native(1, nullptr, 16, 1);
  assert(g_reply_calls.load() == 1);
  assert(g_last_reply_has_data.load() == false);
  assert(g_last_reply_len.load() == 0);

  dartbrew_channel_shutdown();
}

static void TestShutdownSendConcurrencyInvariant() {
  int dummy_dl = 1;
  constexpr int kRounds = 200;
  for (int r = 0; r < kRounds; ++r) {
    g_post_succeeds.store((r % 2) == 0);
    assert(dartbrew_channel_init(&dummy_dl, 100 + r) == 1);

    constexpr int kSends = 8;
    std::vector<std::atomic<int>> invoked(kSends);
    std::vector<bool> posted(kSends, false);
    for (int i = 0; i < kSends; ++i) invoked[i].store(0);

    std::thread sender([&]() {
      for (int i = 0; i < kSends; ++i) {
        posted[i] = dartbrew_channel_send_to_dart(
            "ctr/race", nullptr, 0, AtomicReplyCounter, &invoked[i]);
      }
    });
    std::thread closer([&]() { dartbrew_channel_shutdown(); });
    sender.join();
    closer.join();
    // Drain any sends that succeeded before shutdown (if closer ran first or
    // vice versa).
    dartbrew_channel_shutdown();

    for (int i = 0; i < kSends; ++i) {
      if (posted[i]) {
        assert(invoked[i].load() == 1);
      } else {
        assert(invoked[i].load() == 0);
      }
    }
  }
}

int main() {
  TestInputValidation();
  TestShutdownSendConcurrencyInvariant();
  std::printf("dartbrew_channel host tests passed\n");
  return 0;
}
