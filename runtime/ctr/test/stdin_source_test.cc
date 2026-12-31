#include "keyboard.h"
#include "stdin_source.h"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>

namespace {
// Host-link stand-in: what the host sent, delivered in one read.
struct HostLink final : ctr::Source {
  intptr_t Read(uint8_t* buffer, intptr_t length) override {
    ++reads;
    if (sent.empty() || stopped) return 0;
    const size_t count = std::min(sent.size(), static_cast<size_t>(length));
    memcpy(buffer, sent.data(), count);
    sent.erase(0, count);
    return static_cast<intptr_t>(count);
  }
  void StopReading() override { stopped = true; }
  void ResetReading() override {
    stopped = false;
    ++resets;
  }
  std::string sent;
  int reads = 0;
  int resets = 0;
  bool stopped = false;
};
// stdin.readLineSync(): one byte at a time up to LF; false at end of input.
bool ReadLine(ctr::StdinSource& input, std::string* line) {
  line->clear();
  uint8_t byte;
  while (input.Read(&byte, 1) == 1) {
    if (byte == '\n') return true;
    *line += static_cast<char>(byte);
  }
  return !line->empty();
}
bool Entry(std::string* line) {
  *line = "typed";
  return true;
}

struct BlockingPromptState {
  std::mutex mutex;
  std::condition_variable cv;
  bool entered = false;
  bool released = false;
};
BlockingPromptState g_blocking;
bool BlockingPrompt(std::string* line) {
  {
    std::lock_guard<std::mutex> lock(g_blocking.mutex);
    g_blocking.entered = true;
    g_blocking.cv.notify_all();
  }
  {
    std::unique_lock<std::mutex> lock(g_blocking.mutex);
    g_blocking.cv.wait(lock, [] { return g_blocking.released; });
  }
  *line = "late";
  return true;
}
}  // namespace

int main() {
  // Host-link stdin reaches the reader line by line from one link read.
  HostLink link;
  link.sent = "first\nsecond\n";
  ctr::StdinSource from_host(link);
  std::string line;
  assert(ReadLine(from_host, &line) && line == "first");
  assert(ReadLine(from_host, &line) && line == "second");
  assert(link.reads == 1);
  assert(!ReadLine(from_host, &line));
  from_host.Stop();
  assert(link.stopped);

  // Invalid read requests return 0 immediately without calling the source or
  // touching the caller's buffer.
  HostLink guarded_link;
  guarded_link.sent = "ignored";
  ctr::StdinSource guarded(guarded_link);
  uint8_t sentinel = 0x5A;
  assert(guarded.Read(&sentinel, 0) == 0);
  assert(guarded.Read(&sentinel, -4) == 0);
  assert(guarded.Read(nullptr, 8) == 0);
  assert(sentinel == 0x5A);
  assert(guarded_link.reads == 0);

  // Source errors (-1) propagate directly to the caller.
  struct FailingSource final : ctr::Source {
    intptr_t Read(uint8_t*, intptr_t) override { return -1; }
    void StopReading() override {}
  };
  FailingSource failing_source;
  ctr::StdinSource failing(failing_source);
  uint8_t scratch[4];
  assert(failing.Read(scratch, sizeof(scratch)) == -1);

  // Payloads larger than the 4096-byte internal buffer span multiple reads
  // and come back intact.
  HostLink bulk_link;
  std::string expected;
  expected.reserve(10000);
  for (size_t i = 0; i < 10000; ++i) expected.push_back(static_cast<char>('a' + (i % 26)));
  bulk_link.sent = expected;
  ctr::StdinSource bulk(bulk_link);
  std::string actual;
  uint8_t chunk[513];
  for (intptr_t got; (got = bulk.Read(chunk, sizeof(chunk))) > 0;)
    actual.append(reinterpret_cast<char*>(chunk), static_cast<size_t>(got));
  assert(actual == expected);
  assert(bulk_link.reads >= 3);

  // Keyboard stdin: the reader waits while the main loop shows the keyboard.
  ctr::Keyboard keyboard(Entry);
  ctr::StdinSource from_keyboard(keyboard);
  std::atomic<bool> finished{false};
  std::string typed;
  std::thread reader([&] {
    assert(ReadLine(from_keyboard, &typed));
    finished = true;
  });
  while (!finished) {
    if (!keyboard.Serve()) std::this_thread::yield();
  }
  reader.join();
  assert(typed == "typed");

  // Stop releases a reader waiting on the keyboard while Serve() is blocked
  // in the prompt, and late prompt output arriving afterward is discarded.
  ctr::Keyboard blocking_keyboard(BlockingPrompt);
  ctr::StdinSource blocked_stdin(blocking_keyboard);
  std::thread waiting([&] {
    uint8_t byte;
    assert(blocked_stdin.Read(&byte, 1) == 0);
  });
  std::thread server([&] {
    while (!blocking_keyboard.Serve()) std::this_thread::yield();
  });
  {
    std::unique_lock<std::mutex> lock(g_blocking.mutex);
    g_blocking.cv.wait(lock, [] { return g_blocking.entered; });
  }
  blocked_stdin.Stop();
  waiting.join();
  {
    std::lock_guard<std::mutex> lock(g_blocking.mutex);
    g_blocking.released = true;
    g_blocking.cv.notify_all();
  }
  server.join();
  uint8_t byte;
  assert(blocked_stdin.Read(&byte, 1) == 0);
  assert(!blocking_keyboard.Serve());

  // Reset() discards buffered unread bytes and re-arms the underlying keyboard.
  HostLink reset_link;
  reset_link.sent = "stale\n";
  ctr::StdinSource reset_host(reset_link);
  uint8_t one_byte = 0;
  assert(reset_host.Read(&one_byte, 1) == 1 && one_byte == 's');
  reset_host.Stop();
  assert(reset_host.Read(&one_byte, 1) == 1 && one_byte == 't');
  reset_host.Reset();
  assert(reset_link.resets == 1);
  assert(!reset_link.stopped);
  reset_link.sent = "next\n";
  std::string next_line;
  assert(ReadLine(reset_host, &next_line) && next_line == "next");

  blocking_keyboard.ResetReading();
  g_blocking.entered = false;
  g_blocking.released = true;
  std::string after_reset;
  std::atomic<bool> reset_done{false};
  std::thread reset_reader([&] {
    assert(ReadLine(blocked_stdin, &after_reset));
    reset_done = true;
  });
  while (!reset_done) {
    if (!blocking_keyboard.Serve()) std::this_thread::yield();
  }
  reset_reader.join();
  assert(after_reset == "late");
}
