#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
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

bool g_null_request = false;
uint64_t g_request_token = 0;
int64_t g_dart_reply_id = 0;
Dart_Port_DL g_post_port = ILLEGAL_PORT;
int32_t g_last_post_kind = 0;
std::string g_last_post_channel;
std::vector<uint8_t> g_last_post_bytes;
bool g_last_post_is_null = false;
std::vector<uint8_t> g_last_handler_bytes;
std::vector<uint8_t> g_last_reply_bytes;
int g_handler_a_calls = 0;
int g_handler_b_calls = 0;
int g_handler_c_calls = 0;

void CaptureRequest(const uint8_t* data, size_t length, uint64_t reply_id,
                    void* /*userdata*/) {
  g_null_request = data == nullptr;
  g_request_token = reply_id;
  if (data != nullptr && length > 0) {
    g_last_handler_bytes.assign(data, data + length);
  } else {
    g_last_handler_bytes.clear();
  }
}

bool StubPostCObject(Dart_Port_DL port, Dart_CObject* message) {
  g_post_port = port;
  const intptr_t count = message->value.as_array.length;
  Dart_CObject** values = message->value.as_array.values;
  g_last_post_kind = values[0]->value.as_int32;
  Dart_CObject* payload = nullptr;
  if (count == 3) {
    g_dart_reply_id = values[1]->value.as_int64;
    g_last_post_channel.clear();
    payload = values[2];
  } else if (count == 4) {
    g_last_post_channel = values[1]->value.as_string;
    g_dart_reply_id = values[2]->value.as_int64;
    payload = values[3];
  }
  if (payload != nullptr) {
    if (payload->type == Dart_CObject_kNull) {
      g_last_post_is_null = true;
      g_last_post_bytes.clear();
    } else if (payload->type == Dart_CObject_kTypedData) {
      g_last_post_is_null = false;
      const uint8_t* ptr = payload->value.as_typed_data.values;
      const intptr_t len = payload->value.as_typed_data.length;
      g_last_post_bytes.assign(ptr, ptr + len);
    }
  }
  return g_post_succeeds.load(std::memory_order_acquire);
}

void CountingHandler(const uint8_t* /*data*/,
                     size_t /*length*/,
                     uint64_t /*reply_id*/,
                     void* /*userdata*/) {
  g_handler_calls.fetch_add(1, std::memory_order_relaxed);
}

void HandlerIncrement(const uint8_t* /*data*/,
                      size_t /*length*/,
                      uint64_t /*reply_id*/,
                      void* userdata) {
  ++(*static_cast<int*>(userdata));
}

void RecordingReply(const uint8_t* data,
                    size_t length,
                    bool has_data,
                    void* /*userdata*/) {
  g_reply_calls.fetch_add(1, std::memory_order_relaxed);
  g_last_reply_has_data.store(has_data, std::memory_order_relaxed);
  g_last_reply_len.store(length, std::memory_order_relaxed);
  if (has_data) {
    assert(data != nullptr);
    g_last_reply_bytes.assign(data, data + length);
  } else {
    g_last_reply_bytes.clear();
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

  // Empty valid reply (has_data=1, data=NULL, len=0) must supply non-NULL data.
  g_reply_calls.store(0);
  assert(dartbrew_channel_send_to_dart("ctr/events", nullptr, 0, RecordingReply,
                                       nullptr));
  dartbrew_channel_reply_to_native(2, nullptr, 0, 1);
  assert(g_reply_calls.load() == 1);
  assert(g_last_reply_has_data.load() == true);
  assert(g_last_reply_len.load() == 0);

  dartbrew_channel_shutdown();
}

static void TestMessengerLifetime() {
  int dummy_dl = 1;
  const auto* channel = reinterpret_cast<const uint8_t*>("ctr/lifetime");
  auto send = [channel](intptr_t length, uint64_t id) {
    return dartbrew_channel_send_to_native(channel, 12, nullptr, length, id);
  };
  assert(dartbrew_channel_set_handler("ctr/lifetime", CaptureRequest, nullptr));
  assert(dartbrew_channel_init(&dummy_dl, 71));
  assert(!dartbrew_channel_init(&dummy_dl, 72));
  assert(send(-1, 1));
  assert(g_null_request);
  const auto delayed = g_request_token;
  assert(send(0, 2));
  assert(!g_null_request);
  assert(dartbrew_channel_reply(g_request_token, nullptr, 0));
  assert(g_post_port == 71 && g_dart_reply_id == 2);
  dartbrew_channel_shutdown();

  // A new messenger also starts its Dart request counter at 1.
  assert(!send(0, 1));
  assert(dartbrew_channel_init(&dummy_dl, 72));
  // Reject out-of-range caller reply_ids without exhausting token space.
  assert(dartbrew_channel_send_to_native(channel, 12, nullptr, 0,
                                         UINT64_C(0x100000000)) == 0);
  assert(dartbrew_channel_send_to_native(channel, 12, nullptr, 0,
                                         static_cast<uint64_t>(INT64_MAX)) ==
         0);
  assert(send(0, 1));
  const auto current = g_request_token;
  assert(current != delayed);
  assert(!dartbrew_channel_reply(delayed, nullptr, 0));
  assert(g_post_port == 71);
  assert(dartbrew_channel_reply(current, nullptr, 0));
  assert(g_post_port == 72 && g_dart_reply_id == 1);
  assert(dartbrew_channel_set_handler("ctr/lifetime", nullptr, nullptr));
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

static void TestAllocAndBounds() {
  constexpr intptr_t kMaxBytes = 4 * 1024 * 1024;
  assert(dartbrew_channel_alloc(0) == nullptr);
  assert(dartbrew_channel_alloc(-1) == nullptr);
  assert(dartbrew_channel_alloc(-4096) == nullptr);
  assert(dartbrew_channel_alloc(kMaxBytes + 1) == nullptr);

  uint8_t* small = dartbrew_channel_alloc(16);
  assert(small != nullptr);
  std::memset(small, 0x5a, 16);
  assert(small[0] == 0x5a && small[15] == 0x5a);
  dartbrew_channel_free(small);

  uint8_t* max_buf = dartbrew_channel_alloc(kMaxBytes);
  assert(max_buf != nullptr);
  max_buf[0] = 0x11;
  max_buf[kMaxBytes - 1] = 0x22;
  dartbrew_channel_free(max_buf);
  dartbrew_channel_free(nullptr);
}

static void TestPayloadForwardingAndLimits() {
  constexpr size_t kMaxBytes = 4u * 1024u * 1024u;
  int dummy_dl = 1;
  assert(dartbrew_channel_init(&dummy_dl, 55) == 1);
  assert(dartbrew_channel_set_handler("ctr/echo", CaptureRequest, nullptr));

  // Unknown channel returns 0.
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/missing"), 11, nullptr, 0,
             1) == 0);

  // Oversized channel name (> 256 bytes) rejected across all entry points.
  const std::string too_long(257, 'a');
  const std::string max_name(256, 'b');
  assert(!dartbrew_channel_set_handler(too_long.c_str(), CountingHandler,
                                       nullptr));
  assert(!dartbrew_channel_set_handler("", CountingHandler, nullptr));
  assert(!dartbrew_channel_set_handler(nullptr, CountingHandler, nullptr));
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>(too_long.data()), too_long.size(),
             nullptr, 0, 1) == 0);
  assert(!dartbrew_channel_send_to_dart(too_long.c_str(), nullptr, 0, nullptr,
                                        nullptr));
  assert(!dartbrew_channel_send_to_dart("", nullptr, 0, nullptr, nullptr));
  assert(!dartbrew_channel_send_to_dart(nullptr, nullptr, 0, nullptr, nullptr));
  assert(dartbrew_channel_set_handler(max_name.c_str(), CountingHandler,
                                      nullptr));
  assert(dartbrew_channel_set_handler(max_name.c_str(), nullptr, nullptr));

  // Non-empty payload forwarding in send_to_native.
  const uint8_t req_bytes[] = {0xde, 0xad, 0xbe, 0xef, 0x42};
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/echo"), 8, req_bytes,
             sizeof(req_bytes), 7) == 1);
  assert(!g_null_request);
  assert(g_last_handler_bytes ==
         std::vector<uint8_t>(req_bytes, req_bytes + sizeof(req_bytes)));

  // Reject > 4 MiB payload and NULL buffer with positive length on reply.
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/echo"), 8, req_bytes,
             static_cast<intptr_t>(kMaxBytes) + 1, 8) == 0);
  assert(!dartbrew_channel_reply(g_request_token, nullptr, 4));
  assert(!dartbrew_channel_reply(g_request_token, req_bytes, kMaxBytes + 1));

  // Non-empty payload forwarding in reply.
  const uint8_t reply_bytes[] = {1, 2, 3, 4, 5, 6};
  g_post_succeeds.store(true);
  assert(dartbrew_channel_reply(g_request_token, reply_bytes,
                                sizeof(reply_bytes)));
  assert(g_post_port == 55 && g_dart_reply_id == 7);
  assert(g_last_post_kind == 1 && !g_last_post_is_null);
  assert(g_last_post_bytes ==
         std::vector<uint8_t>(reply_bytes, reply_bytes + sizeof(reply_bytes)));

  // Reject > 4 MiB and NULL+positive-len in send_to_dart.
  assert(!dartbrew_channel_send_to_dart("ctr/events", nullptr, 4, nullptr,
                                        nullptr));
  assert(!dartbrew_channel_send_to_dart("ctr/events", req_bytes, kMaxBytes + 1,
                                        nullptr, nullptr));

  // Non-empty payload forwarding in send_to_dart and reply_to_native.
  const uint8_t dart_bytes[] = {0x10, 0x20, 0x30, 0x40};
  const uint8_t native_reply[] = {0xaa, 0xbb, 0xcc};
  g_reply_calls.store(0);
  assert(dartbrew_channel_send_to_dart("ctr/events", dart_bytes,
                                       sizeof(dart_bytes), RecordingReply,
                                       nullptr));
  const uint64_t pending_id = static_cast<uint64_t>(g_dart_reply_id);
  assert(pending_id != 0);
  assert(g_last_post_kind == 2 && g_last_post_channel == "ctr/events");
  assert(!g_last_post_is_null);
  assert(g_last_post_bytes ==
         std::vector<uint8_t>(dart_bytes, dart_bytes + sizeof(dart_bytes)));

  // Oversized reply_to_native is normalized to has_data=false.
  dartbrew_channel_reply_to_native(pending_id, native_reply,
                                   static_cast<intptr_t>(kMaxBytes) + 1, 1);
  assert(g_reply_calls.load() == 1);
  assert(g_last_reply_has_data.load() == false);
  assert(g_last_reply_len.load() == 0);
  // Duplicate reply_to_native with same id is ignored.
  dartbrew_channel_reply_to_native(pending_id, native_reply,
                                   sizeof(native_reply), 1);
  assert(g_reply_calls.load() == 1);

  // Valid non-empty reply_to_native delivers exact bytes once.
  g_reply_calls.store(0);
  assert(dartbrew_channel_send_to_dart("ctr/events", dart_bytes,
                                       sizeof(dart_bytes), RecordingReply,
                                       nullptr));
  const uint64_t second_id = static_cast<uint64_t>(g_dart_reply_id);
  dartbrew_channel_reply_to_native(second_id, native_reply,
                                   sizeof(native_reply), 1);
  assert(g_reply_calls.load() == 1);
  assert(g_last_reply_has_data.load() == true);
  assert(g_last_reply_bytes ==
         std::vector<uint8_t>(native_reply,
                              native_reply + sizeof(native_reply)));
  dartbrew_channel_reply_to_native(second_id, native_reply,
                                   sizeof(native_reply), 1);
  assert(g_reply_calls.load() == 1);

  // Fire-and-forget send_to_dart with on_reply == NULL posts reply_id 0.
  assert(dartbrew_channel_send_to_dart("ctr/notify", dart_bytes,
                                       sizeof(dart_bytes), nullptr, nullptr));
  assert(g_dart_reply_id == 0);
  assert(g_last_post_channel == "ctr/notify");
  assert(g_last_post_bytes ==
         std::vector<uint8_t>(dart_bytes, dart_bytes + sizeof(dart_bytes)));

  assert(dartbrew_channel_set_handler("ctr/echo", nullptr, nullptr));
  dartbrew_channel_shutdown();
}

static void TestHandlerReplacementAndRemovalOrder() {
  int dummy_dl = 1;
  g_handler_a_calls = 0;
  g_handler_b_calls = 0;
  g_handler_c_calls = 0;
  int replaced_calls = 0;
  assert(dartbrew_channel_init(&dummy_dl, 66) == 1);

  // List is prepended, so order is c -> b -> a (head=c, middle=b, tail=a).
  assert(dartbrew_channel_set_handler("ctr/a", HandlerIncrement,
                                      &g_handler_a_calls));
  assert(dartbrew_channel_set_handler("ctr/b", HandlerIncrement,
                                      &g_handler_b_calls));
  assert(dartbrew_channel_set_handler("ctr/c", HandlerIncrement,
                                      &g_handler_c_calls));

  // Replace middle handler in place.
  assert(dartbrew_channel_set_handler("ctr/b", HandlerIncrement,
                                      &replaced_calls));
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/b"), 5, nullptr, 0, 1) == 1);
  assert(g_handler_b_calls == 0 && replaced_calls == 1);

  // Remove middle (b), then verify head (c) and tail (a) remain intact.
  assert(dartbrew_channel_set_handler("ctr/b", nullptr, nullptr));
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/b"), 5, nullptr, 0, 2) == 0);
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/c"), 5, nullptr, 0, 3) == 1);
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/a"), 5, nullptr, 0, 4) == 1);
  assert(g_handler_c_calls == 1 && g_handler_a_calls == 1);

  // Removing an absent handler succeeds cleanly.
  assert(dartbrew_channel_set_handler("ctr/absent", nullptr, nullptr));

  // Re-add b (head=b, tail=a after removing c).
  assert(dartbrew_channel_set_handler("ctr/c", nullptr, nullptr));
  assert(dartbrew_channel_set_handler("ctr/b", HandlerIncrement,
                                      &g_handler_b_calls));
  // Remove tail (a), head (b) still dispatches.
  assert(dartbrew_channel_set_handler("ctr/a", nullptr, nullptr));
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/a"), 5, nullptr, 0, 5) == 0);
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/b"), 5, nullptr, 0, 6) == 1);
  assert(g_handler_b_calls == 1);

  // Remove last node (b).
  assert(dartbrew_channel_set_handler("ctr/b", nullptr, nullptr));
  assert(dartbrew_channel_send_to_native(
             reinterpret_cast<const uint8_t*>("ctr/b"), 5, nullptr, 0, 7) == 0);
  dartbrew_channel_shutdown();
}

int main() {
  TestAllocAndBounds();
  TestInputValidation();
  TestPayloadForwardingAndLimits();
  TestHandlerReplacementAndRemovalOrder();
  TestMessengerLifetime();
  TestShutdownSendConcurrencyInvariant();
  std::printf("dartbrew_channel host tests passed\n");
  return 0;
}
