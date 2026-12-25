#include "loader.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <string>
#include <vector>

namespace {

struct MockMemoryState {
  bool exec_supported = true;
  uint32_t next_base = 0x08000000u;
  struct Allocation {
    size_t size = 0;
    uint32_t base = 0;
    // Per-page (writable, executable) permissions.
    std::vector<std::pair<bool, bool>> pages;
  };
  std::map<void*, Allocation> allocations;
  std::vector<uint32_t> inits;
  std::vector<uint32_t> finis;
  int freed_count = 0;
};

bool MockHasExec(void* ctx) {
  return static_cast<MockMemoryState*>(ctx)->exec_supported;
}

void* MockAlloc(void* ctx, size_t alignment, size_t size) {
  assert(alignment == ctr::DynamicLibraryLoader::kPageSize);
  assert(size > 0 && (size % alignment) == 0);
  auto* st = static_cast<MockMemoryState*>(ctx);
  void* ptr = std::malloc(size);
  assert(ptr != nullptr);
  MockMemoryState::Allocation alloc;
  alloc.size = size;
  alloc.base = st->next_base;
  st->next_base += static_cast<uint32_t>(size + 0x10000u);
  alloc.pages.assign(size / alignment, {true, false});
  st->allocations[ptr] = std::move(alloc);
  return ptr;
}

void MockFree(void* ctx, void* ptr, size_t size) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  auto it = st->allocations.find(ptr);
  assert(it != st->allocations.end());
  assert(it->second.size == size);
  // Every page MUST be restored to writable/non-executable before free().
  for (const auto& [w, x] : it->second.pages) {
    assert(w && !x);
  }
  st->allocations.erase(it);
  st->freed_count++;
  std::free(ptr);
}

bool MockProtect(void* ctx,
                 void* address,
                 size_t size,
                 bool writable,
                 bool executable,
                 char** error) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  for (auto& [ptr, alloc] : st->allocations) {
    auto* base = static_cast<uint8_t*>(ptr);
    auto* target = static_cast<uint8_t*>(address);
    if (target >= base && target <= base + alloc.size &&
        size <= static_cast<size_t>((base + alloc.size) - target)) {
      const size_t first =
          static_cast<size_t>(target - base) / ctr::DynamicLibraryLoader::kPageSize;
      const size_t count = size / ctr::DynamicLibraryLoader::kPageSize;
      for (size_t i = 0; i < count; ++i) {
        alloc.pages[first + i] = {writable, executable};
      }
      return true;
    }
  }
  if (error != nullptr) {
    *error = strdup("MockProtect: unknown address");
  }
  return false;
}

void MockRunInit(void* ctx, uint32_t addr) {
  static_cast<MockMemoryState*>(ctx)->inits.push_back(addr);
}

void MockRunFini(void* ctx, uint32_t addr) {
  static_cast<MockMemoryState*>(ctx)->finis.push_back(addr);
}

uint32_t MockVirtualBase(void* ctx, void* ptr) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  return st->allocations.at(ptr).base;
}

ctr::ExecutableMemoryOps MakeMockOps(MockMemoryState* state) {
  return ctr::ExecutableMemoryOps{
      MockHasExec, MockAlloc,   MockFree,        MockProtect,
      MockRunInit, MockRunFini, MockVirtualBase, state};
}

std::vector<uint8_t> ReadFileBytes(const char* path) {
  std::ifstream in(path, std::ios::binary);
  assert(in.good());
  return std::vector<uint8_t>((std::istreambuf_iterator<char>(in)),
                              std::istreambuf_iterator<char>());
}

void TestExportTableBinarySearch() {
  int a = 1, b = 2, c = 3;
  const CtrExportedSymbol table[] = {
      {"alpha", &a},
      {"beta", &b},
      {"gamma", &c},
  };
  assert(ctr::LookupExportedSymbol(table, 3, "alpha") == &a);
  assert(ctr::LookupExportedSymbol(table, 3, "beta") == &b);
  assert(ctr::LookupExportedSymbol(table, 3, "gamma") == &c);
  assert(ctr::LookupExportedSymbol(table, 3, "delta") == nullptr);
  assert(ctr::LookupExportedSymbol(table, 0, "alpha") == nullptr);
  assert(ctr::LookupExportedSymbol(table, 3, "") == nullptr);
  assert(ctr::LookupExportedSymbol(table, 3, nullptr) == nullptr);

  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.exports = table;
  cfg.export_count = 3;
  cfg.memory_ops = MakeMockOps(&mem);
  ctr::DynamicLibraryLoader loader(cfg);
  char* error = nullptr;
  assert(loader.Resolve(nullptr, "beta", &error) == &b);
  assert(loader.Resolve(nullptr, "printf", &error) ==
         reinterpret_cast<void*>(std::printf));
  assert(loader.Resolve(nullptr, "puts", &error) ==
         reinterpret_cast<void*>(std::puts));
  const CtrExportedSymbol overrides[] = {{"malloc", &a}};
  cfg.exports = overrides;
  cfg.export_count = 1;
  ctr::DynamicLibraryLoader with_override(cfg);
  assert(with_override.Resolve(nullptr, "malloc", &error) == &a);
  cfg.exports = nullptr;
  cfg.export_count = 0;
  ctr::DynamicLibraryLoader without_exports(cfg);
  assert(without_exports.Resolve(nullptr, "malloc", &error) ==
         reinterpret_cast<void*>(std::malloc));
  assert(without_exports.Resolve(nullptr, "calloc", &error) ==
         reinterpret_cast<void*>(std::calloc));
  assert(without_exports.Resolve(nullptr, "realloc", &error) ==
         reinterpret_cast<void*>(std::realloc));
  assert(without_exports.Resolve(nullptr, "free", &error) ==
         reinterpret_cast<void*>(std::free));
  assert(error == nullptr);
  assert(loader.Resolve(nullptr, "missing", &error) == nullptr);
  assert(error != nullptr &&
         std::strstr(error, "undefined symbol: missing") != nullptr);
  std::free(error);
}

void TestSearchPathsAndTraversalRejection() {
  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.app_dir = "sdmc:/3ds";
  cfg.fixture = "my_app";
  cfg.has_romfs = true;
  cfg.memory_ops = MakeMockOps(&mem);
  ctr::DynamicLibraryLoader loader(cfg);

  std::vector<std::string> paths;
  char* error = nullptr;
  assert(loader.BuildSearchPaths("libfoo.so", &paths, &error));
  assert(error == nullptr);
  assert(paths.size() == 5);
  assert(paths[0] == "libfoo.so");
  assert(paths[1] == "sdmc:/3ds/libfoo.so");
  assert(paths[2] == "sdmc:/3ds/lib/libfoo.so");
  assert(paths[3] == "sdmc:/3ds/my_app/lib/libfoo.so");
  assert(paths[4] == "romfs:/lib/libfoo.so");

  // lib/-prefixed relative paths must not double-prefix lib/lib/.
  assert(loader.BuildSearchPaths("lib/libfoo.so", &paths, &error));
  assert(error == nullptr);
  assert(paths.size() == 4);
  assert(paths[0] == "lib/libfoo.so");
  assert(paths[1] == "sdmc:/3ds/lib/libfoo.so");
  assert(paths[2] == "sdmc:/3ds/my_app/lib/libfoo.so");
  assert(paths[3] == "romfs:/lib/libfoo.so");

  // Traversal and colon injection rejected.
  assert(!loader.BuildSearchPaths("../evil.so", &paths, &error));
  assert(error != nullptr);
  std::free(error);
  error = nullptr;
  assert(!loader.BuildSearchPaths("foo:bar.so", &paths, &error));
  assert(error != nullptr);
  std::free(error);
  error = nullptr;

  // Missing library error names all searched paths.
  assert(loader.Open("nonexistent_ctr_test_lib.so", &error) == nullptr);
  assert(error != nullptr);
  assert(std::strstr(error, "romfs:/lib/nonexistent_ctr_test_lib.so") !=
         nullptr);
  assert(std::strstr(error, "sdmc:/3ds/my_app/lib/nonexistent_ctr_test_lib.so") !=
         nullptr);
  std::free(error);
}

void TestNoLumaExecSupport() {
  MockMemoryState mem;
  mem.exec_supported = false;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.memory_ops = MakeMockOps(&mem);
  ctr::DynamicLibraryLoader loader(cfg);

  char* error = nullptr;
  assert(loader.Open("libfoo.so", &error) == nullptr);
  assert(error != nullptr && std::strstr(error, "Luma3DS") != nullptr);
  std::free(error);
}

void TestRealArmSharedObject(const char* good_so_path,
                             const char* tls_so_path) {
  const auto good_bytes = ReadFileBytes(good_so_path);
  const auto tls_bytes = ReadFileBytes(tls_so_path);

  struct ImportMap {
    std::map<std::string, uint32_t> syms;
  } imports;
  imports.syms["__aeabi_idiv"] = 0x00101000u;
  imports.syms["host_log"] = 0x00102000u;
  imports.syms["malloc"] = 0x00103000u;
  imports.syms["free"] = 0x00104000u;
  imports.syms["strlen"] = 0x00105000u;

  auto resolve_import = [](void* ctx, const char* name,
                           uint32_t* out) -> bool {
    auto* m = static_cast<ImportMap*>(ctx);
    auto it = m->syms.find(name);
    if (it == m->syms.end()) return false;
    *out = it->second;
    return true;
  };

  // 1. Valid load, refcount idempotency, symbol lookup, init/fini, RW restore.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    cfg.import_resolver = resolve_import;
    cfg.import_resolver_ctx = &imports;
    ctr::DynamicLibraryLoader loader(cfg);

    char* error = nullptr;
    void* h1 = loader.LoadFromBytes("libsample.so", good_bytes.data(),
                                    good_bytes.size(), &error);
    assert(h1 != nullptr && error == nullptr);
    assert(mem.inits.size() == 1);
    assert(mem.allocations.size() == 1);

    // Second open of same canonical key increments refcount without re-running init.
    void* h2 = loader.LoadFromBytes("libsample.so", good_bytes.data(),
                                    good_bytes.size(), &error);
    assert(h2 == h1 && error == nullptr);
    assert(mem.inits.size() == 1);

    void* add_sym = loader.Resolve(h1, "add", &error);
    assert(add_sym != nullptr && error == nullptr);
    void* missing = loader.Resolve(h1, "does_not_exist", &error);
    assert(missing == nullptr && error != nullptr);
    std::free(error);
    error = nullptr;

    // First unload decrements refcount; module stays alive.
    loader.Unload(h1, &error);
    assert(error == nullptr);
    assert(mem.freed_count == 0);

    // Second unload runs fini, restores RW on every page (checked in MockFree), and frees.
    loader.Unload(h2, &error);
    assert(error == nullptr);
    assert(mem.freed_count == 1);
    assert(mem.allocations.empty());

    // Double close fails cleanly.
    loader.Unload(h2, &error);
    assert(error != nullptr);
    std::free(error);
  }

  // 2. Unresolved import names missing symbol and restores memory cleanly.
  {
    MockMemoryState mem;
    ImportMap empty_imports;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    cfg.import_resolver = resolve_import;
    cfg.import_resolver_ctx = &empty_imports;
    ctr::DynamicLibraryLoader loader(cfg);

    char* error = nullptr;
    void* h = loader.LoadFromBytes("libsample.so", good_bytes.data(),
                                   good_bytes.size(), &error);
    assert(h == nullptr && error != nullptr);
    assert(std::strstr(error, "unresolved imports:") != nullptr);
    assert(std::strstr(error, "host_log") != nullptr);
    std::free(error);
    assert(mem.allocations.empty());
  }

  // 3. TLS .so is rejected naming thread-local storage as unsupported.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    cfg.import_resolver = resolve_import;
    cfg.import_resolver_ctx = &imports;
    ctr::DynamicLibraryLoader loader(cfg);

    char* error = nullptr;
    void* h = loader.LoadFromBytes("libtls.so", tls_bytes.data(),
                                   tls_bytes.size(), &error);
    assert(h == nullptr && error != nullptr);
    assert(std::strstr(error, "thread-local storage") != nullptr);
    std::free(error);
    assert(mem.allocations.empty());
  }

  // 4. Malformed ELF: non-NUL-terminated DT_STRTAB / bad magic / truncated.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);

    const uint8_t bad[64] = {'N', 'O', 'P', 'E'};
    char* error = nullptr;
    assert(loader.LoadFromBytes("bad.so", bad, sizeof(bad), &error) == nullptr);
    assert(error != nullptr);
    std::free(error);
    error = nullptr;

    // Mutate e_flags to clear hard-float bit.
    auto soft_bytes = good_bytes;
    soft_bytes[37] &= ~0x04u;
    assert(loader.LoadFromBytes("soft.so", soft_bytes.data(), soft_bytes.size(),
                                &error) == nullptr);
    assert(error != nullptr && std::strstr(error, "hard-float") != nullptr);
    std::free(error);
    error = nullptr;

    // 5. Reject ELF placing dynamic metadata (DT_SYMTAB/DT_STRTAB/DT_REL) in a
    // writable PT_LOAD segment (prevents relocation self-modification TOCTOU).
    auto writable_meta = good_bytes;
    uint32_t phoff = 0;
    uint16_t phentsize = 0;
    uint16_t phnum = 0;
    std::memcpy(&phoff, writable_meta.data() + 28, sizeof(phoff));
    std::memcpy(&phentsize, writable_meta.data() + 42, sizeof(phentsize));
    std::memcpy(&phnum, writable_meta.data() + 44, sizeof(phnum));
    bool patched_ro_load = false;
    for (uint16_t i = 0; i < phnum; ++i) {
      uint8_t* ph = writable_meta.data() + phoff + i * phentsize;
      uint32_t p_type = 0;
      uint32_t p_flags = 0;
      std::memcpy(&p_type, ph, sizeof(p_type));
      std::memcpy(&p_flags, ph + 24, sizeof(p_flags));
      // First read-only PT_LOAD (non-writable, non-exec or make RO-exec -> RW-only
      // so W+X check doesn't trigger before the dynamic-metadata check).
      if (p_type == 1u && (p_flags & 2u) == 0u) {
        uint32_t rw_flags = 6u;  // PF_R | PF_W (drop PF_X)
        std::memcpy(ph + 24, &rw_flags, sizeof(rw_flags));
        patched_ro_load = true;
        break;
      }
    }
    assert(patched_ro_load);
    assert(loader.LoadFromBytes("writable_meta.so", writable_meta.data(),
                                writable_meta.size(), &error) == nullptr);
    assert(error != nullptr &&
           std::strstr(error, "writable segments") != nullptr);
    std::free(error);
    error = nullptr;

    // 6. Reject ELF with overlapping DT_REL and DT_JMPREL or huge relocation count.
    auto bad_rel = good_bytes;
    uint32_t dyn_off = 0, dyn_sz = 0;
    for (uint16_t i = 0; i < phnum; ++i) {
      uint8_t* ph = bad_rel.data() + phoff + i * phentsize;
      uint32_t p_type = 0;
      std::memcpy(&p_type, ph, sizeof(p_type));
      if (p_type == 2u) {  // PT_DYNAMIC
        std::memcpy(&dyn_off, ph + 4, sizeof(dyn_off));
        std::memcpy(&dyn_sz, ph + 16, sizeof(dyn_sz));
        break;
      }
    }
    assert(dyn_off != 0 && dyn_sz >= 8);
    uint32_t rel_addr = 0, rel_sz = 0;
    for (uint32_t off = 0; off + 8 <= dyn_sz; off += 8) {
      uint32_t tag = 0, val = 0;
      std::memcpy(&tag, bad_rel.data() + dyn_off + off, sizeof(tag));
      std::memcpy(&val, bad_rel.data() + dyn_off + off + 4, sizeof(val));
      if (tag == 17u) rel_addr = val;  // DT_REL
      if (tag == 18u) rel_sz = val;    // DT_RELSZ
    }
    if (rel_addr != 0 && rel_sz != 0) {
      bool mutated = false;
      for (uint32_t off = 0; off + 8 <= dyn_sz; off += 8) {
        uint32_t tag = 0;
        std::memcpy(&tag, bad_rel.data() + dyn_off + off, sizeof(tag));
        if (tag == 23u) {  // DT_JMPREL -> point at DT_REL
          std::memcpy(bad_rel.data() + dyn_off + off + 4, &rel_addr, 4);
          mutated = true;
        }
        if (tag == 2u && mutated) {  // DT_PLTRELSZ -> non-zero
          uint32_t eight = 8u;
          std::memcpy(bad_rel.data() + dyn_off + off + 4, &eight, 4);
        }
      }
      if (mutated) {
        assert(loader.LoadFromBytes("overlap_rel.so", bad_rel.data(),
                                    bad_rel.size(), &error) == nullptr);
        assert(error != nullptr &&
               std::strstr(error, "overlap") != nullptr);
        std::free(error);
        error = nullptr;
      }
    }
    // Over-limit DT_RELSZ rejected before reserve().
    auto huge_rel = good_bytes;
    for (uint32_t off = 0; off + 8 <= dyn_sz; off += 8) {
      uint32_t tag = 0;
      std::memcpy(&tag, huge_rel.data() + dyn_off + off, sizeof(tag));
      if (tag == 18u) {  // DT_RELSZ = 65537 * 8
        uint32_t huge = 65537u * 8u;
        std::memcpy(huge_rel.data() + dyn_off + off + 4, &huge, 4);
        break;
      }
    }
    assert(loader.LoadFromBytes("huge_rel.so", huge_rel.data(),
                                huge_rel.size(), &error) == nullptr);
    assert(error != nullptr);
    std::free(error);
  }
}

}  // namespace

int main(int argc, char** argv) {
  TestExportTableBinarySearch();
  TestSearchPathsAndTraversalRejection();
  TestNoLumaExecSupport();
  if (argc >= 3) {
    TestRealArmSharedObject(argv[1], argv[2]);
  }
  std::printf("CTR dynamic library loader host tests passed\n");
  return 0;
}
