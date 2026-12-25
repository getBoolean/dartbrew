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
#include "embedder.h"
#include "input.h"
#include "keyboard.h"
#include "link.h"
#include "loader.h"
#include "resource_limits.h"
#include "rosalina.h"
#include "ctr/thread_priorities.h"
#include "stdin_source.h"
#include "storage.h"
#include "vm/os.h"
#include "vm/os_thread.h"

// Supplied by the AOT/JIT packaging layer. Linked image/kernel ownership remains
// with that layer until this launcher has joined the runner and cleaned the VM.
extern const ctr::Program ctr_program;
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
  std::atomic<bool> done{false};
  std::atomic<bool> keepalives_done{false};
  dart::ThreadJoinId join = dart::OSThread::kInvalidThreadJoinId;
};
void Execute(dart::uword parameter) {
  auto* run = reinterpret_cast<Run*>(parameter);
  run->join = dart::OSThread::GetCurrentThreadJoinId(dart::OSThread::Current());
  ctr::Embedder application(ctr_program, run->runner, run->group, run->args);
  run->completion = run->runner.Run(application, dart::bin::GetExitCode);
  run->done.store(true, std::memory_order_release);
}
// dart:io's standard streams (SetCtrStdio) and exit() (SetExitHook) are plain
// function pointers; they reach the run through these.
struct Hooks {
  ctr::Report* report = nullptr;
  ctr::StdinSource* input = nullptr;
  ctr::Runner* runner = nullptr;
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
void Exited(int64_t code) { hooks.runner->Exit(code); }
// Dart threads and this main thread run on core 0 at kApplicationPriority, so
// a CPU-bound program would starve a main-loop keepalive; a thread at
// kServicePriority preempts it.
void SendKeepalives(void* parameter) {
  auto* run = static_cast<Run*>(parameter);
  while (!run->keepalives_done.load(std::memory_order_acquire)) {
    svcSleepThread(2000000000LL);
    if (!run->keepalives_done.load(std::memory_order_acquire)) {
      run->report.Keepalive();
    }
  }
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
  // Directory.current starts in the application's folder from argv[0], or at
  // the SD card root when argv names none (KTD6).
  const char* executable = argc > 0 ? argv[0] : nullptr;
  const std::string folder = ctr::AppFolder(executable);
  const bool in_folder = chdir(folder.empty() ? "sdmc:/" : folder.c_str()) == 0;
  // Platform.script and Platform.executable: the application file, in the
  // path model's form for the script. Without argv both are empty, and
  // Platform.script is then Uri.base.
  if (!folder.empty()) run.script = executable + strlen("sdmc:");
  else if (executable) run.script = executable;
  // libctru's default argv setup moved the netloader's trailing host token into
  // __3dslink_host (zero for SD-card and Azahar launches).
  uint8_t link_host[4];
  memcpy(link_host, &__3dslink_host.s_addr, sizeof(link_host));
  // Only accept --dartbrew-link=<ip> when libctru did not supply an authentic
  // 3dslink host token; never let argv override an ordinary netloader launch.
  const bool paired =
      __3dslink_host.s_addr == 0 && argc > 1 &&
      strncmp(argv[argc - 1], ctr::kLinkHostPrefix,
              sizeof(ctr::kLinkHostPrefix) - 1) == 0 &&
      inet_pton(AF_INET, argv[argc - 1] + sizeof(ctr::kLinkHostPrefix) - 1,
                link_host) == 1;
  ctr::RunConfig identity;
  ctr::ArgIdentity from_args = ctr::ReadArgs(argc, argv, ctr_program.build, link_host, &identity);
  bool identified = from_args == ctr::ArgIdentity::ok;
  if (from_args == ctr::ArgIdentity::absent) {
    FILE* config = fopen("sdmc:/ctr-runtime-run.cfg", "r");
    identified = ctr::ReadConfig(config, &identity);
    if (config) fclose(config);
  }
  // Rosalina consumes the selected target at the next homebrew launch.
  // An early exit in the runtime must return to the loader without issuing
  // a receipt. The normal teardown replaces this marker after Report::End.
  // Never arm return_to_link from a stale ctr-runtime-run.cfg fallback.
  const bool return_to_link =
      paired && from_args == ctr::ArgIdentity::ok &&
      ctr::ValidRunId(identity.run_id);
  if (return_to_link &&
      !ctr::ScheduleLaunch(
          ctr::ReturnToLink(identity.run_id, ctr::LinkReturn::interrupted))) {
    printf("Could not schedule return to dartbrew-link.\n");
    fsExit();
    gfxExit();
    return 1;
  }
  if (identified) run.args = identity.args;
  // Start soc:U once per identified run before connecting the host link or
  // bootstrapping dart:io so SocketService remains the single owner of socInit
  // and its 0x1000-aligned buffer. Failure is non-fatal so non-network apps
  // without a host link still run; link.Open still reports sockets.error().
  ctr::SocketService sockets;
  ctr::Link link;
  std::string link_error;
  if (identified) {
    sockets.Start();
    if (identity.host &&
        link.Open(sockets, identity.address, identity.port, &link_error)) {
      run.report.Attach(&link);
    }
  }
  FILE* journal = fopen("sdmc:/ctr-runtime.log", "a");
  bool began = identified && run.report.Begin(identity, journal, ctr_program.build, link_error);
  bool initialized = false, cleanup = true;
  ctr::Outcome outcome = ctr::Outcome::fail;
  ctr::Input input;
  ctr::Keyboard keyboard(ctr::Keyboard::SystemPrompt);
  // stdin comes from the host link when one is connected, and from the
  // software keyboard otherwise (R3).
  ctr::StdinSource standard_input(link.connected() ? static_cast<ctr::Source&>(link) : keyboard);
  hooks = {&run.report, &standard_input, &run.runner};
  if (began) {
    if (!in_folder) run.report.Output("CTR working directory could not be set");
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
    const bool start = mode && input_ready && romfs_ready;
    // Match the SDK launcher: AOT sets --precompilation, both modes forward
    // --enable_asserts when enabled, and both enforce bounded CTR heap limits
    // derived from available C heap so exhaustion throws OutOfMemoryError.
    const ctr::HeapBudget heap_budget =
        ctr::ComputeHeapBudget(QueryAvailableCHeapBytes(), precompiled);
    const ctr::HeapFlagStrings heap_flags = ctr::FormatHeapFlags(heap_budget);
    const char* vm_flags[4];
    int vm_flag_count = 0;
    if (precompiled) vm_flags[vm_flag_count++] = "--precompilation";
    if ((ctr_program.flags & ctr::kProgramEnableAsserts) != 0) {
      vm_flags[vm_flag_count++] = "--enable_asserts";
    }
    vm_flags[vm_flag_count++] = heap_flags.old_gen;
    vm_flags[vm_flag_count++] = heap_flags.new_gen;
    char* error =
        start ? Dart_SetVMFlags(vm_flag_count, vm_flag_count ? vm_flags : nullptr)
              : nullptr;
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
      loader_config.fixture = ctr_program.build.fixture;
      loader_config.has_romfs = romfs_mounted;
      ctr::DynamicLibraryLoader dl_loader(std::move(loader_config));
      ctr::InstallDynamicLibraryLoader(&dl_loader);
      run.group.report = &run.report;
      run.group.script = run.script.c_str();
      Dart_InitializeParams params = {};
      params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
      params.create_group = ctr::Embedder::CreateIsolateGroup;
      params.initialize_isolate = ctr::Embedder::InitializeChildIsolate;
      params.cleanup_isolate = ctr::Embedder::CleanupChildIsolate;
      params.entropy_source = Entropy;
      // No service/kernel isolate or executable-page probe.
      error = Dart_Initialize(&params);
      if (error) { run.report.Output(error); free(error); }
      else initialized = true;
      if (initialized) {
        Thread keepalives = nullptr;
        if (dart::OSThread::TryStart("CTR application", Execute,
                                     reinterpret_cast<dart::uword>(&run)) !=
            0) {
          run.report.Output("application runner creation failed");
        } else {
          bool input_lost = false;
          keepalives = threadCreate(SendKeepalives, &run, 4 * 1024,
                                    dart::ctr::kServicePriority, 0, false);
          // Stopping also ends stdin, so a program blocked reading it returns.
          while (!run.done.load(std::memory_order_acquire)) {
            if (!aptMainLoop()) {
              run.runner.RequestStop();
              standard_input.Stop();
            } else if (!input_lost) {
              u32 keys = 0;
              if (!input.Poll(&keys)) {
                input_lost = true;
                cleanup = false;
                run.runner.Fail();
                standard_input.Stop();
              } else if (keys & KEY_START) {
                run.runner.RequestStop();
                standard_input.Stop();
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
        // Reject late child-isolate spawns, unblock any child waiting on stdin,
        // then shut down the VM (killing and joining remaining child isolates
        // while EventHandler, IOService, Report, and keepalives remain alive).
        run.group.BeginShutdown();
        standard_input.Stop();
        error = Dart_Cleanup();
        if (error) { cleanup = false; run.report.Output(error); free(error); }
        run.keepalives_done.store(true, std::memory_order_release);
        if (keepalives) {
          threadJoin(keepalives, U64_MAX);
          threadFree(keepalives);
        }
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
  if (return_to_link && began &&
      !ctr::ScheduleLaunch(
          ctr::ReturnToLink(identity.run_id, ctr::LinkReturn::completed))) {
    outcome = ctr::Outcome::fail;
  }
  fsExit();
  gfxExit();
  return began && outcome == ctr::Outcome::pass ? 0 : 1;
}
