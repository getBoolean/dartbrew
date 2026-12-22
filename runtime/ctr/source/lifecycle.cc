#include "lifecycle.h"
namespace ctr {
void Runner::Notify() { Lock guard(lock_); ++pending_; changed_.Signal(); }
void Runner::RequestStop() { Lock guard(lock_); stop_ = true; changed_.Signal(); }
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
Completion Runner::Run(Application& app, int (*read_exit_code)()) {
  Outcome result = Outcome::pass;
  std::optional<int64_t> captured_exit;
  if (!app.Bootstrap()) result = Outcome::fail;
  while (result == Outcome::pass) {
    {
      Lock guard(lock_);
      if (exited_) {
        captured_exit = exit_code_;
        result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
        break;
      }
      if (failed_) { result = Outcome::fail; break; }
      if (stop_) { result = Outcome::incomplete; break; }
    }
    if (!app.HasLivePorts()) break;
    {
      Lock guard(lock_);
      while (pending_ == 0 && !stop_ && !failed_ && !exited_) changed_.Wait(lock_);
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
      if (exited_) {
        captured_exit = exit_code_;
        result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
        break;
      }
    }
    if (!handled) result = Outcome::fail;
  }
  Shutdown(app);
  if (!captured_exit.has_value()) {
    // A child isolate may still call Exit() during Shutdown(app) before
    // Dart_Cleanup() joins workers; read under lock, but never let a late
    // exit(0) upgrade an already-failed or stopped run into a pass.
    Lock guard(lock_);
    if (exited_ && result == Outcome::pass) {
      captured_exit = exit_code_;
      result = exit_code_ == 0 ? Outcome::pass : Outcome::fail;
    }
  }
  if (captured_exit.has_value()) return {result, captured_exit};
  if (result == Outcome::pass) {
    // As on other platforms, a program that sets exitCode ends with it.
    if (const int code = read_exit_code()) return {Outcome::fail, code};
  }
  return {result, std::nullopt};
}
void Runner::Shutdown(Application& app) {
  if (shutdown_) return;
  app.ShutdownIsolate();
  shutdown_ = true;
}
}
