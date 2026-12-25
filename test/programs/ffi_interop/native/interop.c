#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(__3DS__)
#include <3ds.h>
#else
#include <pthread.h>
#endif

#include "dart_api_dl.h"
#include "dartbrew_channel.h"

int32_t ctr_ffi_add(int32_t a, int32_t b) { return a + b; }

typedef struct CtrAbiProbe {
  uint8_t tag;
  int32_t count;
  int64_t wide;
  double ratio;
} CtrAbiProbe;

int32_t ctr_abi_probe_sizeof(void) { return (int32_t)sizeof(CtrAbiProbe); }

int32_t ctr_abi_char(char value) { return value; }

uint32_t ctr_abi_wchar(wchar_t value) { return value; }

uintptr_t ctr_abi_uintptr(uintptr_t value) { return value; }

int32_t ctr_abi_layout(int8_t negative, uint8_t positive) {
  return negative == -1 && positive == 255 && sizeof(void*) == 4 &&
         sizeof(long) == 4 && sizeof(int64_t) == 8 &&
         _Alignof(CtrAbiProbe) == 8 && offsetof(CtrAbiProbe, tag) == 0 &&
         offsetof(CtrAbiProbe, count) == 4 && offsetof(CtrAbiProbe, wide) == 8 &&
         offsetof(CtrAbiProbe, ratio) == 16;
}

CtrAbiProbe ctr_abi_roundtrip(CtrAbiProbe value, int64_t delta) {
  value.tag ^= 0xff;
  value.count += 1;
  value.wide += delta;
  value.ratio *= 2.0;
  return value;
}

int32_t ctr_invoke_callback(int32_t (*callback)(int32_t), int32_t value) {
  return callback(value);
}

// Called both as a native finalizer and by the explicit close path.
static uint32_t released = 0;
void ctr_release_buffer(void* buffer) {
  free(buffer);
  __atomic_fetch_add(&released, 1, __ATOMIC_RELEASE);
}

uint32_t ctr_released_buffers(void) {
  return __atomic_load_n(&released, __ATOMIC_ACQUIRE);
}

int32_t ctr_read_ends(const uint8_t* buffer, int32_t size) {
  return buffer[0] + buffer[size - 1];
}

int32_t ctr_abi_probe_check(const CtrAbiProbe* p) {
  if (!p) return -1;
  if (p->tag != 0x5au) return 1;
  if (p->count != -123456) return 2;
  if (p->wide != 0x1122334455667788LL) return 3;
  if (p->ratio < 3.49 || p->ratio > 3.51) return 4;
  return 0;
}

double ctr_abi_mixed_call(int32_t i1, double d1, int64_t i2, double d2) {
  return (double)i1 + d1 + (double)i2 + d2;
}

typedef struct PostArgs {
  int64_t port_id;
} PostArgs;

static void PostWorkerBody(void* arg) {
  PostArgs* pa = (PostArgs*)arg;
  int64_t port = pa->port_id;
  free(pa);

  int32_t values[4] = {10, 20, 30, 40};
  Dart_CObject obj;
  obj.type = Dart_CObject_kTypedData;
  obj.value.as_typed_data.type = Dart_TypedData_kInt32;
  obj.value.as_typed_data.length = 4;
  obj.value.as_typed_data.values = (const uint8_t*)values;
  Dart_PostCObject_DL((Dart_Port_DL)port, &obj);
}

#if !defined(__3DS__)
static void* PostWorkerPthread(void* arg) {
  PostWorkerBody(arg);
  return NULL;
}
#endif

int32_t ctr_post_array_from_thread(void* api_data, int64_t port_id) {
  if (Dart_InitializeApiDL(api_data) != 0) return 0;
  PostArgs* pa = (PostArgs*)malloc(sizeof(PostArgs));
  if (!pa) return 0;
  pa->port_id = port_id;
#if defined(__3DS__)
  Thread t = threadCreate(PostWorkerBody, pa, 16 * 1024, 0x30, -2, true);
  if (!t) {
    free(pa);
    return 0;
  }
  return 1;
#else
  pthread_t t;
  if (pthread_create(&t, NULL, PostWorkerPthread, pa) != 0) {
    free(pa);
    return 0;
  }
  pthread_detach(t);
  return 1;
#endif
}

/* Minimal StandardMethodCodec reply helpers for ctr/math channel fixture. */
static void MathChannelHandler(const uint8_t* data,
                               size_t length,
                               uint64_t reply_id,
                               void* userdata) {
  (void)userdata;
  if (data == NULL || length < 3 || data[0] != 7u) {
    dartbrew_channel_reply(reply_id, NULL, 0);
    return;
  }
  uint8_t method_len = data[1];
  if ((size_t)(2u + method_len) > length) {
    dartbrew_channel_reply(reply_id, NULL, 0);
    return;
  }
  if (method_len == 3 && memcmp(data + 2, "add", 3) == 0) {
    /* Expect list[2] of int32: [12, 2, 3, a(4), 3, b(4)] */
    size_t off = 2u + method_len;
    if (off + 12u <= length && data[off] == 12u && data[off + 1] == 2u &&
        data[off + 2] == 3u && data[off + 7] == 3u) {
      int32_t a = 0, b = 0;
      memcpy(&a, data + off + 3, 4);
      memcpy(&b, data + off + 8, 4);
      int32_t sum = a + b;
      uint8_t resp[6];
      resp[0] = 0u; /* success */
      resp[1] = 3u; /* int32 */
      memcpy(resp + 2, &sum, 4);
      dartbrew_channel_reply(reply_id, resp, sizeof(resp));
      return;
    }
  } else if (method_len == 4 && memcmp(data + 2, "fail", 4) == 0) {
    /* Error envelope: [1, str("E_DEMO"), str("bad"), null] */
    const uint8_t resp[] = {
        1u, 7u, 6u, 'E', '_', 'D', 'E', 'M', 'O', 7u, 3u, 'b', 'a', 'd', 0u,
    };
    dartbrew_channel_reply(reply_id, resp, sizeof(resp));
    return;
  }
  /* Unhandled -> MissingPluginException */
  dartbrew_channel_reply(reply_id, NULL, 0);
}

static void OnDartEventReply(const uint8_t* data,
                             size_t length,
                             bool has_data,
                             void* userdata) {
  (void)userdata;
  /* Forward Dart's reply status back on ctr/event_ack so Dart can verify the
   * full bidirectional round-trip without blocking a native thread. */
  const char* ack = (has_data && data != NULL && length >= 2 && data[0] == 7u)
                        ? "reply-ok"
                        : "reply-bad";
  uint8_t msg[16];
  size_t n = strlen(ack);
  msg[0] = 7u;
  msg[1] = (uint8_t)n;
  memcpy(msg + 2, ack, n);
  dartbrew_channel_send_to_dart("ctr/event_ack", msg, 2u + n, NULL, NULL);
}

static void EventTriggerWorker(void* arg) {
  (void)arg;
  const char* text = "ping-from-c";
  uint8_t msg[24];
  size_t n = strlen(text);
  msg[0] = 7u; /* StandardMessageCodec String tag */
  msg[1] = (uint8_t)n;
  memcpy(msg + 2, text, n);
  dartbrew_channel_send_to_dart("ctr/events", msg, 2u + n, OnDartEventReply,
                                NULL);
}

#if !defined(__3DS__)
static void* EventTriggerPthread(void* arg) {
  EventTriggerWorker(arg);
  return NULL;
}
#endif

static void TriggerChannelHandler(const uint8_t* data,
                                  size_t length,
                                  uint64_t reply_id,
                                  void* userdata) {
  (void)data;
  (void)length;
  (void)userdata;
#if defined(__3DS__)
  threadCreate(EventTriggerWorker, NULL, 16 * 1024, 0x30, -2, true);
#else
  pthread_t t;
  if (pthread_create(&t, NULL, EventTriggerPthread, NULL) == 0) {
    pthread_detach(t);
  }
#endif
  const uint8_t ok[2] = {0u, 1u}; /* success(true) */
  dartbrew_channel_reply(reply_id, ok, sizeof(ok));
}

/* Save only the opaque token. The request bytes expire on return. */
static uint64_t delayed_reply;

static void LifetimeChannelHandler(const uint8_t* data,
                                   size_t length,
                                   uint64_t reply_id,
                                   void* userdata) {
  (void)userdata;
  if (length == 1 && data[0] == 1) {
    delayed_reply = reply_id;
    return;
  }
  if (length == 1 && data[0] == 2) {
    const uint8_t stale = 9;
    const bool rejected = delayed_reply != 0 &&
        !dartbrew_channel_reply(delayed_reply, &stale, 1);
    delayed_reply = 0;
    const uint8_t result = rejected ? 2 : 0;
    dartbrew_channel_reply(reply_id, &result, 1);
    return;
  }
  dartbrew_channel_reply(reply_id, data, length);
  if (length == 1 && data[0] == 3 && delayed_reply != 0) {
    /* Complete both active requests, in reverse order. */
    const uint8_t first = 1;
    dartbrew_channel_reply(delayed_reply, &first, 1);
    delayed_reply = 0;
  }
}

int32_t ctr_register_channel_handlers(void) {
  if (!dartbrew_channel_set_handler("ctr/lifetime", LifetimeChannelHandler,
                                    NULL)) {
    return 0;
  }
  if (!dartbrew_channel_set_handler("ctr/math", MathChannelHandler, NULL)) {
    return 0;
  }
  if (!dartbrew_channel_set_handler("ctr/trigger", TriggerChannelHandler,
                                    NULL)) {
    return 0;
  }
  return 1;
}
