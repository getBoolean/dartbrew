// Host integration driver for the real VM and dart:io event handler.
// It is not a console launcher or an additional curated acceptance program.
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <thread>
#include <vector>
#include "bin/dart_io_api.h"
#include "embedder.h"
#include "kernel_loader.h"

int main(int argc, char** argv) {
  assert(argc == 4 || argc == 5);
  std::ifstream file(argv[1], std::ios::binary);
  std::vector<uint8_t> kernel((std::istreambuf_iterator<char>(file)), {});
  assert(!kernel.empty());
  FILE* config = fopen(argv[2], "r");
  FILE* journal = fopen(argv[3], "a");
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
  assert(ctr::ReadConfig(config, &run) &&
         report.Begin(run, journal, program.build, {}, external_kernel));
  fclose(config);
  ctr::IsolateGroupContext group;
  if (external_kernel) {
    ctr::ExternalKernelResult loaded;
    if (!ctr::LoadVerifiedExternalKernel(external_inbox, run.artifact_sha256,
                                         &loaded) ||
        !Dart_IsKernel(loaded.bytes.get(), loaded.size)) {
      fprintf(stderr, "External kernel load failed: %s\n",
              loaded.error.c_str());
      return 1;
    }
    group.kernel = std::move(loaded.bytes);
    group.kernel_size = loaded.size;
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
  params.cleanup_isolate = ctr::Embedder::CleanupChildIsolate;
  params.cleanup_group = ctr::Embedder::CleanupGroup;
  dart::bin::BootstrapDartIo();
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
    completion = runner.Run(application, [] { return 0; });
  });
  owner.join();
  if (stop.joinable()) stop.join();
  group.BeginShutdown();
  error = Dart_Cleanup();
  if (error) report.Output(error);
  dart::bin::CleanupDartIo();
  const ctr::Outcome result = report.End(completion, error == nullptr);
  free(error);
  assert(fclose(journal) == 0);
  return result == ctr::Outcome::pass         ? 0
         : result == ctr::Outcome::incomplete ? 2
                                              : 1;
}
