#include <3ds.h>
#include <arpa/inet.h>
#include <malloc.h>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>
#include <type_traits>
#include <unistd.h>
#include <vector>
#include "bin/dart_io_api.h"
#include "bin/dartutils.h"
#include "bin/socket.h"
#include "ctr/runtime_hooks.h"
#include "embedder.h"
#include "input.h"
#include "kernel_loader.h"
#include "kernel_slice.h"
#include "keyboard.h"
#include "link.h"
#include "loader.h"
#include "resource_limits.h"
#include "rosalina.h"
#include "ctr/thread_priorities.h"
#include "stdin_source.h"
#include "storage.h"
#include "vm_service.h"
#include "vm/os.h"
#include "vm/os_thread.h"

// Supplied by the AOT/JIT packaging layer. Linked image/kernel ownership remains
// with that layer until this launcher has joined the runner and cleaned the VM.
extern const ctr::Program ctr_program;
// Optional, zero-terminated list of NUL-terminated options in the read-only
// program payload. Older payloads and ordinary builds omit this symbol.
extern "C" const char ctr_vm_options[] __attribute__((weak));
// Reserve real main-stack space for VM initialization; measure it on the device.
extern "C" {
u32 __stacksize__ = 512 * 1024;
extern char* fake_heap_start;
extern char* fake_heap_end;
}

namespace {
// dart:io's Directory.systemTemp: a folder on the SD card cleared at start.
constexpr char kTemp[] = "sdmc:/dartbrew/tmp";
constexpr char kTempDart[] = "/dartbrew/tmp";
struct Run {
  ctr::Runner runner;
  ctr::Report report;
  ctr::IsolateGroupContext group;
  ctr::Completion completion;
  std::string script;
  std::vector<std::string> args;
  ctr::RunOptions options;
  ctr::StdinSource* input = nullptr;
  std::atomic<bool> done{false};
  std::atomic<bool> keepalives_done{false};
  LightEvent keepalives_stop{};
  dart::ThreadJoinId join = dart::OSThread::kInvalidThreadJoinId;
};
void Execute(dart::uword parameter) {
  auto* run = reinterpret_cast<Run*>(parameter);
  run->join = dart::OSThread::GetCurrentThreadJoinId(dart::OSThread::Current());
  ctr::Embedder application(
      ctr_program, run->runner, run->group, run->args,
      run->options.vm_service_enabled,
      [run] {
        if (run->input) run->input->Reset();
      },
      [run] {
        if (run->input) run->input->Stop();
      });
  run->completion =
      run->runner.Run(application, dart::bin::GetExitCode, run->options);
  run->done.store(true, std::memory_order_release);
}
// dart:io's standard streams (SetCtrStdio) and exit() (SetExitHook) are plain
// function pointers; they reach the run through these.
struct Hooks {
  ctr::Report* report = nullptr;
  ctr::StdinSource* input = nullptr;
  ctr::Runner* runner = nullptr;
  bool vm_service_enabled = false;
} hooks;
bool WriteStdio(intptr_t fd, const uint8_t* buffer, intptr_t length) {
  hooks.report->Stdio(static_cast<int>(fd), reinterpret_cast<const char*>(buffer),
                      static_cast<size_t>(length));
  return true;
}
intptr_t ReadStdin(uint8_t* buffer, intptr_t length) {
  // Show a prompt written without a newline before waiting for input.
  hooks.report->Flush();
  return hooks.input->Read(buffer, length);
}
// Release blocked dart:io calls before waiting for the application thread
// or the VM. A child isolate can call exit while its parent is asleep.
void StopBlockingIo() {
  hooks.input->Stop();
  dart::bin::InterruptCtrSleeps();
}
void Exited(int64_t code) {
  hooks.runner->Exit(code);
  if (hooks.vm_service_enabled) {
    hooks.input->Stop();
  } else {
    StopBlockingIo();
  }
}
// CPU-bound workers share core 0 with the main loop. Keepalives must still
// reach the host when those workers are busy or Dart is in a native call.
constexpr size_t kKeepaliveStackBytes = 32 * 1024;
void SendKeepalives(void* parameter) {
  auto* run = static_cast<Run*>(parameter);
  constexpr int64_t kKeepaliveIntervalNanos = 2000000000LL;
  for (;;) {
    LightEvent_WaitTimeout(&run->keepalives_stop, kKeepaliveIntervalNanos);
    if (LightEvent_TryWait(&run->keepalives_stop) != 0 ||
        run->keepalives_done.load(std::memory_order_acquire)) {
      break;
    }
    run->report.Keepalive();
  }
  DartCtrCleanupThreadTls();
}
bool Entropy(uint8_t* buffer, intptr_t length) {
  return dart::OS::GetEntropy(buffer, length);
}
std::optional<size_t> QueryAvailableCHeapBytes() {
  const uintptr_t heap_start = reinterpret_cast<uintptr_t>(fake_heap_start);
  const uintptr_t heap_end = reinterpret_cast<uintptr_t>(fake_heap_end);
  if (heap_end <= heap_start) return std::nullopt;
  const size_t total_heap = static_cast<size_t>(heap_end - heap_start);
  const struct mallinfo mi = mallinfo();
  size_t used_heap = 0;
  if constexpr (std::is_signed_v<decltype(mi.uordblks)>) {
    if (mi.uordblks > 0) used_heap = static_cast<size_t>(mi.uordblks);
  } else {
    used_heap = static_cast<size_t>(mi.uordblks);
  }
  return total_heap > used_heap ? total_heap - used_heap : 0u;
}
}
int main(int argc, char** argv) {
  gfxInitDefault();
  consoleInit(GFX_TOP, nullptr);
  Result filesystem = fsInit();
  if (R_FAILED(filesystem)) { gfxExit(); return 1; }
  Run run;
  // libctru's default argv setup moved the netloader's trailing host token into
  // __3dslink_host (zero for SD-card and Azahar launches). Only accept
  // --dartbrew-link=<ip> when __3dslink_host is zero; never let argv override
  // an ordinary netloader launch or accept 0.0.0.0.
  uint8_t link_host[4];
  const bool paired =
      ctr::ParseLinkHost(__3dslink_host.s_addr, argc, argv, link_host);
  ctr::RunConfig identity;
  ctr::ArgIdentity from_args = ctr::ReadArgs(argc, argv, ctr_program.build, link_host, &identity);
  bool identified = from_args == ctr::ArgIdentity::ok;
  if (from_args == ctr::ArgIdentity::absent) {
    FILE* config = fopen("sdmc:/ctr-runtime-run.cfg", "r");
    identified = ctr::ReadConfig(config, &identity);
    if (config) fclose(config);
  }
  // Rosalina consumes the selected target at the next homebrew launch.
  // Receipts are only armed from hardware argv identity, never from a stale
  // ctr-runtime-run.cfg fallback; any other paired launch still returns to
  // dartbrew-link with no receipt.
  const ctr::LinkReturnPlan link_return =
      ctr::PlanLinkReturn(paired, from_args, identity);
  if (link_return.on_start && !ctr::ScheduleLaunch(*link_return.on_start)) {
    printf("Could not schedule return to dartbrew-link.\n");
    fsExit();
    gfxExit();
    return 1;
  }
  if (identified) {
    run.args = identity.args;
    run.options = {identity.vm_service.enabled,
                   identity.vm_service.stay_resident};
  }
  // Start soc:U once per identified run before connecting the host link or
  // bootstrapping dart:io so SocketService remains the single owner of socInit
  // and its 0x1000-aligned buffer. Failure is non-fatal so non-network apps
  // without a host link still run; link.Open still reports sockets.error().
  ctr::SocketService sockets;
  ctr::Link link;
  std::string link_error;
  bool vm_service_link_failed = false;
  if (identified) {
    sockets.Start();
    if (identity.host &&
        link.Open(sockets, identity.address, identity.port, &link_error,
                  identity.host_tls_sha256)) {
      run.report.Attach(&link);
    }
    if (identity.vm_service.enabled && !link.connected()) {
      vm_service_link_failed = true;
      identity.vm_service.enabled = false;
      identity.vm_service.stay_resident = false;
      run.options = {false, false};
    }
  }
  const bool external_kernel =
      (ctr_program.flags & ctr::kProgramExternalKernel) != 0;
  FILE* journal = fopen("sdmc:/ctr-runtime.log", "a");
  bool began = identified &&
               run.report.Begin(identity, journal, ctr_program.build,
                                link_error, external_kernel);
  bool initialized = false, cleanup = true;
  ctr::Outcome outcome = ctr::Outcome::fail;
  ctr::Input input;
  ctr::Keyboard keyboard(ctr::Keyboard::SystemPrompt);
  // stdin comes from the host link when one is connected, and from the
  // software keyboard otherwise (R3).
  ctr::StdinSource standard_input(link.connected() ? static_cast<ctr::Source&>(link) : keyboard);
  run.input = &standard_input;
  hooks = {&run.report, &standard_input, &run.runner,
           identity.vm_service.enabled};
  if (began) {
    // Report::Begin validated the run ID. Azahar omits argv[0], so the CLI
    // stages the executable on the guest SD card under this run's ID.
    const char* executable = argc > 0 ? argv[0] : nullptr;
    std::string staged;
    if (identity.environment == "azahar") {
      staged = "sdmc:/dartbrew-azahar/" + identity.run_id + ".3dsx";
      if (access(staged.c_str(), F_OK) == 0) executable = staged.c_str();
    }
    const std::string folder = ctr::AppFolder(executable);
    if (chdir(folder.empty() ? "sdmc:/" : folder.c_str()) != 0)
      run.report.Output("CTR working directory could not be set");
    if (!folder.empty()) run.script = executable + strlen("sdmc:");
    else if (executable) run.script = executable;
    if (!ctr::ClearDirectory(kTemp))
      run.report.Output("CTR temporary directory sdmc:/dartbrew/tmp could not be cleared");
    const bool input_ready = input.Start();
    if (!input_ready) {
      char message[160];
      snprintf(message, sizeof(message),
               "CTR input initialization failed: result=0x%08x shared_memory=%p",
               static_cast<unsigned int>(input.status()),
               static_cast<void*>(const_cast<u32*>(hidSharedMem)));
      run.report.Output(message);
    }
    bool romfs_mounted = false;
    bool romfs_ready = true;
    if ((ctr_program.flags & ctr::kProgramHasRomfs) != 0) {
      Result mounted = romfsMountSelf("romfs");
      if (R_FAILED(mounted)) {
        romfs_ready = false;
        char message[128];
        snprintf(message, sizeof(message),
                 "CTR romfs mount failed: result=0x%08x",
                 static_cast<unsigned int>(mounted));
        run.report.Output(message);
      } else {
        romfs_mounted = true;
      }
    }
    const bool precompiled = Dart_IsPrecompiledRuntime();
    bool mode = !strcmp(ctr_program.build.mode, precompiled ? "aot" : "jit");
    bool start = mode && input_ready && romfs_ready;
    if (romfs_mounted && start) {
      std::string pkg_error;
      if (!ctr::LoadRomfsPackageConfig("", &run.group.package_config_uri,
                                       &run.group.package_config_json,
                                       &pkg_error)) {
        run.report.Output(pkg_error.c_str());
        start = false;
      }
    }
    if (vm_service_link_failed) {
      run.report.Output("VM service requires a connected host link");
      start = false;
    }
    if (external_kernel && start) {
      if (precompiled) {
        run.report.Output("External kernel is unsupported in AOT builds");
        start = false;
      } else {
        ctr::ExternalKernelResult loaded;
        if (!ctr::LoadVerifiedExternalKernel(ctr::kExternalKernelInboxDir,
                                             identity.artifact_sha256,
                                             &loaded) ||
            !Dart_IsKernel(loaded.bytes.get(), loaded.size)) {
          run.report.Output(loaded.error.empty()
                                ? "External kernel binary is invalid"
                                : loaded.error.c_str());
          start = false;
        } else {
          auto kernel = std::make_shared<ctr::KernelBuffer>();
          kernel->bytes = std::move(loaded.bytes);
          kernel->size = loaded.size;
          run.group.kernel = std::move(kernel);
        }
      }
    }
    // Match the SDK launcher: AOT sets --precompilation, both modes forward
    // --enable_asserts when enabled, and both enforce bounded CTR heap limits
    // derived from available C heap so exhaustion throws OutOfMemoryError.
    const ctr::HeapBudget heap_budget = ctr::ComputeHeapBudget(
        QueryAvailableCHeapBytes(), precompiled, identity.vm_service.enabled);
    const ctr::HeapFlagStrings heap_flags = ctr::FormatHeapFlags(heap_budget);
    std::vector<const char*> vm_flags;
    if (precompiled) vm_flags.push_back("--precompilation");
    if ((ctr_program.flags & ctr::kProgramEnableAsserts) != 0) {
      vm_flags.push_back("--enable_asserts");
    }
    vm_flags.push_back(heap_flags.old_gen);
    vm_flags.push_back(heap_flags.new_gen);
    for (const char* flag = ctr_vm_options; flag && *flag;
         flag += strlen(flag) + 1) {
      if (!ctr::FitsHeapBudget(flag, heap_budget)) {
        run.report.Output("Requested Dart heap exceeds the launch budget");
        start = false;
        break;
      }
      // The SDK's standalone launcher consumes these in main_options.cc.
      if (strcmp(flag, "--short_socket_read") == 0) {
        dart::bin::Socket::set_short_socket_read(true);
      } else if (strcmp(flag, "--short_socket_write") == 0) {
        dart::bin::Socket::set_short_socket_write(true);
      } else if (strcmp(flag, "--disable-exit") == 0) {
        run.group.disable_exit = true;
      } else if (strcmp(flag, "--compile_all") == 0) {
        run.group.compile_all = true;
      } else {
        vm_flags.push_back(flag);
      }
    }
    char* error =
        start ? Dart_SetVMFlags(vm_flags.size(), vm_flags.data()) : nullptr;
    if (!mode) run.report.Output("artifact mode differs from linked runtime");
    if (error) { run.report.Output(error); free(error); }
    else if (start) {
      // dart:io's event handler thread, started before the VM as the SDK's
      // embedder does.
      dart::bin::SetExecutableName(executable ? executable : "");
      dart::bin::SetSystemTempDirectory(kTempDart);
      dart::bin::SetCtrStdio({WriteStdio, ReadStdin});
      dart::bin::SetExitHook(Exited);
      dart::bin::BootstrapDartIo();
      ctr::DynamicLibraryLoader::Config loader_config;
      loader_config.app_dir = folder;
      loader_config.fixture = identity.fixture.c_str();
      loader_config.has_romfs = romfs_mounted;
      ctr::DynamicLibraryLoader dl_loader(std::move(loader_config));
      ctr::InstallDynamicLibraryLoader(&dl_loader);
      run.group.report = &run.report;
      run.group.script = run.script.c_str();
      ctr::VmServiceContext vm_service_ctx;
      bool vm_service_installed = false;
      if (identity.vm_service.enabled) {
        bool restart_supported = false;
        ctr::KernelSlices platform_slices;
        if (!precompiled &&
            ctr::SplitConcatenatedKernel(ctr_program.kernel,
                                         ctr_program.kernel_size,
                                         &platform_slices)) {
          vm_service_ctx.platform_kernel = platform_slices.platform;
          vm_service_ctx.platform_kernel_size = platform_slices.platform_size;
          restart_supported =
              external_kernel || platform_slices.subprogram_count >= 2;
        }
        vm_service_ctx.report = &run.report;
        vm_service_ctx.runner = &run.runner;
        vm_service_ctx.config = identity.vm_service;
        vm_service_ctx.temp_root = kTempDart;
        vm_service_ctx.restart_supported = restart_supported;
        vm_service_ctx.on_interrupt_stdin = [&standard_input] {
          standard_input.Stop();
        };
        vm_service_ctx.on_stop_blocking_io = StopBlockingIo;
        ctr::InstallVmServiceContext(&vm_service_ctx);
        ctr::RegisterVmServiceRootCallbacks(&vm_service_ctx);
        vm_service_installed = true;
      }
      Dart_InitializeParams params = {};
      params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
      params.create_group = ctr::Embedder::CreateIsolateGroup;
      params.initialize_isolate = ctr::Embedder::InitializeChildIsolate;
      params.shutdown_isolate = ctr::Embedder::ShutdownChildIsolate;
      params.cleanup_isolate = ctr::Embedder::CleanupChildIsolate;
      params.cleanup_group = ctr::Embedder::CleanupGroup;
      // NativeRuntime writes heap snapshots through the embedder.
      params.file_open = dart::bin::DartUtils::OpenFile;
      params.file_read = dart::bin::DartUtils::ReadFile;
      params.file_write = dart::bin::DartUtils::WriteFile;
      params.file_close = dart::bin::DartUtils::CloseFile;
      params.entropy_source = Entropy;
      // No service/kernel isolate or executable-page probe.
      error = Dart_Initialize(&params);
      if (error) { run.report.Output(error); free(error); }
      else initialized = true;
      if (initialized) {
        Thread keepalives = nullptr;
        // Keep the root isolate responsive while workers share core 0.
        // TryStartOnProcessor retries on core 0 if core 2 is unavailable.
        if (dart::OSThread::TryStartOnProcessor(
                "CTR application", Execute, reinterpret_cast<dart::uword>(&run),
                2) != 0) {
          run.report.Output("application runner creation failed");
        } else {
          bool input_lost = false;
          LightEvent_Init(&run.keepalives_stop, RESET_STICKY);
          keepalives = threadCreate(SendKeepalives, &run, kKeepaliveStackBytes,
                                    dart::ctr::kServicePriority, 0, false);
          if (!keepalives) {
            run.report.Output("CTR keepalive thread could not start");
          }
          // The same stop path covers application and child isolates.
          while (!run.done.load(std::memory_order_acquire)) {
            if (!aptMainLoop()) {
              run.runner.RequestStop();
              StopBlockingIo();
            } else if (!input_lost) {
              u32 keys = 0;
              if (!input.Poll(&keys)) {
                input_lost = true;
                cleanup = false;
                run.runner.Fail();
                StopBlockingIo();
              } else if (keys & KEY_START) {
                run.runner.RequestStop();
                StopBlockingIo();
              }
            }
            // A stdin read without a host link opens the keyboard here.
            keyboard.Serve();
            gspWaitForVBlank();
          }
          dart::OSThread::Join(run.join);
          if (input_lost)
            run.report.Output("CTR input shared memory became unavailable");
        }
        // Reject late spawns, wake children blocked on stdin or sleep,
        // then shut down the VM (killing and joining remaining child isolates
        // while EventHandler, IOService, Report, and keepalives remain alive).
        run.group.BeginShutdown();
        if (vm_service_installed) {
          vm_service_ctx.shutting_down.store(true, std::memory_order_release);
        }
        run.runner.BeginShutdown();
        StopBlockingIo();
        error = Dart_Cleanup();
        if (error) { cleanup = false; run.report.Output(error); free(error); }
        run.keepalives_done.store(true, std::memory_order_release);
        LightEvent_Signal(&run.keepalives_stop);
        if (keepalives) {
          threadJoin(keepalives, U64_MAX);
          threadFree(keepalives);
        }
      }
      if (vm_service_installed) {
        ctr::UnregisterVmServiceRootCallbacks();
        ctr::InstallVmServiceContext(nullptr);
      }
      ctr::InstallDynamicLibraryLoader(nullptr);
      dl_loader.UnloadAll();
      dart::bin::CleanupDartIo();
    }
    if (romfs_mounted) {
      Result unmounted = romfsUnmount("romfs");
      if (R_FAILED(unmounted)) {
        cleanup = false;
        char message[128];
        snprintf(message, sizeof(message),
                 "CTR romfs unmount failed: result=0x%08x",
                 static_cast<unsigned int>(unmounted));
        run.report.Output(message);
      }
    }
    input.Stop();
    outcome = run.report.End(run.completion, cleanup);
  }
  run.report.Attach(nullptr);
  link.Close();
  sockets.Stop();
  if (journal && fclose(journal)) outcome = ctr::Outcome::fail;
  if (link_return.on_complete && began &&
      !ctr::ScheduleLaunch(*link_return.on_complete)) {
    outcome = ctr::Outcome::fail;
  }
  fsExit();
  gfxExit();
  return began && outcome == ctr::Outcome::pass ? 0 : 1;
}
