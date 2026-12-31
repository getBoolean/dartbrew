// Host integration driver for the real VM and dart:io event handler.
// It is not a console launcher or an additional curated acceptance program.
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <fcntl.h>
#include <unistd.h>
#include "bin/dart_io_api.h"
#include "bin/dartutils.h"
#include "embedder.h"
#include "kernel_loader.h"
#include "kernel_slice.h"
#include "vm_service.h"

namespace {
bool HostEntropy(uint8_t* buffer, intptr_t length) {
  const int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return false;
  intptr_t done = 0;
  while (done < length) {
    const ssize_t n = read(fd, buffer + done, static_cast<size_t>(length - done));
    if (n <= 0) {
      close(fd);
      return false;
    }
    done += n;
  }
  close(fd);
  return true;
}

#define CHECK(expr)                                                      \
  do {                                                                   \
    if (!(expr)) {                                                       \
      fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, \
              #expr);                                                    \
      abort();                                                           \
    }                                                                    \
  } while (0)

struct StderrSink final : ctr::Sink {
  std::mutex mutex;
  bool Write(const char* data, size_t size) override {
    std::lock_guard<std::mutex> lock(mutex);
    const bool ok = std::fwrite(data, 1, size, stderr) == size &&
                    std::fflush(stderr) == 0;
    return ok;
  }
};

std::shared_ptr<ctr::KernelBuffer> ReadFileBuffer(const char* path) {
  std::ifstream file(path, std::ios::binary);
  if (!file) return nullptr;
  std::vector<uint8_t> data((std::istreambuf_iterator<char>(file)), {});
  if (data.empty()) return nullptr;
  auto buffer = std::make_shared<ctr::KernelBuffer>();
  buffer->bytes.reset(new uint8_t[data.size()]);
  std::memcpy(buffer->bytes.get(), data.data(), data.size());
  buffer->size = static_cast<intptr_t>(data.size());
  return buffer;
}

std::shared_ptr<ctr::KernelBuffer> ConcatBuffers(
    const ctr::KernelBuffer& first,
    const ctr::KernelBuffer& second) {
  auto combined = std::make_shared<ctr::KernelBuffer>();
  combined->size = first.size + second.size;
  combined->bytes.reset(new uint8_t[combined->size]);
  std::memcpy(combined->bytes.get(), first.bytes.get(), first.size);
  std::memcpy(combined->bytes.get() + first.size, second.bytes.get(),
              second.size);
  return combined;
}

bool ParsePort(const char* text, uint16_t* out) {
  if (!text || text[0] < '0' || text[0] > '9') return false;
  errno = 0;
  char* end = nullptr;
  const unsigned long parsed = std::strtoul(text, &end, 10);
  if (errno != 0 || end == text || *end != '\0' || parsed > 65535ul) {
    return false;
  }
  *out = static_cast<uint16_t>(parsed);
  return true;
}

int RunVmServiceMode(int argc, char** argv) {
  // host_vm_test --vm-service <platform_kernel> <app_kernel> <temp_dir> <journal> [--stay-resident] [--port=N] [--embedded] [--tls]
  if (argc < 6) {
    fprintf(stderr,
            "Usage: host_vm_test --vm-service <platform.dill> <app.dill> "
            "<temp_dir> <journal> [--stay-resident] [--port=N] [--embedded] [--tls]\n");
    return 1;
  }
  const char* platform_path = argv[2];
  const char* app_path = argv[3];
  const char* temp_dir = argv[4];
  const char* journal_path = argv[5];
  bool stay_resident = false;
  bool embedded = false;
  bool tls = false;
  uint16_t port = 0;
  for (int i = 6; i < argc; ++i) {
    if (std::strcmp(argv[i], "--stay-resident") == 0) {
      stay_resident = true;
    } else if (std::strcmp(argv[i], "--embedded") == 0) {
      embedded = true;
    } else if (std::strcmp(argv[i], "--tls") == 0) {
      tls = true;
    } else if (std::strncmp(argv[i], "--port=", 7) == 0) {
      if (!ParsePort(argv[i] + 7, &port)) {
        fprintf(stderr, "Invalid port: %s\n", argv[i] + 7);
        return 1;
      }
    } else {
      fprintf(stderr, "Unknown option: %s\n", argv[i]);
      return 1;
    }
  }

  auto platform_buf = ReadFileBuffer(platform_path);
  auto app_buf = ReadFileBuffer(app_path);
  CHECK(platform_buf && app_buf);

  std::shared_ptr<ctr::KernelBuffer> program_buf = platform_buf;
  uint32_t program_flags = ctr::kProgramExternalKernel;
  if (embedded) {
    program_buf = ConcatBuffers(*platform_buf, *app_buf);
    app_buf.reset();
    program_flags = 0u;
  }

  struct FileGuard {
    FILE* file = nullptr;
    ~FileGuard() {
      if (file != nullptr) fclose(file);
    }
  } journal_guard{fopen(journal_path, "a")};
  CHECK(journal_guard.file != nullptr);
  FILE* journal = journal_guard.file;

  const std::string hash(64, 'a');
  const std::string run_id(32, 'b');
  ctr::Program program = {
      nullptr,
      nullptr,
      program_buf->bytes.get(),
      program_buf->size,
      {"vm_service_host", "jit", hash.c_str(), hash.c_str()},
      program_flags};

  ctr::RunConfig run;
  run.schema = "2";
  run.run_id = run_id;
  run.fixture = "vm_service_host";
  run.mode = "jit";
  run.compatibility = hash;
  run.artifact_sha256 = hash;
  run.build_id = hash;
  run.environment = "host";
  run.vm_service = {true, port, stay_resident, tls};

  ctr::Runner runner;
  ctr::Report report;
  StderrSink sink;
  std::atomic<int> stdin_interrupts{0};
  std::atomic<int> stop_io_calls{0};
  std::atomic<int> reset_io_calls{0};
  ctr::VmServiceContext vm_service_ctx;

  struct CleanupState {
    ctr::Report& report;
    ctr::Runner& runner;
    ctr::VmServiceContext& vm_service_ctx;
    bool vm_service_installed = false;
    bool io_bootstrapped = false;
    bool vm_initialized = false;
    bool report_attached = false;

    ~CleanupState() {
      vm_service_ctx.shutting_down.store(true, std::memory_order_release);
      runner.BeginShutdown();
      if (vm_initialized) {
        char* err = Dart_Cleanup();
        if (err != nullptr) {
          report.Output(err);
          free(err);
        }
      }
      if (vm_service_installed) {
        ctr::UnregisterVmServiceRootCallbacks();
        ctr::InstallVmServiceContext(nullptr);
      }
      if (io_bootstrapped) {
        dart::bin::CleanupDartIo();
      }
      if (report_attached) {
        report.Attach(nullptr);
      }
    }
  } cleanup{report, runner, vm_service_ctx};

  report.Attach(&sink);
  cleanup.report_attached = true;
  CHECK(report.Begin(run, journal, program.build, {}, !embedded));

  ctr::IsolateGroupContext group;
  group.report = &report;
  group.script = app_path;
  group.kernel = std::move(app_buf);
  if (const char* romfs_root = getenv("CTR_TEST_ROMFS_ROOT");
      romfs_root != nullptr && romfs_root[0] != '\0') {
    group.romfs_root = romfs_root;
    std::string pkg_error;
    if (!ctr::LoadRomfsPackageConfig(group.romfs_root,
                                     &group.package_config_uri,
                                     &group.package_config_json, &pkg_error)) {
      fprintf(stderr, "RomFS package_config load failed: %s\n",
              pkg_error.c_str());
      return 1;
    }
  }

  const char* flag = getenv("CTR_TEST_VM_FLAG");
  char* error = flag ? Dart_SetVMFlags(1, &flag) : Dart_SetVMFlags(0, nullptr);
  if (error) {
    fprintf(stderr, "%s\n", error);
    free(error);
    return 1;
  }

  ctr::KernelSlices slices;
  CHECK(ctr::SplitConcatenatedKernel(program.kernel, program.kernel_size,
                                     &slices));
  if (embedded) {
    CHECK(slices.subprogram_count >= 2);
  }
  vm_service_ctx.report = &report;
  vm_service_ctx.runner = &runner;
  vm_service_ctx.config = run.vm_service;
  vm_service_ctx.platform_kernel = slices.platform;
  vm_service_ctx.platform_kernel_size = slices.platform_size;
  vm_service_ctx.temp_root = temp_dir;
  vm_service_ctx.restart_supported = true;
  vm_service_ctx.on_interrupt_stdin = [&] {
    stdin_interrupts.fetch_add(1, std::memory_order_relaxed);
  };
  vm_service_ctx.on_stop_blocking_io = [&] {
    stop_io_calls.fetch_add(1, std::memory_order_relaxed);
  };
  ctr::InstallVmServiceContext(&vm_service_ctx);
  ctr::RegisterVmServiceRootCallbacks(&vm_service_ctx);
  cleanup.vm_service_installed = true;

  dart::bin::SetSystemTempDirectory(temp_dir);
  dart::bin::BootstrapDartIo();
  cleanup.io_bootstrapped = true;
  dart::bin::SetExitCode(0);

  Dart_InitializeParams params = {};
  params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  params.create_group = ctr::Embedder::CreateIsolateGroup;
  params.initialize_isolate = ctr::Embedder::InitializeChildIsolate;
  params.shutdown_isolate = ctr::Embedder::ShutdownChildIsolate;
  params.cleanup_isolate = ctr::Embedder::CleanupChildIsolate;
  params.cleanup_group = ctr::Embedder::CleanupGroup;
  params.file_open = dart::bin::DartUtils::OpenFile;
  params.file_read = dart::bin::DartUtils::ReadFile;
  params.file_write = dart::bin::DartUtils::WriteFile;
  params.file_close = dart::bin::DartUtils::CloseFile;
  params.entropy_source = HostEntropy;
  error = Dart_Initialize(&params);
  if (error) {
    fprintf(stderr, "%s\n", error);
    free(error);
    return 1;
  }
  cleanup.vm_initialized = true;

  ctr::Completion completion;
  std::thread owner([&] {
    ctr::Embedder application(
        program, runner, group, run.args, true,
        [&] { reset_io_calls.fetch_add(1, std::memory_order_relaxed); },
        [&] { stdin_interrupts.fetch_add(1, std::memory_order_relaxed); });
    CHECK(group.kernel == nullptr);
    completion = runner.Run(application, dart::bin::GetExitCode,
                            {true, stay_resident});
  });
  owner.join();
  group.BeginShutdown();
  vm_service_ctx.shutting_down.store(true, std::memory_order_release);
  runner.BeginShutdown();
  error = Dart_Cleanup();
  cleanup.vm_initialized = false;
  if (error) report.Output(error);
  ctr::UnregisterVmServiceRootCallbacks();
  ctr::InstallVmServiceContext(nullptr);
  cleanup.vm_service_installed = false;
  dart::bin::CleanupDartIo();
  cleanup.io_bootstrapped = false;
  const ctr::Outcome result = report.End(completion, error == nullptr);
  report.Attach(nullptr);
  cleanup.report_attached = false;
  free(error);
  CHECK(fclose(journal) == 0);
  journal_guard.file = nullptr;
  return result == ctr::Outcome::pass         ? 0
         : result == ctr::Outcome::incomplete ? 2
                                              : 1;
}
}  // namespace

int main(int argc, char** argv) {
  if (argc >= 2 && std::strcmp(argv[1], "--vm-service") == 0) {
    return RunVmServiceMode(argc, argv);
  }
  CHECK(argc == 4 || argc == 5);
  std::ifstream file(argv[1], std::ios::binary);
  std::vector<uint8_t> kernel((std::istreambuf_iterator<char>(file)), {});
  CHECK(!kernel.empty());
  FILE* config = fopen(argv[2], "r");
  FILE* journal = fopen(argv[3], "a");
  CHECK(config != nullptr && journal != nullptr);
  const char* external_inbox = getenv("CTR_TEST_EXTERNAL_INBOX");
  const bool external_kernel = external_inbox != nullptr;
  std::string hash(64, 'a');
  ctr::Program program = {
      nullptr,
      nullptr,
      kernel.data(),
      static_cast<intptr_t>(kernel.size()),
      {external_kernel ? "split_jit_runner" : "async", "jit", hash.c_str(),
       hash.c_str()},
      external_kernel ? ctr::kProgramExternalKernel : 0u};
  ctr::Runner runner;
  ctr::Report report;
  ctr::RunConfig run;
  CHECK(ctr::ReadConfig(config, &run) &&
        report.Begin(run, journal, program.build, {}, external_kernel));
  fclose(config);
  ctr::IsolateGroupContext group;
  if (const char* romfs_root = getenv("CTR_TEST_ROMFS_ROOT");
      romfs_root != nullptr && romfs_root[0] != '\0') {
    group.romfs_root = romfs_root;
    std::string pkg_error;
    if (!ctr::LoadRomfsPackageConfig(group.romfs_root,
                                     &group.package_config_uri,
                                     &group.package_config_json, &pkg_error)) {
      fprintf(stderr, "RomFS package_config load failed: %s\n",
              pkg_error.c_str());
      return 1;
    }
  }
  if (external_kernel) {
    ctr::ExternalKernelResult loaded;
    if (!ctr::LoadVerifiedExternalKernel(external_inbox, run.artifact_sha256,
                                         &loaded) ||
        !Dart_IsKernel(loaded.bytes.get(), loaded.size)) {
      fprintf(stderr, "External kernel load failed: %s\n",
              loaded.error.c_str());
      return 1;
    }
    auto buf = std::make_shared<ctr::KernelBuffer>();
    buf->bytes = std::move(loaded.bytes);
    buf->size = loaded.size;
    group.kernel = std::move(buf);
  }
  // One optional VM flag, e.g. --link_natives_lazily to take AOT's native path.
  const char* flag = getenv("CTR_TEST_VM_FLAG");
  char* error = flag ? Dart_SetVMFlags(1, &flag) : Dart_SetVMFlags(0, nullptr);
  if (error) {
    fprintf(stderr, "%s\n", error);
    free(error);
    return 1;
  }
  group.report = &report;
  group.script = argv[1];
  Dart_InitializeParams params = {};
  params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  params.create_group = ctr::Embedder::CreateIsolateGroup;
  params.initialize_isolate = ctr::Embedder::InitializeChildIsolate;
  params.shutdown_isolate = ctr::Embedder::ShutdownChildIsolate;
  params.cleanup_isolate = ctr::Embedder::CleanupChildIsolate;
  params.cleanup_group = ctr::Embedder::CleanupGroup;
  params.file_open = dart::bin::DartUtils::OpenFile;
  params.file_read = dart::bin::DartUtils::ReadFile;
  params.file_write = dart::bin::DartUtils::WriteFile;
  params.file_close = dart::bin::DartUtils::CloseFile;
  params.entropy_source = HostEntropy;
  dart::bin::BootstrapDartIo();
  dart::bin::SetExitCode(0);
  error = Dart_Initialize(&params);
  if (error) {
    fprintf(stderr, "%s\n", error);
    free(error);
    return 1;
  }
  std::thread stop;
  if (argc == 5)
    stop = std::thread([&] {
      getchar();
      runner.RequestStop();
    });
  ctr::Completion completion;
  std::thread owner([&] {
    ctr::Embedder application(program, runner, group, run.args);
    completion = runner.Run(application, dart::bin::GetExitCode);
  });
  owner.join();
  if (stop.joinable()) stop.join();
  group.BeginShutdown();
  error = Dart_Cleanup();
  if (error) report.Output(error);
  dart::bin::CleanupDartIo();
  const ctr::Outcome result = report.End(completion, error == nullptr);
  free(error);
  CHECK(fclose(journal) == 0);
  return result == ctr::Outcome::pass         ? 0
         : result == ctr::Outcome::incomplete ? 2
                                              : 1;
}
