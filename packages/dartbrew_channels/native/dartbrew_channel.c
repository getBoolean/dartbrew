#include "dartbrew_channel.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "dart_api_dl.h"

#define DARTBREW_KIND_REPLY_TO_DART 1
#define DARTBREW_KIND_MESSAGE_TO_DART 2
#define DARTBREW_MAX_CHANNEL_LEN 256u
#define DARTBREW_MAX_MESSAGE_BYTES (4u * 1024u * 1024u)

typedef struct HandlerNode {
  char* channel;
  dartbrew_channel_handler_fn handler;
  void* userdata;
  struct HandlerNode* next;
} HandlerNode;

typedef struct PendingReplyNode {
  uint64_t reply_id;
  dartbrew_channel_reply_fn on_reply;
  void* userdata;
  struct PendingReplyNode* next;
} PendingReplyNode;

static pthread_mutex_t g_mutex = PTHREAD_MUTEX_INITIALIZER;
static Dart_Port_DL g_dart_port = ILLEGAL_PORT;
static HandlerNode* g_handlers = NULL;
static PendingReplyNode* g_pending_replies = NULL;
static uint64_t g_next_native_reply_id = 1;
// Upper 32 bits hold the monotonic messenger generation and lower 32 bits hold
// the caller's request ID, so delayed replies cannot reach a new port and
// arbitrary caller IDs cannot exhaust the token space.
static uint32_t g_generation = 0;

static char* DuplicateN(const char* src, size_t len) {
  char* out = (char*)malloc(len + 1u);
  if (!out) return NULL;
  if (len > 0) memcpy(out, src, len);
  out[len] = '\0';
  return out;
}

uint8_t* dartbrew_channel_alloc(intptr_t size) {
  if (size <= 0 || (size_t)size > DARTBREW_MAX_MESSAGE_BYTES) return NULL;
  return (uint8_t*)malloc((size_t)size);
}

void dartbrew_channel_free(uint8_t* ptr) { free(ptr); }

int32_t dartbrew_channel_init(void* dart_api_dl_data, int64_t dart_port) {
  if (dart_api_dl_data == NULL || dart_port == ILLEGAL_PORT) return 0;
  pthread_mutex_lock(&g_mutex);
  if (g_dart_port != ILLEGAL_PORT || g_generation == UINT32_MAX ||
      Dart_InitializeApiDL(dart_api_dl_data) != 0) {
    pthread_mutex_unlock(&g_mutex);
    return 0;
  }
  ++g_generation;
  g_dart_port = (Dart_Port_DL)dart_port;
  pthread_mutex_unlock(&g_mutex);
  return 1;
}

void dartbrew_channel_shutdown(void) {
  PendingReplyNode* pending = NULL;
  pthread_mutex_lock(&g_mutex);
  g_dart_port = ILLEGAL_PORT;
  pending = g_pending_replies;
  g_pending_replies = NULL;
  pthread_mutex_unlock(&g_mutex);

  while (pending != NULL) {
    PendingReplyNode* next = pending->next;
    if (pending->on_reply != NULL) {
      pending->on_reply(NULL, 0, false, pending->userdata);
    }
    free(pending);
    pending = next;
  }
}

bool dartbrew_channel_set_handler(const char* channel,
                                  dartbrew_channel_handler_fn handler,
                                  void* userdata) {
  if (channel == NULL) return false;
  size_t len = strlen(channel);
  if (len == 0 || len > DARTBREW_MAX_CHANNEL_LEN) return false;

  pthread_mutex_lock(&g_mutex);
  HandlerNode** cursor = &g_handlers;
  while (*cursor != NULL) {
    if (strcmp((*cursor)->channel, channel) == 0) {
      if (handler == NULL) {
        HandlerNode* doomed = *cursor;
        *cursor = doomed->next;
        pthread_mutex_unlock(&g_mutex);
        free(doomed->channel);
        free(doomed);
        return true;
      }
      (*cursor)->handler = handler;
      (*cursor)->userdata = userdata;
      pthread_mutex_unlock(&g_mutex);
      return true;
    }
    cursor = &(*cursor)->next;
  }
  if (handler == NULL) {
    pthread_mutex_unlock(&g_mutex);
    return true;
  }
  HandlerNode* node = (HandlerNode*)malloc(sizeof(HandlerNode));
  char* copy = DuplicateN(channel, len);
  if (!node || !copy) {
    pthread_mutex_unlock(&g_mutex);
    free(node);
    free(copy);
    return false;
  }
  node->channel = copy;
  node->handler = handler;
  node->userdata = userdata;
  node->next = g_handlers;
  g_handlers = node;
  pthread_mutex_unlock(&g_mutex);
  return true;
}

int32_t dartbrew_channel_send_to_native(const uint8_t* channel_utf8,
                                        intptr_t channel_length,
                                        const uint8_t* data,
                                        intptr_t data_length,
                                        uint64_t reply_id) {
  if (channel_utf8 == NULL || channel_length <= 0 ||
      (size_t)channel_length > DARTBREW_MAX_CHANNEL_LEN) {
    return 0;
  }
  if (memchr(channel_utf8, '\0', (size_t)channel_length) != NULL) return 0;
  if (data_length < -1 || data_length > (intptr_t)DARTBREW_MAX_MESSAGE_BYTES) {
    return 0;
  }
  if (data_length > 0 && data == NULL) return 0;

  char name[DARTBREW_MAX_CHANNEL_LEN + 1u];
  memcpy(name, channel_utf8, (size_t)channel_length);
  name[channel_length] = '\0';

  dartbrew_channel_handler_fn handler = NULL;
  void* userdata = NULL;
  pthread_mutex_lock(&g_mutex);
  if (g_dart_port == ILLEGAL_PORT || reply_id == 0 ||
      reply_id > UINT32_MAX) {
    pthread_mutex_unlock(&g_mutex);
    return 0;
  }
  const uint64_t token = (((uint64_t)g_generation) << 32) | reply_id;
  for (HandlerNode* node = g_handlers; node != NULL; node = node->next) {
    if (strcmp(node->channel, name) == 0) {
      handler = node->handler;
      userdata = node->userdata;
      break;
    }
  }
  pthread_mutex_unlock(&g_mutex);

  if (handler == NULL) return 0;
  // Dart can pass a null pointer for both null (-1) and empty (0) messages.
  static const uint8_t empty = 0;
  const uint8_t* payload = data_length == 0 ? &empty : data;
  handler(data_length < 0 ? NULL : payload,
          data_length > 0 ? (size_t)data_length : 0u, token, userdata);
  return 1;
}

bool dartbrew_channel_reply(uint64_t reply_id,
                            const uint8_t* data,
                            size_t length) {
  if (length > DARTBREW_MAX_MESSAGE_BYTES) return false;
  if (length > 0 && data == NULL) return false;

  Dart_CObject kind_obj;
  kind_obj.type = Dart_CObject_kInt32;
  kind_obj.value.as_int32 = DARTBREW_KIND_REPLY_TO_DART;

  Dart_CObject id_obj;
  id_obj.type = Dart_CObject_kInt64;

  Dart_CObject payload_obj;
  uint8_t empty_byte = 0;
  if (data == NULL && length == 0) {
    payload_obj.type = Dart_CObject_kNull;
  } else {
    payload_obj.type = Dart_CObject_kTypedData;
    payload_obj.value.as_typed_data.type = Dart_TypedData_kUint8;
    payload_obj.value.as_typed_data.length = (intptr_t)length;
    payload_obj.value.as_typed_data.values =
        length > 0 ? data : &empty_byte;
  }

  Dart_CObject* elements[3] = {&kind_obj, &id_obj, &payload_obj};
  Dart_CObject message;
  message.type = Dart_CObject_kArray;
  message.value.as_array.length = 3;
  message.value.as_array.values = elements;

  pthread_mutex_lock(&g_mutex);
  const uint32_t generation = (uint32_t)(reply_id >> 32);
  const uint32_t request_id = (uint32_t)(reply_id & 0xffffffffu);
  if (generation != g_generation || request_id == 0) {
    pthread_mutex_unlock(&g_mutex);
    return false;
  }
  id_obj.value.as_int64 = (int64_t)request_id;
  Dart_Port_DL port = g_dart_port;
  bool posted = (port != ILLEGAL_PORT && Dart_PostCObject_DL != NULL)
                    ? Dart_PostCObject_DL(port, &message)
                    : false;
  pthread_mutex_unlock(&g_mutex);
  return posted;
}

bool dartbrew_channel_send_to_dart(const char* channel,
                                   const uint8_t* data,
                                   size_t length,
                                   dartbrew_channel_reply_fn on_reply,
                                   void* userdata) {
  if (channel == NULL) return false;
  size_t name_len = strlen(channel);
  if (name_len == 0 || name_len > DARTBREW_MAX_CHANNEL_LEN) return false;
  if (length > DARTBREW_MAX_MESSAGE_BYTES) return false;
  if (length > 0 && data == NULL) return false;

  PendingReplyNode* pending = NULL;
  if (on_reply != NULL) {
    pending = (PendingReplyNode*)malloc(sizeof(PendingReplyNode));
    if (!pending) return false;
  }

  Dart_CObject kind_obj;
  kind_obj.type = Dart_CObject_kInt32;
  kind_obj.value.as_int32 = DARTBREW_KIND_MESSAGE_TO_DART;

  Dart_CObject channel_obj;
  channel_obj.type = Dart_CObject_kString;
  channel_obj.value.as_string = channel;

  Dart_CObject id_obj;
  id_obj.type = Dart_CObject_kInt64;
  id_obj.value.as_int64 = 0;

  Dart_CObject payload_obj;
  uint8_t empty_byte = 0;
  if (data == NULL && length == 0) {
    payload_obj.type = Dart_CObject_kNull;
  } else {
    payload_obj.type = Dart_CObject_kTypedData;
    payload_obj.value.as_typed_data.type = Dart_TypedData_kUint8;
    payload_obj.value.as_typed_data.length = (intptr_t)length;
    payload_obj.value.as_typed_data.values =
        length > 0 ? data : &empty_byte;
  }

  Dart_CObject* elements[4] = {&kind_obj, &channel_obj, &id_obj, &payload_obj};
  Dart_CObject message;
  message.type = Dart_CObject_kArray;
  message.value.as_array.length = 4;
  message.value.as_array.values = elements;

  // Hold g_mutex across insertion and Dart_PostCObject_DL so concurrent
  // dartbrew_channel_shutdown() can never invoke on_reply for a send that
  // returns false. Dart_PostCObject_DL only enqueues into the VM port queue
  // and never re-enters dartbrew_channel.
  pthread_mutex_lock(&g_mutex);
  Dart_Port_DL port = g_dart_port;
  if (port == ILLEGAL_PORT || Dart_PostCObject_DL == NULL) {
    pthread_mutex_unlock(&g_mutex);
    free(pending);
    return false;
  }
  uint64_t reply_id = 0;
  if (pending != NULL) {
    reply_id = g_next_native_reply_id++;
    if (reply_id == 0) reply_id = g_next_native_reply_id++;
    pending->reply_id = reply_id;
    pending->on_reply = on_reply;
    pending->userdata = userdata;
    pending->next = g_pending_replies;
    g_pending_replies = pending;
  }
  id_obj.value.as_int64 = (int64_t)reply_id;

  bool posted = Dart_PostCObject_DL(port, &message);
  if (!posted && pending != NULL) {
    // pending is still at the head of g_pending_replies under g_mutex.
    g_pending_replies = pending->next;
    free(pending);
  }
  pthread_mutex_unlock(&g_mutex);
  return posted;
}

void dartbrew_channel_reply_to_native(uint64_t reply_id,
                                      const uint8_t* data,
                                      intptr_t data_length,
                                      int32_t has_data) {
  if (reply_id == 0) return;
  dartbrew_channel_reply_fn callback = NULL;
  void* userdata = NULL;

  pthread_mutex_lock(&g_mutex);
  PendingReplyNode** cursor = &g_pending_replies;
  while (*cursor != NULL) {
    if ((*cursor)->reply_id == reply_id) {
      PendingReplyNode* found = *cursor;
      *cursor = found->next;
      callback = found->on_reply;
      userdata = found->userdata;
      free(found);
      break;
    }
    cursor = &(*cursor)->next;
  }
  pthread_mutex_unlock(&g_mutex);

  if (callback != NULL) {
    bool valid = has_data != 0 && data_length >= 0 &&
                 (size_t)data_length <= DARTBREW_MAX_MESSAGE_BYTES &&
                 (data_length == 0 || data != NULL);
    size_t len = (valid && data_length > 0) ? (size_t)data_length : 0u;
    static const uint8_t empty = 0;
    const uint8_t* payload =
        (valid && data_length == 0) ? &empty : (valid ? data : NULL);
    callback(payload, len, valid, userdata);
  }
}
