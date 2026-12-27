#include "embedder.h"
#include <sys/stat.h>
#include <cstdlib>
#include <cstring>
#include <new>
#include "bin/dart_io_api.h"
#include "dart_native_api.h"
#if defined(__3DS__)
#include "ctr/runtime_hooks.h"
#endif
namespace ctr {
namespace {
char* DupCString(const char* text) {
  if (!text) text = "isolate error";
  const size_t size = std::strlen(text) + 1;
  char* copy = static_cast<char*>(std::malloc(size));
  if (copy) std::memcpy(copy, text, size);
  return copy;
}

#if defined(__3DS__)
void* CtrNativeAssetsDlopen(const char* path, char** error) {
  return DartCtrLoadDynamicLibrary(path, error);
}
void* CtrNativeAssetsDlopenProcess(char** /*error*/) { return nullptr; }
void* CtrNativeAssetsDlsym(void* handle, const char* symbol, char** error) {
  return DartCtrResolveDynamicLibrarySymbol(handle, symbol, error);
}
void CtrNativeAssetsDlclose(void* handle, char** error) {
  if (handle == nullptr) return;
  DartCtrUnloadDynamicLibrary(handle, error);
}
#endif
}  // namespace

static Dart_Handle String(const char* text) {
  return Dart_NewStringFromCString(text);
}
static Dart_Handle Library(const char* uri) {
  return Dart_LookupLibrary(String(uri));
}
static Dart_Handle Call(Dart_Handle library,
                        const char* name,
                        int argc = 0,
                        Dart_Handle* argv = nullptr) {
  if (Dart_IsError(library)) return library;
  return Dart_Invoke(library, String(name), argc, argv);
}
void Embedder::Notify(Dart_Isolate isolate) {
  auto* group = static_cast<IsolateGroupContext*>(Dart_IsolateGroupData(isolate));
  group->runner->Notify();
}
bool Embedder::Check(Dart_Handle result) {
  if (!Dart_IsError(result)) return true;
  // Dart_GetError includes the exception and stack for unhandled Dart errors.
  group_.report->Output(Dart_GetError(result));
  return false;
}
Dart_Handle Embedder::ConfigureIsolate(const IsolateGroupContext& group) {
  Dart_Handle hooks = Library("dart:_ctr");
  if (Dart_IsError(hooks)) return hooks;
  Dart_Handle result = Dart_SetNativeResolver(hooks, Resolve, nullptr);
  if (Dart_IsError(result)) return result;
  Dart_Handle isolate = Library("dart:isolate");
  if (Dart_IsError(isolate)) return isolate;
  result = Call(isolate, "_setupHooks");
  if (Dart_IsError(result)) return result;
  Dart_Handle immediate = Call(isolate, "_getIsolateScheduleImmediateClosure");
  if (Dart_IsError(immediate)) return immediate;
  result = Call(Library("dart:async"), "_setScheduleImmediateClosure", 1,
                &immediate);
  if (Dart_IsError(result)) return result;
  Dart_Handle print = Call(hooks, "_getPrintClosure");
  if (Dart_IsError(print)) return print;
  result = Dart_SetField(Library("dart:_internal"), String("_printClosure"),
                         print);
  if (Dart_IsError(result)) return result;
  Dart_Handle io = Library("dart:io");
  if (Dart_IsError(io)) return io;
  dart::bin::DartIoSettings settings;
  settings.script_uri = group.script;
  settings.disable_exit = group.application->disable_exit;
  settings.enable_network_profiling = false;
  result = dart::bin::SetupDartIoLibrary(settings);
  if (Dart_IsError(result)) return result;
  Dart_Handle uri_base = Call(io, "_getUriBaseClosure");
  if (Dart_IsError(uri_base)) return uri_base;
  return Dart_SetField(Library("dart:core"), String("_uriBaseClosure"),
                       uri_base);
}
bool Embedder::InitializeChildIsolate(void** child_callback_data,
                                      char** error) {
  if (child_callback_data == nullptr) {
    if (error) *error = DupCString("Missing child isolate callback data slot");
    return false;
  }
  auto* group =
      static_cast<IsolateGroupContext*>(Dart_CurrentIsolateGroupData());
  if (group == nullptr) {
    if (error) *error = DupCString("Missing CTR isolate group context");
    return false;
  }
  if (!group->application->TryAcquireChildSlot()) {
    if (error) {
      *error = DupCString(
          group->application->shutting_down.load(std::memory_order_acquire)
              ? "Isolate spawn rejected during shutdown"
              : "Too many concurrent CTR child isolates");
    }
    return false;
  }
  Dart_EnterScope();
  Dart_Handle result = ConfigureIsolate(*group);
  if (Dart_IsError(result)) {
    if (error) *error = DupCString(Dart_GetError(result));
    Dart_ExitScope();
    group->application->ReleaseChildSlot();
    return false;
  }
  *child_callback_data = &group->lightweight;
  Dart_ExitScope();
  return true;
}
void Embedder::CleanupChildIsolate(void* isolate_group_data,
                                   void* isolate_data) {
  auto* group = static_cast<IsolateGroupContext*>(isolate_group_data);
  if (group && isolate_data == &group->lightweight) {
    group->application->ReleaseChildSlot();
  }
}
void Embedder::CleanupGroup(void* data) {
  auto* group = static_cast<IsolateGroupContext*>(data);
  if (group && group->application != group) {
    group->application->ReleaseChildSlot();
    delete group;
  }
}

#if !defined(DART_PRECOMPILED_RUNTIME)
namespace {
// dart:isolate resolves the URI against the spawning script first. Convert
// local file URLs with Dart's own decoder so escaped paths round-trip.
Dart_Handle KernelTag(Dart_LibraryTag tag, Dart_Handle, Dart_Handle url) {
  if (tag != Dart_kCanonicalizeUrl) {
    return Dart_NewApiError("CTR only loads self-contained kernel files");
  }
  return Call(Library("dart:_ctr"), "_localKernelPath", 1, &url);
}

intptr_t ReadKernel(const char* path, std::unique_ptr<uint8_t[]>* bytes) {
  constexpr int64_t kMaxKernelBytes = 16 * 1024 * 1024;
  if (!path || path[0] != '/') return 0;
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path, "rb"), fclose);
  if (!file) return 0;
  struct stat info;
  if (fstat(fileno(file.get()), &info) != 0 || !S_ISREG(info.st_mode)) return 0;
  if (fseek(file.get(), 0, SEEK_END) != 0) return 0;
  const long size = ftell(file.get());
  if (size <= 0 || size > kMaxKernelBytes || fseek(file.get(), 0, SEEK_SET) != 0)
    return 0;
  bytes->reset(new (std::nothrow) uint8_t[size]);
  if (!*bytes || fread(bytes->get(), 1, size, file.get()) !=
                     static_cast<size_t>(size) ||
      !Dart_IsKernel(bytes->get(), size)) {
    return 0;
  }
  return size;
}
}  // namespace
#endif

Dart_Isolate Embedder::CreateIsolateGroup(const char* script_uri,
                                          const char* name,
                                          const char* /*package_root*/,
                                          const char* /*package_config*/,
                                          Dart_IsolateFlags* flags,
                                          void* isolate_data,
                                          char** error) {
#if defined(DART_PRECOMPILED_RUNTIME)
  (void)script_uri;
  (void)name;
  (void)flags;
  (void)isolate_data;
  if (error) *error = DupCString("Isolate.spawnUri is not supported on CTR");
  return nullptr;
#else
  auto* parent = static_cast<IsolateGroupContext::CallbackData*>(isolate_data);
  if (!parent || !parent->group->application->TryAcquireChildSlot()) {
    if (error) {
      *error = DupCString(
          parent && parent->group->application->shutting_down.load(
                        std::memory_order_acquire)
              ? "Isolate.spawnUri rejected during shutdown"
              : "Isolate.spawnUri: no CTR child slot available");
    }
    return nullptr;
  }
  auto* app = parent->group->application;
  auto* group = new (std::nothrow) IsolateGroupContext;
  if (!group) {
    app->ReleaseChildSlot();
    if (error) *error = DupCString("Isolate.spawnUri: no memory for isolate group");
    return nullptr;
  }
  group->application = app;
  group->report = app->report;
  const intptr_t size = ReadKernel(script_uri, &group->kernel);
  if (!size) {
    CleanupGroup(group);
    if (error) {
      *error = DupCString(
          "Isolate.spawnUri: expected a readable local kernel file");
    }
    return nullptr;
  }
  group->kernel_size = size;
  group->kernel_uri = script_uri;
  group->script = group->kernel_uri.c_str();
  Dart_Isolate isolate = Dart_CreateIsolateGroupFromKernel(
      group->script, name, group->kernel.get(), size, flags, group,
      &group->primary, error);
  if (!isolate) {
    CleanupGroup(group);
    return nullptr;
  }
  // After creation the VM owns the group until its last isolate exits.
  Dart_EnterScope();
  Dart_Handle result = Dart_FinalizeLoading(false);
  if (!Dart_IsError(result)) {
    result = Dart_LoadScriptFromKernel(group->kernel.get(), size);
  }
  if (!Dart_IsError(result)) result = Dart_SetLibraryTagHandler(KernelTag);
  if (!Dart_IsError(result)) result = ConfigureIsolate(*group);
  if (!Dart_IsError(result) && app->compile_all) result = Dart_CompileAll();
  if (Dart_IsError(result)) {
    if (error) *error = DupCString(Dart_GetError(result));
    Dart_ExitScope();
    Dart_ShutdownIsolate();
    return nullptr;
  }
  Dart_ExitScope();
  Dart_ExitIsolate();
  return isolate;
#endif
}
bool Embedder::Bootstrap() {
  group_.runner = &runner_;
  char* error = nullptr;
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
#if defined(DART_PRECOMPILED_RUNTIME)
  if (group_.kernel != nullptr || group_.kernel_size != 0) {
    group_.report->Output("External kernel is unsupported in AOT builds");
    return false;
  }
  isolate_ = Dart_CreateIsolateGroup(
      "ctr:application", "application", program_.isolate_data,
      program_.isolate_instructions, &flags, &group_, &group_.primary, &error);
#else
  const bool has_external_kernel = group_.kernel != nullptr;
  if (has_external_kernel != (group_.kernel_size > 0)) {
    group_.report->Output("Invalid external kernel state");
    return false;
  }
  isolate_ = Dart_CreateIsolateGroupFromKernel(
      "ctr:application", "application", program_.kernel, program_.kernel_size,
      &flags, &group_, &group_.primary, &error);
#endif
  if (!isolate_) {
    group_.report->Output(error ? error : "isolate creation failed");
    free(error);
    return false;
  }
  Dart_SetCurrentThreadOwnsIsolate();
  Dart_EnterScope();
  Dart_SetMessageNotifyCallback(Notify);
  if (!Check(Dart_FinalizeLoading(false))) return false;
#if !defined(DART_PRECOMPILED_RUNTIME)
  const uint8_t* script_kernel =
      has_external_kernel ? group_.kernel.get() : program_.kernel;
  const intptr_t script_kernel_size =
      has_external_kernel ? group_.kernel_size : program_.kernel_size;
  if (!Check(Dart_LoadScriptFromKernel(script_kernel, script_kernel_size)))
    return false;
  if (has_external_kernel && !Check(Dart_FinalizeLoading(false)))
    return false;
  if (!Check(Dart_SetLibraryTagHandler(KernelTag))) return false;
#endif
  if (!Check(ConfigureIsolate(group_))) return false;
#if !defined(DART_PRECOMPILED_RUNTIME)
  if (group_.compile_all && !Check(Dart_CompileAll())) return false;
#endif
  Dart_Handle isolate = Library("dart:isolate");
  if (!Check(isolate)) return false;
  Dart_Handle main = Dart_GetField(Dart_RootLibrary(), String("main"));
  if (!Check(main)) return false;
  Dart_Handle string_type = Dart_GetNonNullableType(
      Library("dart:core"), String("String"), 0, nullptr);
  if (!Check(string_type)) return false;
  Dart_Handle arguments = Dart_NewListOfTypeFilled(
      string_type, Dart_EmptyString(), static_cast<intptr_t>(args_.size()));
  if (!Check(arguments)) return false;
  for (size_t i = 0; i < args_.size(); ++i) {
    Dart_Handle item = Dart_NewStringFromUTF8(
        reinterpret_cast<const uint8_t*>(args_[i].data()),
        static_cast<intptr_t>(args_[i].size()));
    if (!Check(item) ||
        !Check(Dart_ListSetAt(arguments, static_cast<intptr_t>(i), item))) {
      return false;
    }
  }
  Dart_Handle args[] = {main, arguments};
  // Schedule main as a VM message, so the VM drains its microtasks too.
  if (!Check(Call(isolate, "_startMainIsolate", 2, args))) return false;
#if defined(__3DS__)
  NativeAssetsApi native_assets;
  std::memset(&native_assets, 0, sizeof(native_assets));
  native_assets.dlopen_absolute = &CtrNativeAssetsDlopen;
  native_assets.dlopen_relative = &CtrNativeAssetsDlopen;
  native_assets.dlopen_system = &CtrNativeAssetsDlopen;
  native_assets.dlopen_executable = &CtrNativeAssetsDlopenProcess;
  native_assets.dlopen_process = &CtrNativeAssetsDlopenProcess;
  native_assets.dlsym = &CtrNativeAssetsDlsym;
  native_assets.dlclose = &CtrNativeAssetsDlclose;
  Dart_InitializeNativeAssetsResolver(&native_assets);
#endif
  Dart_ExitScope();
  Dart_ExitIsolate();
  error = Dart_IsolateMakeRunnable(isolate_);
  Dart_EnterIsolate(isolate_);
  if (error) {
    group_.report->Output(error);
    free(error);
    return false;
  }
  return true;
}
bool Embedder::HasLivePorts() {
  return Dart_HasLivePorts();
}
bool Embedder::HandleMessage() {
  Dart_EnterScope();
  Dart_Handle result = Dart_HandleMessage();
  // exit() unwinds the isolate with an error once its hook told the runner.
  bool ok = runner_.exited() || Check(result);
  Dart_ExitScope();
  return ok;
}
void Embedder::ShutdownIsolate() {
  if (!isolate_) return;
  Dart_SetMessageNotifyCallback(nullptr);
  // Shutdown closes every remaining port and exits any partial bootstrap scope.
  Dart_ShutdownIsolate();
  isolate_ = nullptr;
}
static void Propagate(Dart_Handle handle) {
  if (Dart_IsError(handle)) Dart_PropagateError(handle);
}
void Embedder::Print(Dart_NativeArguments args) {
  const char* text;
  Propagate(Dart_StringToCString(Dart_GetNativeArgument(args, 0), &text));
  auto* group =
      static_cast<IsolateGroupContext*>(Dart_CurrentIsolateGroupData());
  if (group != nullptr && group->report != nullptr) {
    group->report->Output(text);
  }
  Dart_SetReturnValue(args, Dart_Null());
}
Dart_NativeFunction Embedder::Resolve(Dart_Handle name, int argc, bool* scope) {
  const char* text;
  if (Dart_IsError(Dart_StringToCString(name, &text))) return nullptr;
  *scope = true;
  if (argc == 1 && !strcmp(text, "CTR_Print")) return Print;
  return nullptr;
}
}  // namespace ctr
