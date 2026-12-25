#ifndef DARTBREW_CHANNEL_H_
#define DARTBREW_CHANNEL_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Native handler invoked when Dart sends a binary message on a channel.
 *
 * [data] is valid only for the duration of the callback (or NULL when Dart
 * sent a null message, in which case [length] is 0). An empty message has a
 * non-NULL pointer and zero length. Treat [reply_id] as an opaque token.
 * Reply in this callback or later from any native thread
 * by calling dartbrew_channel_reply(reply_id, ...).
 */
typedef void (*dartbrew_channel_handler_fn)(const uint8_t* data,
                                            size_t length,
                                            uint64_t reply_id,
                                            void* userdata);

/*
 * Callback invoked on the Dart isolate's thread when Dart replies to a
 * native-to-Dart message sent via dartbrew_channel_send_to_dart.
 */
typedef void (*dartbrew_channel_reply_fn)(const uint8_t* data,
                                          size_t length,
                                          bool has_data,
                                          void* userdata);

/*
 * Registers or removes (handler == NULL) a native handler for [channel].
 * Thread-safe; returns false on invalid channel name or out of memory.
 */
bool dartbrew_channel_set_handler(const char* channel,
                                  dartbrew_channel_handler_fn handler,
                                  void* userdata);

/*
 * Replies to a Dart-to-native channel message identified by [reply_id].
 * Safe to call from any native thread; copies [data] before posting so the
 * caller retains ownership and may free [data] immediately on return.
 * Pass data == NULL (and length == 0) to send a null / unhandled reply.
 * Replies to a messenger that has closed return false.
 */
bool dartbrew_channel_reply(uint64_t reply_id,
                            const uint8_t* data,
                            size_t length);

/*
 * Sends a binary message from native code (on any thread) to a Dart handler
 * registered on [channel]. Copies [data] before posting. If [on_reply] is
 * non-NULL, it will be invoked when Dart completes its reply.
 */
bool dartbrew_channel_send_to_dart(const char* channel,
                                   const uint8_t* data,
                                   size_t length,
                                   dartbrew_channel_reply_fn on_reply,
                                   void* userdata);

/* FFI entry points called by FfiBinaryMessenger in Dart.
 * Only one messenger may own the process port at a time. Close it before
 * initializing another. Each Dart request must carry a positive reply ID.
 */
int32_t dartbrew_channel_init(void* dart_api_dl_data, int64_t dart_port);
void dartbrew_channel_shutdown(void);
int32_t dartbrew_channel_send_to_native(const uint8_t* channel_utf8,
                                        intptr_t channel_length,
                                        const uint8_t* data,
                                        intptr_t data_length,
                                        uint64_t reply_id);
void dartbrew_channel_reply_to_native(uint64_t reply_id,
                                      const uint8_t* data,
                                      intptr_t data_length,
                                      int32_t has_data);
uint8_t* dartbrew_channel_alloc(intptr_t size);
void dartbrew_channel_free(uint8_t* ptr);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* DARTBREW_CHANNEL_H_ */
