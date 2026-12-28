#include "lifecycle.h"
#include <cassert>
#include <condition_variable>
#include <mutex>
#include <optional>
#include <thread>

struct VM : ctr::Application {
  bool bootstrap = true, live = true, error = false;
  int messages = 0;
  // exit(code) during this message: the hook runs, then the isolate unwinds
  // with an error, as Process_Exit does on CTR.
  int exit_at = 0;
  int64_t exit_code = 0;
  ctr::Runner* runner = nullptr;
  int shutdowns = 0;
  bool Bootstrap() override { return bootstrap; }
  bool HasLivePorts() override { return live; }
  bool HandleMessage() override {
    ++messages;
    if (messages == exit_at) {
      runner->Exit(exit_code);
      return false;
    }
    if (messages == 2) live = false;
    return !error;
  }
  void ShutdownIsolate() override { ++shutdowns; }
};
// dart:io's exitCode as the program left it.
int exit_code_setting = 0;
int ExitCodeSetting() { return exit_code_setting; }
bool Is(const ctr::Completion& completion, ctr::Outcome outcome,
        std::optional<int64_t> exit_code = std::nullopt) {
  return completion.outcome == outcome && completion.exit_code == exit_code;
}
int main() {
  ctr::Runner runner;
  VM vm;
  // Main returning is not a completion signal: the live port survives it.
  runner.Notify(); runner.Notify();
  assert(Is(runner.Run(vm, ExitCodeSetting), ctr::Outcome::pass));
  assert(vm.messages == 2);
  assert(vm.shutdowns == 1);
  runner.Shutdown(vm);
  assert(vm.shutdowns == 1);
  ctr::Runner failed;
  VM partial; partial.bootstrap = false;
  assert(Is(failed.Run(partial, ExitCodeSetting), ctr::Outcome::fail));
  assert(partial.shutdowns == 1);
  ctr::Runner uncaught;
  VM bad; bad.error = true; uncaught.Notify();
  assert(Is(uncaught.Run(bad, ExitCodeSetting), ctr::Outcome::fail));
  ctr::Runner stopped;
  VM periodic; stopped.RequestStop();
  assert(Is(stopped.Run(periodic, ExitCodeSetting), ctr::Outcome::incomplete));
  assert(periodic.messages == 0 && periodic.live);
  assert(!stopped.exited());

  // exit(0) ends the run as a pass, without handling the pending messages.
  ctr::Runner exiting;
  VM zero; zero.runner = &exiting; zero.exit_at = 1;
  exiting.Notify(); exiting.Notify(); exiting.Notify();
  assert(Is(exiting.Run(zero, ExitCodeSetting), ctr::Outcome::pass, 0));
  assert(zero.messages == 1 && exiting.exited());
  assert(zero.shutdowns == 1);
  // Any other code fails carrying the code.
  ctr::Runner failing;
  VM three; three.runner = &failing; three.exit_at = 1; three.exit_code = 3;
  failing.Notify();
  assert(Is(failing.Run(three, ExitCodeSetting), ctr::Outcome::fail, 3));
  assert(failing.exited());

  // A program that returns normally with a nonzero exitCode fails carrying it.
  exit_code_setting = 3;
  ctr::Runner returning;
  VM normal; returning.Notify(); returning.Notify();
  assert(Is(returning.Run(normal, ExitCodeSetting), ctr::Outcome::fail, 3));
  // exit(n) decides over exitCode, and exitCode never turns a failure or a
  // stop into a different completion.
  ctr::Runner exit_wins;
  VM exited; exited.runner = &exit_wins; exited.exit_at = 1;
  exit_wins.Notify();
  assert(Is(exit_wins.Run(exited, ExitCodeSetting), ctr::Outcome::pass, 0));
  ctr::Runner still_failed;
  VM error; error.error = true; still_failed.Notify();
  assert(Is(still_failed.Run(error, ExitCodeSetting), ctr::Outcome::fail));
  ctr::Runner still_stopped;
  VM stopping; still_stopped.RequestStop();
  assert(Is(still_stopped.Run(stopping, ExitCodeSetting), ctr::Outcome::incomplete));

  // A child isolate thread calling Exit(code) while the main isolate is parked
  // waiting for messages must wake Runner::Run without deadlock.
  struct BlockingVM final : ctr::Application {
    std::mutex mutex;
    std::condition_variable cv;
    bool ready = false;
    bool bootstrapped = false;
    bool signal_in_message = false;
    int messages = 0;
    int shutdowns = 0;
    bool Bootstrap() override {
      bootstrapped = true;
      return true;
    }
    bool HasLivePorts() override {
      if (!signal_in_message && bootstrapped) {
        std::lock_guard<std::mutex> lock(mutex);
        ready = true;
        cv.notify_all();
      }
      return true;
    }
    bool HandleMessage() override {
      ++messages;
      if (signal_in_message) {
        std::lock_guard<std::mutex> lock(mutex);
        ready = true;
        cv.notify_all();
      }
      return true;
    }
    void ShutdownIsolate() override { ++shutdowns; }
    void WaitReady() {
      std::unique_lock<std::mutex> lock(mutex);
      cv.wait(lock, [this] { return ready; });
    }
  };
  {
    ctr::Runner cross_thread;
    BlockingVM idle;
    std::thread child([&]() {
      idle.WaitReady();
      cross_thread.Exit(7);
    });
    assert(Is(cross_thread.Run(idle, ExitCodeSetting), ctr::Outcome::fail, 7));
    child.join();
    assert(cross_thread.exited());
    assert(idle.shutdowns == 1);
  }
  {
    ctr::Runner cross_thread_zero;
    BlockingVM idle;
    std::thread child([&]() {
      idle.WaitReady();
      cross_thread_zero.Exit(0);
    });
    assert(Is(cross_thread_zero.Run(idle, ExitCodeSetting),
              ctr::Outcome::pass, 0));
    child.join();
    assert(cross_thread_zero.exited());
    assert(idle.shutdowns == 1);
  }
  {
    ctr::Runner after_message;
    BlockingVM idle;
    idle.signal_in_message = true;
    after_message.Notify();
    std::thread child([&]() {
      idle.WaitReady();
      after_message.Exit(5);
    });
    assert(Is(after_message.Run(idle, ExitCodeSetting), ctr::Outcome::fail, 5));
    child.join();
    assert(after_message.exited());
    assert(idle.messages == 1);
    assert(idle.shutdowns == 1);
  }

  // First Exit() wins; an Exit(7) firing during Shutdown() after normal
  // completion still reports fail with exit code 7 (never pass with 7).
  {
    struct ShutdownExitVM final : ctr::Application {
      ctr::Runner* runner = nullptr;
      bool Bootstrap() override { return true; }
      bool HasLivePorts() override { return false; }
      bool HandleMessage() override { return true; }
      void ShutdownIsolate() override {
        runner->Exit(7);
        runner->Exit(0);
      }
    };
    ctr::Runner shutdown_race;
    ShutdownExitVM vm;
    vm.runner = &shutdown_race;
    assert(Is(shutdown_race.Run(vm, ExitCodeSetting), ctr::Outcome::fail, 7));
  }
  // A late child exit(0) firing during Shutdown() after a main-isolate failure
  // or stop must never mask the failure/stop as Outcome::pass.
  {
    struct FailThenChildExitZeroVM final : ctr::Application {
      ctr::Runner* runner = nullptr;
      bool Bootstrap() override { return true; }
      bool HasLivePorts() override { return true; }
      bool HandleMessage() override { return false; }
      void ShutdownIsolate() override { runner->Exit(0); }
    };
    ctr::Runner failed_race;
    FailThenChildExitZeroVM vm;
    vm.runner = &failed_race;
    failed_race.Notify();
    assert(Is(failed_race.Run(vm, ExitCodeSetting), ctr::Outcome::fail));
  }
  {
    struct StopThenChildExitZeroVM final : ctr::Application {
      ctr::Runner* runner = nullptr;
      bool Bootstrap() override { return true; }
      bool HasLivePorts() override { return true; }
      bool HandleMessage() override { return true; }
      void ShutdownIsolate() override { runner->Exit(0); }
    };
    ctr::Runner stopped_race;
    StopThenChildExitZeroVM vm;
    vm.runner = &stopped_race;
    stopped_race.RequestStop();
    assert(
      Is(stopped_race.Run(vm, ExitCodeSetting), ctr::Outcome::incomplete));
  }
}
