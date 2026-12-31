#ifndef CTR_LAUNCHER_LOADER_H_
#define CTR_LAUNCHER_LOADER_H_

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

extern "C" {
struct CtrExportedSymbol {
  const char* name;
  void* address;
};

// Generated per application by dartbrew (exports.S); weak empty defaults live
// in loader.cc so apps without native exports link cleanly.
extern const CtrExportedSymbol ctr_exported_symbols[];
extern const size_t ctr_exported_symbol_count;
}

namespace ctr {

// Narrow executable-memory seam so ELF parsing, bounds checks, relocations,
// init/fini ordering, and RW restoration on unload can be host-tested without
// libctru or Luma3DS SVCs.
struct ExecutableMemoryOps {
  bool (*has_exec_support)(void* ctx);
  void* (*alloc_aligned)(void* ctx, size_t alignment, size_t size);
  void (*free_aligned)(void* ctx, void* ptr, size_t size);
  bool (*protect)(void* ctx,
                  void* address,
                  size_t size,
                  bool writable,
                  bool executable,
                  char** error);
  void (*run_init)(void* ctx, uint32_t address);
  void (*run_fini)(void* ctx, uint32_t address);
  // Returns the 32-bit runtime load address for [image]. Defaults to casting
  // [image] when null (exact on 32-bit CTR; tests on 64-bit hosts override).
  uint32_t (*virtual_base)(void* ctx, void* image);
  void* ctx;
};

// Default ops for the current compilation target (CTR Luma3DS SVCs under
// __3DS__, non-executable stub on host).
ExecutableMemoryOps DefaultExecutableMemoryOps();

// Symbol lookup callback for resolving undefined imports during relocation.
using SymbolLookupFn = bool (*)(void* ctx, const char* name, uint32_t* out);

// Binary-searches a sorted CtrExportedSymbol table.
void* LookupExportedSymbol(const CtrExportedSymbol* table,
                           size_t count,
                           const char* name);

// Production ELF32 ARMv6K hard-float shared-object loader and process symbol
// resolver for CTR DynamicLibrary.{process,executable,open}.
class DynamicLibraryLoader {
 public:
  struct Config {
    std::string app_dir;
    std::string fixture;
    bool has_romfs = false;
    const CtrExportedSymbol* exports = ctr_exported_symbols;
    size_t export_count = ctr_exported_symbol_count;
    ExecutableMemoryOps memory_ops = DefaultExecutableMemoryOps();
    // Optional override for resolving .so imports in unit tests; when null,
    // resolves against [exports, export_count).
    SymbolLookupFn import_resolver = nullptr;
    void* import_resolver_ctx = nullptr;
  };

  static constexpr size_t kPageSize = 0x1000;
  static constexpr size_t kMaxSharedObjectBytes = 16u * 1024u * 1024u;
  static constexpr size_t kMaxTotalSharedObjectBytes = 24u * 1024u * 1024u;
  static constexpr size_t kMaxLoadDepth = 16u;
  static constexpr size_t kMaxNeededCount = 64u;

  explicit DynamicLibraryLoader(Config config);
  ~DynamicLibraryLoader();

  DynamicLibraryLoader(const DynamicLibraryLoader&) = delete;
  DynamicLibraryLoader& operator=(const DynamicLibraryLoader&) = delete;

  // Loads a shared object from disk using the CTR search order.
  // On failure, returns nullptr and sets *error (malloc-allocated).
  void* Open(const char* library_path, char** error);

  // Loads a shared object directly from bytes (used by Open and host tests).
  void* LoadFromBytes(const std::string& canonical_key,
                      const uint8_t* bytes,
                      size_t size,
                      char** error);

  // Resolves a symbol in the process export table (handle == nullptr) or in a
  // loaded shared object (handle != nullptr).
  void* Resolve(void* handle, const char* symbol, char** error);

  // Decrements refcount and unloads when it reaches zero, restoring RW pages
  // before freeing. Returns an error on invalid handles.
  void Unload(void* handle, char** error);

  // Unloads every still-loaded shared object in LIFO order.
  void UnloadAll();

  // Returns the ordered candidate search paths for a library path, or false
  // with *error if library_path is malformed (e.g. contains ".." or ":").
  bool BuildSearchPaths(const char* library_path,
                        std::vector<std::string>* out_paths,
                        char** error,
                        const std::string& parent_dir = std::string()) const;

 private:
  struct Segment {
    uint32_t offset = 0;
    uint32_t size = 0;
    bool writable = false;
    bool executable = false;
  };

  struct Module {
    std::string key;
    uint8_t* image = nullptr;
    uint32_t base = 0;
    uint32_t min_vaddr = 0;
    uint32_t span = 0;
    uint32_t symtab = 0;
    uint32_t nsyms = 0;
    uint32_t strtab = 0;
    uint32_t strsz = 0;
    uint32_t init_array = 0;
    uint32_t init_arraysz = 0;
    uint32_t fini_array = 0;
    uint32_t fini_arraysz = 0;
    std::vector<uint32_t> fini_fns;
    std::vector<Segment> segments;
    std::vector<Module*> dependencies;
    size_t ref_count = 1;
    bool initialized = false;
  };

  void* OpenInternal(const char* library_path,
                     const std::string& parent_dir,
                     std::vector<std::string>* active_keys,
                     char** error);
  void* LoadFromBytesInternal(const std::string& canonical_key,
                              const uint8_t* bytes,
                              size_t size,
                              std::vector<std::string>* active_keys,
                              std::vector<uint8_t>* owned_bytes,
                              char** error);
  static void* LookupSymbolInSingleModule(const Module* mod,
                                          const char* symbol,
                                          void** weak_out);
  static void* ResolveInModuleLocked(const Module* root,
                                     const char* symbol,
                                     bool include_root);
  void ReleaseDependencies(std::vector<Module*> deps);
  void DestroyModule(Module* mod, bool run_fini);
  bool IsValidHandleLocked(const void* handle) const;

  Config config_;
  mutable std::mutex mutex_;
  std::vector<Module*> modules_;
  size_t total_mapped_bytes_ = 0;
};

// Registers a global DynamicLibraryLoader with the Dart VM's CTR hooks.
// Pass nullptr to unregister and clear hooks during shutdown.
void InstallDynamicLibraryLoader(DynamicLibraryLoader* loader);

}  // namespace ctr

#endif  // CTR_LAUNCHER_LOADER_H_
