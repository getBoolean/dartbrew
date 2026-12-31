#ifndef CTR_EMBEDDER_H_
#define CTR_EMBEDDER_H_
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>
#include "dart_api.h"
#include "isolate_context.h"
#include "report.h"
namespace ctr {
// Per-application flag bits in Program::flags (offset 32, preserving the
// 36-byte ABI checked by toolchain/native_layout_check.cc).
constexpr uint32_t kProgramHasRomfs = 1u << 0;
constexpr uint32_t kProgramEnableAsserts = 1u << 1;
constexpr uint32_t kProgramExternalKernel = 1u << 2;

constexpr int64_t kMaxPackageConfigBytes = 256 * 1024;
constexpr const char kRomfsPackageConfigUri[] =
    "romfs:/.dart_tool/package_config.json";

// Loads an optional RomFS package_config.json into |uri_out| and |json_out|.
// Returns true with empty outputs when absent (opt-in disabled) or when
// |romfs_root| is empty on non-CTR hosts. Rejects symlinks (on non-CTR hosts),
// non-regular files, oversized files, embedded NUL bytes, and I/O errors.
bool LoadRomfsPackageConfig(const std::string& romfs_root,
                            std::string* uri_out,
                            std::string* json_out,
                            std::string* error_out);

// Packaging supplies immutable linked images (AOT) or a retained kernel (JIT).
// All buffers outlive Dart_Cleanup; optional runtime shared libraries are
// managed by ctr::DynamicLibraryLoader via NativeAssetsApi.
struct Program {
  const uint8_t* isolate_data;
  const uint8_t* isolate_instructions;
  const uint8_t* kernel;
  intptr_t kernel_size;
  BuildIdentity build;
  uint32_t flags = 0;
};

class Embedder final : public Application {
 public:
  // |group| must outlive Dart_Cleanup(); its |script| is dart:io's
  // Platform.script ("/3ds/x.3dsx" or empty when argv names none).
  Embedder(const Program& program,
           Runner& runner,
           IsolateGroupContext& group,
           std::vector<std::string> args = {},
           bool vm_service_enabled = false,
           std::function<void()> on_reset_io = {},
           std::function<void()> on_interrupt_stdin = {})
      : program_(program),
        runner_(runner),
        group_(group),
        args_(std::move(args)),
        vm_service_enabled_(vm_service_enabled),
        on_reset_io_(std::move(on_reset_io)),
        on_interrupt_stdin_(std::move(on_interrupt_stdin)),
        active_kernel_(std::move(group.kernel)) {}
  bool Bootstrap() override;
  bool HasLivePorts() override;
  bool HandleMessage() override;
  void ShutdownIsolate() override;
  bool PrepareRestart(std::shared_ptr<const KernelBuffer> kernel) override;
  void ResetGeneration() override;
  void OnIsolateState(const char* state) override;

  // Dart_InitializeParams callbacks for public isolates.
  static bool InitializeChildIsolate(void** child_callback_data, char** error);
  static void ShutdownChildIsolate(void* isolate_group_data,
                                   void* isolate_data);
  static void CleanupChildIsolate(void* isolate_group_data, void* isolate_data);
  static void CleanupGroup(void* isolate_group_data);
  static Dart_Isolate CreateIsolateGroup(const char* script_uri,
                                         const char* main,
                                         const char* package_root,
                                         const char* package_config,
                                         Dart_IsolateFlags* flags,
                                         void* isolate_data,
                                         char** error);

 private:
  bool Check(Dart_Handle result);
  static Dart_Handle ConfigureIsolate(const IsolateGroupContext& group);
  static void Notify(Dart_Isolate isolate);
  static Dart_NativeFunction Resolve(Dart_Handle name, int argc, bool* scope);
  static void Print(Dart_NativeArguments args);
  const Program& program_;
  Runner& runner_;
  IsolateGroupContext& group_;
  std::vector<std::string> args_;
  bool vm_service_enabled_ = false;
  std::function<void()> on_reset_io_;
  std::function<void()> on_interrupt_stdin_;
  std::shared_ptr<const KernelBuffer> active_kernel_;
  Dart_Isolate isolate_ = nullptr;
};
}  // namespace ctr
#endif
