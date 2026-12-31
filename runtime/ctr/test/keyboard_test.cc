#include "keyboard.h"
#include <atomic>
#include <cassert>
#include <condition_variable>
#include <mutex>
#include <string>
#include <thread>

namespace {
int prompts = 0;
bool Entries(std::string* line) {
  ++prompts;
  if (prompts == 1) { *line = "hello"; return true; }
  if (prompts == 2) { *line = ""; return true; }
  return false;  // Cancelled.
}
bool Never(std::string*) {
  assert(false);
  return false;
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

struct GenPromptState {
  std::mutex mutex;
  std::condition_variable cv;
  int call = 0;
  bool first_entered = false;
  bool first_release = false;
  bool first_return = true;
};
GenPromptState g_gen;
bool GenPrompt(std::string* line) {
  int current = 0;
  {
    std::lock_guard<std::mutex> lock(g_gen.mutex);
    current = ++g_gen.call;
    if (current == 1) {
      g_gen.first_entered = true;
      g_gen.cv.notify_all();
    }
  }
  if (current == 1) {
    std::unique_lock<std::mutex> lock(g_gen.mutex);
    g_gen.cv.wait(lock, [] { return g_gen.first_release; });
    *line = "stale";
    return g_gen.first_return;
  }
  *line = "fresh";
  return true;
}
}  // namespace

int main() {
  // A program that never reads never opens the keyboard.
  ctr::Keyboard idle(Never);
  assert(!idle.Serve());

  // Zero/negative lengths and null buffers return 0 immediately without
  // blocking, touching the buffer, or opening the keyboard.
  uint8_t sentinel = 0x5A;
  assert(idle.Read(&sentinel, 0) == 0);
  assert(idle.Read(&sentinel, -4) == 0);
  assert(idle.Read(nullptr, 8) == 0);
  assert(sentinel == 0x5A);
  assert(!idle.Serve());

  // Each entry is one line; cancelling ends the input for good.
  ctr::Keyboard keyboard(Entries);
  std::string text;
  std::atomic<bool> finished{false};
  std::thread reader([&] {
    uint8_t buffer[3];
    for (intptr_t got; (got = keyboard.Read(buffer, sizeof(buffer))) > 0;)
      text.append(reinterpret_cast<char*>(buffer), got);
    finished = true;
  });
  // The main loop serves requests as they come.
  while (!finished) {
    if (!keyboard.Serve()) std::this_thread::yield();
  }
  reader.join();
  assert(text == "hello\n\n");
  assert(prompts == 3);
  uint8_t byte;
  assert(keyboard.Read(&byte, 1) == 0);
  assert(!keyboard.Serve());

  // StopReading releases a waiting reader while Serve() is blocked in the
  // prompt, and late prompt output arriving afterward is discarded.
  ctr::Keyboard stopped(BlockingPrompt);
  std::thread waiting([&] {
    uint8_t value;
    assert(stopped.Read(&value, 1) == 0);
  });
  std::thread server([&] {
    while (!stopped.Serve()) std::this_thread::yield();
  });
  {
    std::unique_lock<std::mutex> lock(g_blocking.mutex);
    g_blocking.cv.wait(lock, [] { return g_blocking.entered; });
  }
  stopped.StopReading();
  waiting.join();
  {
    std::lock_guard<std::mutex> lock(g_blocking.mutex);
    g_blocking.released = true;
    g_blocking.cv.notify_all();
  }
  server.join();
  assert(stopped.Read(&byte, 1) == 0);
  assert(!stopped.Serve());

  // ResetReading() while Serve() is blocked in an older prompt prevents the
  // stale prompt result (whether confirmed or cancelled) from corrupting the
  // new generation.
  for (const bool first_return : {true, false}) {
    {
      std::lock_guard<std::mutex> lock(g_gen.mutex);
      g_gen.call = 0;
      g_gen.first_entered = false;
      g_gen.first_release = false;
      g_gen.first_return = first_return;
    }
    ctr::Keyboard kb(GenPrompt);
    std::atomic<bool> gen1_done{false};
    std::thread gen1_reader([&] {
      uint8_t value = 0;
      assert(kb.Read(&value, 1) == 0);
      gen1_done = true;
    });
    std::thread gen1_server([&] {
      while (!kb.Serve()) std::this_thread::yield();
    });
    {
      std::unique_lock<std::mutex> lock(g_gen.mutex);
      g_gen.cv.wait(lock, [] { return g_gen.first_entered; });
    }
    kb.StopReading();
    gen1_reader.join();
    assert(gen1_done);

    // Start generation 2 while generation 1's prompt is still in flight.
    kb.ResetReading();
    std::string gen2_text;
    std::atomic<bool> gen2_done{false};
    std::thread gen2_reader([&] {
      uint8_t buf[16];
      const intptr_t got = kb.Read(buf, sizeof(buf));
      assert(got > 0);
      gen2_text.assign(reinterpret_cast<char*>(buf), static_cast<size_t>(got));
      gen2_done = true;
    });
    // Wait until generation 2 has queued its request before releasing gen 1.
    // Release gen 1 and let it finish; it must neither store "stale\n" nor
    // mark generation 2 as ended or clear generation 2's request.
    {
      std::lock_guard<std::mutex> lock(g_gen.mutex);
      g_gen.first_release = true;
      g_gen.cv.notify_all();
    }
    gen1_server.join();
    while (!gen2_done) {
      if (!kb.Serve()) std::this_thread::yield();
    }
    gen2_reader.join();
    assert(gen2_text == "fresh\n");
  }
}
