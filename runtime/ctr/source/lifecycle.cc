#include "lifecycle.h"
#include <chrono>
namespace ctr {
namespace {
void FailRequestLocked(RestartRequest& request, const char* message) {
  if (!request.done) {
    request.ok = false;
    request.error = message;
    request.done = true;
  }
}
}  // namespace
void Runner::Notify() { Lock guard(lock_); ++pending_; changed_.Signal(); }
void Runner::RequestStop() { Lock guard(lock_); stop_ = true; changed_.Signal(); }
void Runner::RequestRemoteExit() {
  Lock guard(lock_);
  remote_exit_ = true;
  changed_.Signal();
}
void Runner::RequestRestart(std::shared_ptr<const KernelBuffer> kernel) {
  auto request = std::make_shared<RestartRequest>();
  request->kernel = std::move(kernel);
  Lock guard(lock_);
  if (shutting_down_) return;
  if (pending_restart_) {
    FailRequestLocked(*pending_restart_,
                      "Superseded by a newer restart request");
  }
  pending_restart_ = std::move(request);
  changed_.Signal();
}
bool Runner::RequestRestartAndWait(std::shared_ptr<const KernelBuffer> kernel,
                                   std::string* error_out,
                                   int timeout_ms,
                                   std::function<void()> on_queued) {
  auto request = std::make_shared<RestartRequest>();
  request->kernel = std::move(kernel);
  Lock guard(lock_);
  if (shutting_down_) {
    if (error_out) *error_out = "VM service shutting down";
    return false;
  }
  if (pending_restart_) {
    FailRequestLocked(*pending_restart_,
                      "Superseded by a newer restart request");
  }
  pending_restart_ = request;
  changed_.Signal();
  if (on_queued) on_queued();

  if (timeout_ms < 0) timeout_ms = 0;
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(timeout_ms);
  while (!request->done && !shutting_down_) {
    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) break;
    const int64_t remaining_ms =
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now)
            .count();
    changed_.Wait(lock_, remaining_ms > 0 ? remaining_ms : 1);
  }
  if (!request->done) {
    if (shutting_down_) {
      FailRequestLocked(*request, "VM service shutting down");
      if (pending_restart_ == request) pending_restart_.reset();
    } else {
      request->cancelled = true;
      FailRequestLocked(*request, "Timed out waiting for restart");
      if (pending_restart_ == request) pending_restart_.reset();
      if (error_out) *error_out = request->error;
      return false;
    }
  }
  if (!request->ok && error_out) {
    *error_out = request->error;
  }
  return request->ok;
}
void Runner::BeginShutdown() {
  Lock guard(lock_);
  shutting_down_ = true;
  if (pending_restart_) {
    FailRequestLocked(*pending_restart_, "VM service shutting down");
    pending_restart_.reset();
  }
  changed_.Signal();
}
void Runner::Fail() { Lock guard(lock_); failed_ = true; changed_.Signal(); }
void Runner::Exit(int64_t code) {
  Lock guard(lock_);
  if (exited_) return;
  exited_ = true;
  exit_code_ = code;
  changed_.Signal();
}
bool Runner::exited() {
  Lock guard(lock_);
  return exited_;
}
Completion Runner::Run(Application& app,
                       int (*read_exit_code)(),
                       const RunOptions& options) {
  struct PendingRestartGuard {
    Runner& runner;
    std::shared_ptr<RestartRequest> active;
    void FailLocked(const char* message) {
      if (!active && !runner.pending_restart_) return;
      if (active) {
        FailRequestLocked(*active, message);
        active.reset();
      }
      if (runner.pending_restart_) {
        FailRequestLocked(*runner.pending_restart_, message);
        runner.pending_restart_.reset();
      }
      runner.changed_.Signal();
    }
    void Fail(const char* message) {
      Lock guard(runner.lock_);
      FailLocked(message);
    }
    ~PendingRestartGuard() { Fail("Runner exited before restart completed"); }
  } restart_guard{*this, {}};

  for (;;) {
    Outcome result = Outcome::pass;
    std::optional<int64_t> captured_exit;
    bool restart_now = false;
    bool saw_remote_exit = false;
    bool saw_stop = false;
    bool saw_failed = false;

    if (!app.Bootstrap()) {
      result = Outcome::fail;
    } else if (options.vm_service_enabled) {
      app.OnIsolateState("running");
    }

    while (result == Outcome::pass) {
      {
        Lock guard(lock_);
        if (options.vm_service_enabled && (remote_exit_ || shutting_down_)) {
          saw_remote_exit = true;
          break;
        }
        if (options.vm_service_enabled && pending_restart_) {
          restart_now = true;
          break;
        }
        if (exited_) {
          captured_exit = exit_code_;
          result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
          break;
        }
        if (failed_) {
          saw_failed = true;
          result = Outcome::fail;
          break;
        }
        if (stop_) {
          saw_stop = true;
          result = Outcome::incomplete;
          break;
        }
      }
      if (!app.HasLivePorts()) break;
      {
        Lock guard(lock_);
        while (pending_ == 0 && !stop_ && !failed_ && !exited_ &&
               !(options.vm_service_enabled &&
                 (remote_exit_ || pending_restart_ || shutting_down_))) {
          changed_.Wait(lock_);
        }
        if (options.vm_service_enabled && (remote_exit_ || shutting_down_)) {
          saw_remote_exit = true;
          break;
        }
        if (options.vm_service_enabled && pending_restart_) {
          restart_now = true;
          break;
        }
        if (exited_) {
          captured_exit = exit_code_;
          result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
          break;
        }
        if (stop_ || failed_) continue;
        --pending_;
      }
      const bool handled = app.HandleMessage();
      {
        // exit() unwinds the isolate with an error; the exit decides the outcome.
        Lock guard(lock_);
        if (options.vm_service_enabled && (remote_exit_ || shutting_down_)) {
          saw_remote_exit = true;
          break;
        }
        if (options.vm_service_enabled && pending_restart_) {
          restart_now = true;
          break;
        }
        if (exited_) {
          captured_exit = exit_code_;
          result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
          break;
        }
      }
      if (!handled) result = Outcome::fail;
    }

    Shutdown(app);

    if (!captured_exit.has_value() && !saw_remote_exit && !restart_now) {
      // A child isolate may still call Exit() during Shutdown(app) before
      // Dart_Cleanup() joins workers; read under lock, but never let a late
      // exit(0) upgrade an already-failed or stopped run into a pass.
      Lock guard(lock_);
      if (exited_ && result == Outcome::pass) {
        captured_exit = exit_code_;
        result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
      }
    }

    if (!options.vm_service_enabled) {
      restart_guard.Fail("VM service disabled");
      if (captured_exit.has_value()) return {result, captured_exit};
      if (result == Outcome::pass) {
        // As on other platforms, a program that sets exitCode ends with it.
        if (const int code = read_exit_code()) return {Outcome::fail, code};
      }
      return {result, std::nullopt};
    }

    {
      Lock guard(lock_);
      if (remote_exit_ || shutting_down_) {
        restart_guard.FailLocked("VM service shutting down");
        return {Outcome::pass, std::nullopt};
      }
      if (failed_ || saw_failed) {
        restart_guard.FailLocked("Application runner failed");
        return {Outcome::fail, std::nullopt};
      }
      if (stop_ || saw_stop) {
        restart_guard.FailLocked("Run stopped");
        return {Outcome::incomplete, std::nullopt};
      }
    }

    if (!restart_now) {
      if (result == Outcome::pass && !captured_exit.has_value()) {
        if (const int code = read_exit_code()) {
          result = Outcome::fail;
          captured_exit = code;
        }
      }
      if (result == Outcome::pass && !options.stay_resident) {
        restart_guard.Fail("Run completed");
        return {Outcome::pass, captured_exit};
      }
      app.OnIsolateState(result == Outcome::fail ? "crashed" : "idle");
    }

    bool reported_stopped = !restart_now;
    for (;;) {
      std::shared_ptr<RestartRequest> request;
      bool need_report_crashed = false;
      {
        Lock guard(lock_);
        if (!pending_restart_ && !remote_exit_ && !stop_ && !failed_ &&
            !shutting_down_ && !reported_stopped) {
          need_report_crashed = true;
        } else {
          while (!pending_restart_ && !remote_exit_ && !stop_ && !failed_ &&
                 !shutting_down_) {
            changed_.Wait(lock_);
          }
          if (remote_exit_ || shutting_down_) {
            restart_guard.FailLocked("VM service shutting down");
            return {Outcome::pass, std::nullopt};
          }
          if (failed_) {
            restart_guard.FailLocked("Application runner failed");
            return {Outcome::fail, std::nullopt};
          }
          if (stop_) {
            restart_guard.FailLocked("Run stopped");
            return {Outcome::incomplete, std::nullopt};
          }
          request = std::move(pending_restart_);
          if (request->cancelled || request->done) continue;
          restart_guard.active = request;
        }
      }
      if (need_report_crashed) {
        reported_stopped = true;
        app.OnIsolateState("crashed");
        continue;
      }
      if (app.PrepareRestart(std::move(request->kernel))) {
        bool shutting_down_now = false;
        bool cancelled_now = false;
        {
          Lock guard(lock_);
          shutting_down_now = shutting_down_;
          cancelled_now = request->cancelled;
          if (shutting_down_now) {
            FailRequestLocked(*request, "VM service shutting down");
            restart_guard.active.reset();
            changed_.Signal();
          } else if (cancelled_now) {
            restart_guard.active.reset();
            changed_.Signal();
          }
        }
        if (shutting_down_now) {
          app.ShutdownIsolate();
          return {Outcome::pass, std::nullopt};
        }
        if (cancelled_now) {
          app.ShutdownIsolate();
          continue;
        }
        app.ResetGeneration();
        {
          Lock guard(lock_);
          shutting_down_now = shutting_down_;
          cancelled_now = request->cancelled;
          if (shutting_down_now) {
            FailRequestLocked(*request, "VM service shutting down");
            restart_guard.active.reset();
            changed_.Signal();
          } else if (cancelled_now) {
            restart_guard.active.reset();
            changed_.Signal();
          } else {
            pending_ = 0;
            exited_ = false;
            exit_code_ = 0;
            shutdown_ = false;
            request->ok = true;
            request->done = true;
            restart_guard.active.reset();
            changed_.Signal();
          }
        }
        if (shutting_down_now) {
          app.ShutdownIsolate();
          return {Outcome::pass, std::nullopt};
        }
        if (cancelled_now) {
          app.ShutdownIsolate();
          continue;
        }
        break;
      }
      {
        Lock guard(lock_);
        FailRequestLocked(*request,
                          "Child isolates did not exit before restart");
        restart_guard.active.reset();
        changed_.Signal();
      }
      reported_stopped = true;
      app.OnIsolateState("crashed");
    }
  }
}
void Runner::Shutdown(Application& app) {
  if (shutdown_) return;
  app.ShutdownIsolate();
  shutdown_ = true;
}
}
