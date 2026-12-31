#ifndef CTR_VM_SERVICE_H_
#define CTR_VM_SERVICE_H_
#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include "isolate_context.h"
#include "lifecycle.h"
#include "report.h"
#if !defined(CTR_HOST_NO_DART)
#include "dart_api.h"
#endif

namespace ctr {

struct VmServiceContext {
  Report* report = nullptr;
  Runner* runner = nullptr;
  VmServiceConfig config;
  const uint8_t* platform_kernel = nullptr;
  intptr_t platform_kernel_size = 0;
  std::string temp_root;
  std::string tls_sha256;
  bool restart_supported = false;
  std::atomic<bool> server_announced{false};
  std::atomic<bool> shutting_down{false};
  std::function<void()> on_interrupt_stdin;
  std::function<void()> on_stop_blocking_io;
};

void InstallVmServiceContext(VmServiceContext* context);
VmServiceContext* CurrentVmServiceContext();

// Pure validation requiring |raw_path| to sit strictly beneath |temp_root|
// with no embedded NULs, backslashes, empty segments, '.' or '..'.
bool ValidateRestartKernelPath(std::string_view temp_root,
                               std::string_view raw_path,
                               std::string* canonical_out,
                               std::string* error_out);

// Validates |raw_path| under |temp_root|, rejects symlinks and non-regular
// files on POSIX hosts, bounds size to kMaxExternalKernelBytes (16 MiB), and
// verifies Dart kernel magic before returning an immutable KernelBuffer.
bool LoadRestartKernelFile(std::string_view temp_root,
                           std::string_view raw_path,
                           std::shared_ptr<const KernelBuffer>* out,
                           std::string* error_out);

#if !defined(CTR_HOST_NO_DART)
// Creates and configures the vm-service isolate from platform_kernel when
// VM Service is enabled in a JIT runtime. Returns nullptr otherwise.
Dart_Isolate CreateServiceIsolate(const char* script_uri,
                                  const char* name,
                                  Dart_IsolateFlags* flags,
                                  char** error);

// Registers ext.dartbrew.restart and ext.dartbrew.exit root service handlers.
void RegisterVmServiceRootCallbacks(VmServiceContext* context);
// Replaces handlers with a shutdown error responder (never null callbacks,
// since Service::EmbedderHandleMessage asserts callback != nullptr).
void UnregisterVmServiceRootCallbacks();
#endif

}  // namespace ctr

#endif  // CTR_VM_SERVICE_H_
