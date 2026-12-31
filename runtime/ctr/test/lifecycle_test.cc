#include "lifecycle.h"
#include <cassert>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>
#include "isolate_context.h"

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

  // IsolateGroupContext restart gating and child isolate registry.
  {
    ctr::IsolateGroupContext ctx;
    assert(ctx.TryAcquireChildSlot());
    int dummy_a = 1;
    ctx.RegisterChildIsolate(&dummy_a);
    ctx.BeginRestart();
    assert(!ctx.TryAcquireChildSlot());
    int killed = 0;
    ctx.KillActiveChildren([&](void* child) {
      assert(child == &dummy_a);
      ++killed;
    });
    assert(killed == 1);
    ctx.UnregisterChildIsolate(&dummy_a);
    ctx.ReleaseChildSlot();
    killed = 0;
    ctx.KillActiveChildren([&](void*) { ++killed; });
    assert(killed == 0);
    ctx.EndRestart();
    assert(ctx.TryAcquireChildSlot());
    ctx.ReleaseChildSlot();
  }

  // VM Service mode: stay_resident idle hold + remote exit -> pass.
  {
    struct ResidentVM final : ctr::Application {
      std::mutex mutex;
      std::condition_variable cv;
      std::vector<std::string> states;
      int bootstraps = 0;
      int shutdowns = 0;
      int resets = 0;
      int prepares = 0;
      bool prepare_ok = true;
      bool fail_bootstrap_once = false;
      int exit_code_to_trigger = -1;
      ctr::Runner* runner = nullptr;
      bool Bootstrap() override {
        ++bootstraps;
        if (fail_bootstrap_once) {
          fail_bootstrap_once = false;
          return false;
        }
        return true;
      }
      bool HasLivePorts() override { return exit_code_to_trigger >= 0; }
      bool HandleMessage() override {
        if (exit_code_to_trigger >= 0) {
          const int code = exit_code_to_trigger;
          exit_code_to_trigger = -1;
          runner->Exit(code);
          return false;
        }
        return false;
      }
      void ShutdownIsolate() override { ++shutdowns; }
      bool PrepareRestart(
          std::shared_ptr<const ctr::KernelBuffer>) override {
        ++prepares;
        return prepare_ok;
      }
      void ResetGeneration() override { ++resets; }
      void OnIsolateState(const char* state) override {
        std::lock_guard<std::mutex> lock(mutex);
        states.emplace_back(state);
        cv.notify_all();
      }
      void WaitStateCount(size_t count) {
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [&] { return states.size() >= count; });
      }
    };

    // Clean completion with stay_resident emits running -> idle, remote exit passes.
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      std::thread controller([&] {
        vm.WaitStateCount(2);
        r.RequestRemoteExit();
      });
      const ctr::RunOptions opts{true, true};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(vm.states == (std::vector<std::string>{"running", "idle"}));
      assert(vm.shutdowns == 1);
    }

    // RequestStop while idle returns incomplete (distinct from remote exit).
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      std::thread controller([&] {
        vm.WaitStateCount(2);
        r.RequestStop();
      });
      const ctr::RunOptions opts{true, true};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::incomplete));
      controller.join();
    }

    // Crash via exit(7) -> crashed -> failed PrepareRestart stays crashed ->
    // valid restart resets generation -> running -> clean exit (non-resident).
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      vm.exit_code_to_trigger = 7;
      vm.prepare_ok = false;
      r.Notify();
      std::thread controller([&] {
        vm.WaitStateCount(2);  // running, crashed
        r.RequestRestart(std::make_shared<ctr::KernelBuffer>());
        vm.WaitStateCount(3);  // crashed again because prepare failed
        vm.prepare_ok = true;
        r.RequestRestart(std::make_shared<ctr::KernelBuffer>());
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(vm.bootstraps == 2);
      assert(vm.resets == 1);
      assert(vm.prepares == 2);
      assert(vm.shutdowns == 2);
      assert(vm.states == (std::vector<std::string>{
                              "running", "crashed", "crashed", "running"}));
    }

    // Failed bootstrap emits crashed and accepts restart cleanly.
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      vm.fail_bootstrap_once = true;
      std::thread controller([&] {
        vm.WaitStateCount(1);  // crashed
        r.RequestRestart(std::make_shared<ctr::KernelBuffer>());
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(vm.bootstraps == 2 && vm.resets == 1);
      assert(vm.states == (std::vector<std::string>{"crashed", "running"}));
    }

    // RequestRestartAndWait: rejected PrepareRestart returns false with error,
    // then a valid restart completes only after ResetGeneration() runs.
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      vm.exit_code_to_trigger = 7;
      vm.prepare_ok = false;
      r.Notify();
      std::string fail_error;
      std::string ok_error = "untouched";
      bool first_ok = true;
      bool second_ok = false;
      int resets_seen_on_return = -1;
      std::thread controller([&] {
        vm.WaitStateCount(2);  // running, crashed
        first_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &fail_error, 2000);
        vm.prepare_ok = true;
        second_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &ok_error, 2000);
        resets_seen_on_return = vm.resets;
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(!first_ok);
      assert(fail_error == "Child isolates did not exit before restart");
      assert(second_ok);
      assert(ok_error == "untouched");
      assert(resets_seen_on_return == 1);
      assert(vm.bootstraps == 2 && vm.prepares == 2);
    }

    // RequestRestartAndWait times out when no runner consumes it, clearing the
    // pending request so a subsequent Run() does not perform a ghost restart.
    {
      exit_code_setting = 0;
      ctr::Runner r;
      std::string timeout_error;
      const bool ok = r.RequestRestartAndWait(
          std::make_shared<ctr::KernelBuffer>(), &timeout_error, 30);
      assert(!ok);
      assert(timeout_error == "Timed out waiting for restart");
      ResidentVM vm;
      vm.runner = &r;
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      assert(vm.bootstraps == 1 && vm.prepares == 0 && vm.resets == 0);
    }

    // BeginShutdown fails an in-flight RequestRestartAndWait and rejects
    // subsequent requests immediately.
    {
      ctr::Runner r;
      std::string pending_error;
      bool pending_ok = true;
      std::mutex ready_mutex;
      std::condition_variable ready_cv;
      bool started = false;
      std::thread waiter([&] {
        {
          std::lock_guard<std::mutex> lock(ready_mutex);
          started = true;
          ready_cv.notify_all();
        }
        pending_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &pending_error, 5000);
      });
      {
        std::unique_lock<std::mutex> lock(ready_mutex);
        ready_cv.wait(lock, [&] { return started; });
      }
      r.BeginShutdown();
      waiter.join();
      assert(!pending_ok);
      assert(pending_error == "VM service shutting down");

      std::string after_error;
      assert(!r.RequestRestartAndWait(std::make_shared<ctr::KernelBuffer>(),
                                      &after_error, 5000));
      assert(after_error == "VM service shutting down");
    }

    // Concurrent BeginShutdown while Runner::Run is parked in restart loop
    // wakes the runner and fails any queued request.
    {
      exit_code_setting = 0;
      ctr::Runner r;
      ResidentVM vm;
      vm.runner = &r;
      std::thread controller([&] {
        vm.WaitStateCount(2);  // running, idle
        r.BeginShutdown();
      });
      const ctr::RunOptions opts{true, true};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
    }

    // on_queued runs after pending_restart_ is published so a stdin-interrupted
    // clean exit in non-resident mode still restarts gen 2 instead of exiting.
    {
      struct OnQueuedVM final : ctr::Application {
        std::mutex mutex;
        std::condition_variable cv;
        bool in_message = false;
        bool queued = false;
        bool live = true;
        int bootstraps = 0;
        int resets = 0;
        bool Bootstrap() override {
          ++bootstraps;
          if (bootstraps >= 2) live = false;
          return true;
        }
        bool HasLivePorts() override { return live; }
        bool HandleMessage() override {
          {
            std::unique_lock<std::mutex> lock(mutex);
            in_message = true;
            cv.notify_all();
            cv.wait(lock, [&] { return queued; });
          }
          live = false;
          return true;
        }
        void ShutdownIsolate() override {}
        bool PrepareRestart(
            std::shared_ptr<const ctr::KernelBuffer>) override {
          return true;
        }
        void ResetGeneration() override { ++resets; }
      };
      exit_code_setting = 0;
      ctr::Runner r;
      OnQueuedVM vm;
      r.Notify();
      bool restart_ok = false;
      bool on_queued_called = false;
      std::string err;
      std::thread controller([&] {
        {
          std::unique_lock<std::mutex> lock(vm.mutex);
          vm.cv.wait(lock, [&] { return vm.in_message; });
        }
        restart_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &err, 2000, [&] {
              std::lock_guard<std::mutex> lock(vm.mutex);
              on_queued_called = true;
              vm.queued = true;
              vm.cv.notify_all();
            });
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(on_queued_called);
      assert(restart_ok);
      assert(vm.bootstraps == 2);
      assert(vm.resets == 1);
    }

    // Timeout during ShutdownIsolate emits "crashed" (never leaves host
    // stuck at "running") and accepts a subsequent valid restart.
    {
      struct SlowShutdownVM final : ctr::Application {
        std::mutex mutex;
        std::condition_variable cv;
        std::vector<std::string> states;
        bool in_shutdown = false;
        bool release_shutdown = false;
        bool live = true;
        int bootstraps = 0;
        int resets = 0;
        bool Bootstrap() override {
          ++bootstraps;
          if (bootstraps == 2) live = false;
          return true;
        }
        bool HasLivePorts() override { return live; }
        bool HandleMessage() override { return true; }
        void ShutdownIsolate() override {
          if (bootstraps == 1) {
            std::unique_lock<std::mutex> lock(mutex);
            in_shutdown = true;
            cv.notify_all();
            cv.wait(lock, [&] { return release_shutdown; });
          }
        }
        bool PrepareRestart(
            std::shared_ptr<const ctr::KernelBuffer>) override {
          return true;
        }
        void ResetGeneration() override { ++resets; }
        void OnIsolateState(const char* state) override {
          std::lock_guard<std::mutex> lock(mutex);
          states.emplace_back(state);
          cv.notify_all();
        }
      };
      exit_code_setting = 0;
      ctr::Runner r;
      SlowShutdownVM vm;
      bool timed_out_ok = true;
      bool second_ok = false;
      std::string err1;
      std::string err2;
      std::thread controller([&] {
        {
          std::unique_lock<std::mutex> lock(vm.mutex);
          vm.cv.wait(lock, [&] { return vm.states.size() >= 1; });
        }
        timed_out_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &err1, 50);
        {
          std::lock_guard<std::mutex> lock(vm.mutex);
          vm.release_shutdown = true;
          vm.cv.notify_all();
        }
        {
          std::unique_lock<std::mutex> lock(vm.mutex);
          vm.cv.wait(lock, [&] { return vm.states.size() >= 2; });
        }
        second_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &err2, 2000);
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(!timed_out_ok);
      assert(err1 == "Timed out waiting for restart");
      assert(second_ok);
      assert(vm.bootstraps == 2);
      assert(vm.resets == 1);
      assert(vm.states ==
             (std::vector<std::string>{"running", "crashed", "running"}));
    }

    // Timeout during PrepareRestart and during ResetGeneration must NOT
    // ghost-bootstrap the cancelled kernel, must release it via
    // ShutdownIsolate(), and must emit "crashed".
    for (int block_stage = 0; block_stage < 2; ++block_stage) {
      struct SlowPhaseVM final : ctr::Application {
        std::mutex mutex;
        std::condition_variable cv;
        std::vector<std::string> states;
        int block_stage = 0;
        bool entered = false;
        bool release = false;
        int bootstraps = 0;
        int shutdowns = 0;
        bool Bootstrap() override {
          ++bootstraps;
          return true;
        }
        bool HasLivePorts() override { return true; }
        bool HandleMessage() override { return true; }
        void ShutdownIsolate() override { ++shutdowns; }
        bool PrepareRestart(
            std::shared_ptr<const ctr::KernelBuffer>) override {
          if (block_stage == 0) {
            std::unique_lock<std::mutex> lock(mutex);
            entered = true;
            cv.notify_all();
            cv.wait(lock, [&] { return release; });
          }
          return true;
        }
        void ResetGeneration() override {
          if (block_stage == 1) {
            std::unique_lock<std::mutex> lock(mutex);
            entered = true;
            cv.notify_all();
            cv.wait(lock, [&] { return release; });
          }
        }
        void OnIsolateState(const char* state) override {
          std::lock_guard<std::mutex> lock(mutex);
          states.emplace_back(state);
          cv.notify_all();
        }
      };
      exit_code_setting = 0;
      ctr::Runner r;
      SlowPhaseVM vm;
      vm.block_stage = block_stage;
      bool timed_out_ok = true;
      std::string err;
      std::thread controller([&] {
        {
          std::unique_lock<std::mutex> lock(vm.mutex);
          vm.cv.wait(lock, [&] { return vm.states.size() >= 1; });
        }
        timed_out_ok = r.RequestRestartAndWait(
            std::make_shared<ctr::KernelBuffer>(), &err, 50);
        {
          std::lock_guard<std::mutex> lock(vm.mutex);
          vm.release = true;
          vm.cv.notify_all();
        }
        {
          std::unique_lock<std::mutex> lock(vm.mutex);
          vm.cv.wait(lock, [&] { return vm.states.size() >= 2; });
        }
        r.BeginShutdown();
      });
      const ctr::RunOptions opts{true, false};
      assert(Is(r.Run(vm, ExitCodeSetting, opts), ctr::Outcome::pass));
      controller.join();
      assert(!timed_out_ok);
      assert(err == "Timed out waiting for restart");
      assert(vm.bootstraps == 1);
      assert(vm.shutdowns == 2);
      assert(vm.states == (std::vector<std::string>{"running", "crashed"}));
    }
  }
}
