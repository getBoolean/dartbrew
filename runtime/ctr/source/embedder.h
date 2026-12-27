#ifndef CTR_EMBEDDER_H_
#define CTR_EMBEDDER_H_
#include <cstdint>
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
           std::vector<std::string> args = {})
      : program_(program),
        runner_(runner),
        group_(group),
        args_(std::move(args)) {}
  bool Bootstrap() override;
  bool HasLivePorts() override;
  bool HandleMessage() override;
  void ShutdownIsolate() override;

  // Dart_InitializeParams callbacks for public isolates.
  static bool InitializeChildIsolate(void** child_callback_data, char** error);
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
  Dart_Isolate isolate_ = nullptr;
};
}  // namespace ctr
#endif
