#ifndef CTR_LIFECYCLE_H_
#define CTR_LIFECYCLE_H_
#include "sync.h"
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
namespace ctr {
struct KernelBuffer;
struct RestartRequest {
  std::shared_ptr<const KernelBuffer> kernel;
  bool done = false;
  bool ok = false;
  bool cancelled = false;
  std::string error;
};
enum class Outcome { pass, fail, incomplete };
// How a run ended. exit_code is set when the program ended through exit(),
// or returned normally with a nonzero exitCode; the terminal record carries it.
struct Completion {
  Outcome outcome = Outcome::fail;
  std::optional<int64_t> exit_code;
};
struct RunOptions {
  bool vm_service_enabled = false;
  bool stay_resident = false;
};
struct Application {
  virtual ~Application() = default;
  virtual bool Bootstrap() = 0;
  virtual bool HasLivePorts() = 0;
  virtual bool HandleMessage() = 0;
  virtual void ShutdownIsolate() = 0;
  virtual bool PrepareRestart(std::shared_ptr<const KernelBuffer> kernel) {
    (void)kernel;
    return false;
  }
  virtual void ResetGeneration() {}
  virtual void OnIsolateState(const char* state) { (void)state; }
};
class Runner {
 public:
  void Notify();
  void RequestStop();
  void RequestRemoteExit();
  void RequestRestart(std::shared_ptr<const KernelBuffer> kernel);
  bool RequestRestartAndWait(std::shared_ptr<const KernelBuffer> kernel,
                             std::string* error_out,
                             int timeout_ms = 8000,
                             std::function<void()> on_queued = {});
  void BeginShutdown();
  void Fail();
  // dart:io exit(code), called on the isolate thread before the isolate
  // unwinds: the run ends after the current message, without running the
  // pending ones. Code 0 passes; any other code fails carrying it.
  void Exit(int64_t code);
  bool exited();
  // Runs the application to its end. exit(n) ends it with n: 0 passes, any
  // other code fails. A program that otherwise passes fails when
  // read_exit_code, which returns dart:io's exitCode, is nonzero.
  Completion Run(Application& application,
                 int (*read_exit_code)(),
                 const RunOptions& options = {});
  void Shutdown(Application& application);
 private:
  Mutex lock_;
  Condition changed_;
  uint64_t pending_ = 0;
  bool stop_ = false, remote_exit_ = false, failed_ = false, shutdown_ = false,
       exited_ = false, shutting_down_ = false;
  int64_t exit_code_ = 0;
  std::shared_ptr<RestartRequest> pending_restart_;
};
}
#endif
