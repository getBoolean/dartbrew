#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "embedder.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <thread>
#include "bin/dart_io_api.h"
#include "dart_native_api.h"
#include "kernel_slice.h"
#include "vm_service.h"
#if defined(__3DS__)
#include "ctr/runtime_hooks.h"
#endif
namespace ctr {
namespace {
constexpr int kRestartChildWaitMs = 5000;
constexpr int kRestartChildPollMs = 10;

char* DupCString(const char* text) {
  if (!text) text = "isolate error";
  const size_t size = std::strlen(text) + 1;
  char* copy = static_cast<char*>(std::malloc(size));
  if (copy) std::memcpy(copy, text, size);
  return copy;
}

bool HasUnsafePathSyntax(const char* path) {
  if (!path || path[0] == '\0') return true;
  if (std::strchr(path, '\\') != nullptr) return true;
  const char* cursor = path;
  while (*cursor != '\0') {
    while (*cursor == '/') ++cursor;
    const char* start = cursor;
    while (*cursor != '\0' && *cursor != '/') ++cursor;
    const size_t len = static_cast<size_t>(cursor - start);
    if (len == 2 && start[0] == '.' && start[1] == '.') return true;
  }
  return false;
}

bool ReadFdBounded(int fd,
                   int64_t max_bytes,
                   std::string* out,
                   bool reject_nul,
                   std::string* error_out) {
  struct stat info;
  if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) {
    if (error_out) *error_out = "RomFS entry is not a regular file";
    return false;
  }
  if (info.st_size < 0 || info.st_size > max_bytes) {
    if (error_out) *error_out = "RomFS entry exceeds maximum allowed size";
    return false;
  }
  out->clear();
  out->reserve(static_cast<size_t>(info.st_size));
  char chunk[4096];
  int64_t total = 0;
  for (;;) {
    const int64_t remaining = max_bytes - total;
    const size_t to_read = remaining < static_cast<int64_t>(sizeof(chunk))
                               ? static_cast<size_t>(remaining + 1)
                               : sizeof(chunk);
    const ssize_t n = read(fd, chunk, to_read);
    if (n < 0) {
      if (errno == EINTR) continue;
      if (error_out) *error_out = "Failed reading RomFS entry";
      return false;
    }
    if (n == 0) break;
    total += n;
    if (total > max_bytes) {
      if (error_out) *error_out = "RomFS entry exceeds maximum allowed size";
      return false;
    }
    if (reject_nul && std::memchr(chunk, '\0', static_cast<size_t>(n))) {
      if (error_out) *error_out = "RomFS package_config.json contains NUL byte";
      return false;
    }
    out->append(chunk, static_cast<size_t>(n));
  }
  return true;
}

#if !defined(__3DS__)
struct FdGuard {
  int fd = -1;
  explicit FdGuard(int value = -1) : fd(value) {}
  ~FdGuard() {
    if (fd >= 0) close(fd);
  }
  FdGuard(const FdGuard&) = delete;
  FdGuard& operator=(const FdGuard&) = delete;
  void reset(int value = -1) {
    if (fd >= 0) close(fd);
    fd = value;
  }
};

bool SplitRelativeSegments(const char* relative,
                           std::vector<std::string>* segments) {
  if (!relative || relative[0] == '\0') return false;
  if (std::strchr(relative, '\\') != nullptr) return false;
  const char* cursor = relative;
  while (*cursor != '\0') {
    const char* start = cursor;
    while (*cursor != '\0' && *cursor != '/') ++cursor;
    const size_t len = static_cast<size_t>(cursor - start);
    if (len == 0) return false;
    if (len == 1 && start[0] == '.') return false;
    if (len == 2 && start[0] == '.' && start[1] == '.') return false;
    segments->emplace_back(start, len);
    if (*cursor == '/') {
      ++cursor;
      if (*cursor == '\0') return false;
    }
  }
  return !segments->empty();
}

int OpenRomfsRelativeNoFollow(const std::string& romfs_root,
                              const char* relative,
                              int* out_errno) {
  if (romfs_root.empty()) {
    if (out_errno) *out_errno = ENOENT;
    return -1;
  }
  std::vector<std::string> segments;
  if (!SplitRelativeSegments(relative, &segments)) {
    if (out_errno) *out_errno = EINVAL;
    return -1;
  }
  FdGuard dir(open(romfs_root.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC));
  if (dir.fd < 0) {
    if (out_errno) *out_errno = errno;
    return -1;
  }
  for (size_t i = 0; i + 1 < segments.size(); ++i) {
    const int next = openat(dir.fd, segments[i].c_str(),
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (next < 0) {
      if (out_errno) *out_errno = errno;
      return -1;
    }
    dir.reset(next);
  }
  const int file_fd =
      openat(dir.fd, segments.back().c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (file_fd < 0 && out_errno) *out_errno = errno;
  return file_fd;
}
#endif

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

bool LoadRomfsPackageConfig(const std::string& romfs_root,
                            std::string* uri_out,
                            std::string* json_out,
                            std::string* error_out) {
  if (uri_out) uri_out->clear();
  if (json_out) json_out->clear();
  if (error_out) error_out->clear();

  std::string contents;
#if defined(__3DS__)
  const std::string path =
      romfs_root.empty()
          ? std::string(kRomfsPackageConfigUri)
          : (romfs_root + "/.dart_tool/package_config.json");
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path.c_str(), "rb"),
                                                fclose);
  if (!file) {
    if (errno == ENOENT || errno == ENOTDIR) return true;
    if (error_out) {
      *error_out = "Failed to open RomFS package_config.json: " +
                   std::string(std::strerror(errno));
    }
    return false;
  }
  if (!ReadFdBounded(fileno(file.get()), kMaxPackageConfigBytes, &contents,
                     /*reject_nul=*/true, error_out)) {
    return false;
  }
#else
  if (romfs_root.empty()) return true;
  int open_errno = 0;
  FdGuard file(OpenRomfsRelativeNoFollow(
      romfs_root, ".dart_tool/package_config.json", &open_errno));
  if (file.fd < 0) {
    if (open_errno == ENOENT || open_errno == ENOTDIR) return true;
    if (error_out) {
      *error_out = "Failed to open RomFS package_config.json: " +
                   std::string(std::strerror(open_errno));
    }
    return false;
  }
  if (!ReadFdBounded(file.fd, kMaxPackageConfigBytes, &contents,
                     /*reject_nul=*/true, error_out)) {
    return false;
  }
#endif
  if (contents.empty()) {
    if (error_out) *error_out = "RomFS package_config.json is empty";
    return false;
  }
  if (uri_out) *uri_out = kRomfsPackageConfigUri;
  if (json_out) *json_out = std::move(contents);
  return true;
}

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
  if (group && group->runner) {
    group->runner->Notify();
  }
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
  if (!group.package_config_json.empty()) {
    Dart_Handle cfg_args[] = {
        Dart_NewStringFromUTF8(
            reinterpret_cast<const uint8_t*>(group.package_config_uri.data()),
            static_cast<intptr_t>(group.package_config_uri.size())),
        Dart_NewStringFromUTF8(
            reinterpret_cast<const uint8_t*>(group.package_config_json.data()),
            static_cast<intptr_t>(group.package_config_json.size())),
    };
    if (Dart_IsError(cfg_args[0])) return cfg_args[0];
    if (Dart_IsError(cfg_args[1])) return cfg_args[1];
    result = Call(hooks, "_configurePackageConfig", 2, cfg_args);
    if (Dart_IsError(result)) return result;
  }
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
          group->application->IsStoppingOrRestarting()
              ? "Isolate spawn rejected during shutdown or restart"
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
  group->application->RegisterChildIsolate(Dart_CurrentIsolate());
  *child_callback_data = &group->lightweight;
  Dart_ExitScope();
  return true;
}
void Embedder::ShutdownChildIsolate(void* isolate_group_data,
                                    void* isolate_data) {
  if (isolate_group_data == nullptr) return;
  auto* group = static_cast<IsolateGroupContext*>(isolate_group_data);
  if (isolate_data == &group->lightweight ||
      (!group->is_app_generation && group->application != group &&
       isolate_data == &group->primary)) {
    group->application->UnregisterChildIsolate(Dart_CurrentIsolate());
  }
}
void Embedder::CleanupChildIsolate(void* isolate_group_data,
                                   void* isolate_data) {
  if (isolate_group_data == nullptr) return;
  auto* group = static_cast<IsolateGroupContext*>(isolate_group_data);
  if (isolate_data == &group->lightweight) {
    group->application->ReleaseChildSlot();
  }
}
void Embedder::CleanupGroup(void* data) {
  if (data == nullptr) return;
  auto* group = static_cast<IsolateGroupContext*>(data);
  if (group->is_app_generation) {
    delete group;
  } else if (group->application != group) {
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

std::shared_ptr<const KernelBuffer> ReadFdExactKernel(int fd,
                                                      int64_t max_bytes) {
  struct stat info;
  if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) {
    return nullptr;
  }
  if (info.st_size <= 0 || info.st_size > max_bytes) {
    return nullptr;
  }
  const int64_t size = info.st_size;
  std::unique_ptr<uint8_t[]> bytes(
      new (std::nothrow) uint8_t[static_cast<size_t>(size)]);
  if (!bytes) return nullptr;
  int64_t offset = 0;
  while (offset < size) {
    const ssize_t n =
        read(fd, bytes.get() + offset, static_cast<size_t>(size - offset));
    if (n < 0) {
      if (errno == EINTR) continue;
      return nullptr;
    }
    if (n == 0) return nullptr;
    offset += n;
  }
  uint8_t extra = 0;
  for (;;) {
    const ssize_t n = read(fd, &extra, 1);
    if (n < 0) {
      if (errno == EINTR) continue;
      return nullptr;
    }
    if (n != 0) return nullptr;
    break;
  }
  if (!Dart_IsKernel(bytes.get(), static_cast<intptr_t>(size))) {
    return nullptr;
  }
  std::unique_ptr<KernelBuffer> raw(new (std::nothrow) KernelBuffer());
  if (!raw) return nullptr;
  raw->bytes = std::move(bytes);
  raw->size = static_cast<intptr_t>(size);
  return std::shared_ptr<const KernelBuffer>(raw.release());
}

std::shared_ptr<const KernelBuffer> ReadKernel(const char* path,
                                               const std::string& romfs_root) {
  constexpr int64_t kMaxKernelBytes = 16 * 1024 * 1024;
  if (HasUnsafePathSyntax(path)) return nullptr;
  if (std::strncmp(path, "romfs:/", 7) == 0) {
#if defined(__3DS__)
    std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path, "rb"), fclose);
    if (!file) return nullptr;
    return ReadFdExactKernel(fileno(file.get()), kMaxKernelBytes);
#else
    if (romfs_root.empty()) return nullptr;
    FdGuard file(OpenRomfsRelativeNoFollow(romfs_root, path + 7, nullptr));
    if (file.fd < 0) return nullptr;
    return ReadFdExactKernel(file.fd, kMaxKernelBytes);
#endif
  }
  if (path[0] != '/') return nullptr;
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path, "rb"), fclose);
  if (!file) return nullptr;
  return ReadFdExactKernel(fileno(file.get()), kMaxKernelBytes);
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
  if (script_uri != nullptr &&
      std::strcmp(script_uri, DART_VM_SERVICE_ISOLATE_NAME) == 0) {
    return CreateServiceIsolate(script_uri, name, flags, error);
  }
#if defined(DART_PRECOMPILED_RUNTIME)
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
          parent && parent->group->application->IsStoppingOrRestarting()
              ? "Isolate.spawnUri rejected during shutdown or restart"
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
  group->romfs_root = app->romfs_root;
  group->package_config_uri = app->package_config_uri;
  group->package_config_json = app->package_config_json;
  group->kernel = ReadKernel(script_uri, app->romfs_root);
  if (!group->kernel) {
    CleanupGroup(group);
    if (error) {
      *error = DupCString(
          "Isolate.spawnUri: expected a readable local kernel file");
    }
    return nullptr;
  }
  KernelSlices slices;
  if (!SplitConcatenatedKernel(group->kernel->bytes.get(), group->kernel->size,
                               &slices)) {
    CleanupGroup(group);
    if (error) {
      *error = DupCString(
          "Isolate.spawnUri: expected a readable local kernel file");
    }
    return nullptr;
  }
  group->kernel_uri = script_uri;
  group->script = group->kernel_uri.c_str();
  Dart_Isolate isolate = Dart_CreateIsolateGroupFromKernel(
      group->script, name, slices.platform, slices.platform_size, flags, group,
      &group->primary, error);
  if (!isolate) {
    CleanupGroup(group);
    return nullptr;
  }
  // After creation the VM owns the group until its last isolate exits.
  Dart_EnterScope();
  Dart_Handle result = Dart_FinalizeLoading(false);
  if (!Dart_IsError(result)) {
    if (slices.subprogram_count >= 2) {
      result = Dart_LoadScriptFromKernel(slices.embedded_app,
                                         slices.embedded_app_size);
      if (!Dart_IsError(result)) result = Dart_FinalizeLoading(false);
    } else {
      result = Dart_LoadScriptFromKernel(group->kernel->bytes.get(),
                                         group->kernel->size);
    }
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
  app->RegisterChildIsolate(isolate);
  Dart_ExitScope();
  Dart_ExitIsolate();
  return isolate;
#endif
}
bool Embedder::Bootstrap() {
  group_.runner = &runner_;
  auto* app = group_.application;
  app->runner = &runner_;
  auto* generation = new (std::nothrow) IsolateGroupContext;
  if (!generation) {
    group_.report->Output("Out of memory creating CTR isolate group context");
    return false;
  }
  generation->application = app;
  generation->report = app->report;
  generation->runner = &runner_;
  generation->script = app->script;
  generation->disable_exit = app->disable_exit;
  generation->compile_all = app->compile_all;
  generation->is_app_generation = true;
  generation->romfs_root = app->romfs_root;
  generation->package_config_uri = app->package_config_uri;
  generation->package_config_json = app->package_config_json;
  generation->kernel = active_kernel_;

  char* error = nullptr;
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
#if defined(DART_PRECOMPILED_RUNTIME)
  if (active_kernel_ != nullptr) {
    delete generation;
    group_.report->Output("External kernel is unsupported in AOT builds");
    return false;
  }
  isolate_ = Dart_CreateIsolateGroup(
      "ctr:application", "application", program_.isolate_data,
      program_.isolate_instructions, &flags, generation, &generation->primary,
      &error);
#else
  KernelSlices slices;
  if (!SplitConcatenatedKernel(program_.kernel, program_.kernel_size,
                               &slices)) {
    delete generation;
    group_.report->Output("Invalid program kernel binary");
    return false;
  }
  const bool has_external_kernel = active_kernel_ != nullptr;
  if (has_external_kernel &&
      (!active_kernel_->bytes || active_kernel_->size <= 0)) {
    delete generation;
    group_.report->Output("Invalid external kernel state");
    return false;
  }
  isolate_ = Dart_CreateIsolateGroupFromKernel(
      "ctr:application", "application", slices.platform, slices.platform_size,
      &flags, generation, &generation->primary, &error);
#endif
  if (!isolate_) {
    delete generation;
    group_.report->Output(error ? error : "isolate creation failed");
    free(error);
    return false;
  }
  Dart_SetCurrentThreadOwnsIsolate();
  Dart_EnterScope();
  Dart_SetMessageNotifyCallback(Notify);
  if (!Check(Dart_FinalizeLoading(false))) return false;
#if !defined(DART_PRECOMPILED_RUNTIME)
  const uint8_t* script_kernel = program_.kernel;
  intptr_t script_kernel_size = program_.kernel_size;
  bool finalize_after_script = false;
  if (has_external_kernel) {
    script_kernel = active_kernel_->bytes.get();
    script_kernel_size = active_kernel_->size;
    finalize_after_script = true;
  } else if (slices.subprogram_count >= 2) {
    script_kernel = slices.embedded_app;
    script_kernel_size = slices.embedded_app_size;
    finalize_after_script = true;
  }
  if (!Check(Dart_LoadScriptFromKernel(script_kernel, script_kernel_size))) {
    return false;
  }
  if (finalize_after_script && !Check(Dart_FinalizeLoading(false))) {
    return false;
  }
  if (!Check(Dart_SetLibraryTagHandler(KernelTag))) return false;
#endif
  if (!Check(ConfigureIsolate(*generation))) return false;
#if !defined(DART_PRECOMPILED_RUNTIME)
  if (generation->compile_all && !Check(Dart_CompileAll())) return false;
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
  if (!isolate_) {
    active_kernel_.reset();
    return;
  }
  if (vm_service_enabled_) {
    auto* app = group_.application;
    app->BeginRestart();
    if (on_interrupt_stdin_) {
      on_interrupt_stdin_();
    }
    const auto kill_children = [app] {
      app->KillActiveChildren([](void* child) {
        Dart_KillIsolate(static_cast<Dart_Isolate>(child));
      });
    };
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::milliseconds(kRestartChildWaitMs);
    for (;;) {
      kill_children();
      if (app->live_children.load(std::memory_order_acquire) == 0) {
        break;
      }
      if (std::chrono::steady_clock::now() >= deadline) {
        if (group_.report) {
          group_.report->Output(
              "Timed out waiting for child isolates to exit before shutdown");
        }
        break;
      }
      std::this_thread::sleep_for(
          std::chrono::milliseconds(kRestartChildPollMs));
    }
  }
  Dart_SetMessageNotifyCallback(nullptr);
  // Shutdown closes every remaining port and exits any partial bootstrap scope.
  Dart_ShutdownIsolate();
  isolate_ = nullptr;
  active_kernel_.reset();
}
bool Embedder::PrepareRestart(std::shared_ptr<const KernelBuffer> kernel) {
  if (!kernel || !kernel->bytes || kernel->size < 4) {
    return false;
  }
  if (group_.application->live_children.load(std::memory_order_acquire) != 0) {
    return false;
  }
  active_kernel_ = std::move(kernel);
  return true;
}
void Embedder::ResetGeneration() {
  dart::bin::SetExitCode(0);
  if (on_reset_io_) {
    on_reset_io_();
  }
  group_.application->EndRestart();
}
void Embedder::OnIsolateState(const char* state) {
  if (group_.report != nullptr) {
    group_.report->IsolateState(state);
  }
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
