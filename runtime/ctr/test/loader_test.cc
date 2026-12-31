#include "loader.h"

#include <atomic>
#include <cassert>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

struct MockMemoryState {
  std::mutex mu;
  bool exec_supported = true;
  bool fail_protect = false;
  bool fail_restore_rw = false;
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
  std::function<void(uint32_t)> on_init;
  std::function<void(uint32_t)> on_fini;
  int freed_count = 0;
};

bool MockHasExec(void* ctx) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  std::lock_guard<std::mutex> lock(st->mu);
  return st->exec_supported;
}

void* MockAlloc(void* ctx, size_t alignment, size_t size) {
  assert(alignment == ctr::DynamicLibraryLoader::kPageSize);
  assert(size > 0 && (size % alignment) == 0);
  auto* st = static_cast<MockMemoryState*>(ctx);
  void* ptr = std::malloc(size);
  assert(ptr != nullptr);
  MockMemoryState::Allocation alloc;
  alloc.size = size;
  alloc.pages.assign(size / alignment, {true, false});
  std::lock_guard<std::mutex> lock(st->mu);
  alloc.base = st->next_base;
  st->next_base += static_cast<uint32_t>(size + 0x10000u);
  st->allocations[ptr] = std::move(alloc);
  return ptr;
}

void MockFree(void* ctx, void* ptr, size_t size) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  {
    std::lock_guard<std::mutex> lock(st->mu);
    auto it = st->allocations.find(ptr);
    assert(it != st->allocations.end());
    assert(it->second.size == size);
    // Every page MUST be restored to writable/non-executable before free().
    for (const auto& [w, x] : it->second.pages) {
      assert(w && !x);
    }
    st->allocations.erase(it);
    st->freed_count++;
  }
  std::free(ptr);
}

bool MockProtect(void* ctx,
                 void* address,
                 size_t size,
                 bool writable,
                 bool executable,
                 char** error) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  std::lock_guard<std::mutex> lock(st->mu);
  if (st->fail_protect && !(writable && !executable)) {
    if (error != nullptr) *error = strdup("MockProtect: injected failure");
    return false;
  }
  if (st->fail_restore_rw && writable && !executable) {
    if (error != nullptr) *error = strdup("MockProtect: injected RW failure");
    return false;
  }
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
  auto* st = static_cast<MockMemoryState*>(ctx);
  std::function<void(uint32_t)> cb;
  {
    std::lock_guard<std::mutex> lock(st->mu);
    st->inits.push_back(addr);
    cb = st->on_init;
  }
  if (cb) cb(addr);
}

void MockRunFini(void* ctx, uint32_t addr) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  std::function<void(uint32_t)> cb;
  {
    std::lock_guard<std::mutex> lock(st->mu);
    st->finis.push_back(addr);
    cb = st->on_fini;
  }
  if (cb) cb(addr);
}

uint32_t MockVirtualBase(void* ctx, void* ptr) {
  auto* st = static_cast<MockMemoryState*>(ctx);
  std::lock_guard<std::mutex> lock(st->mu);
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

void PutU16(std::vector<uint8_t>* buf, size_t off, uint16_t val) {
  std::memcpy(buf->data() + off, &val, sizeof(val));
}

void PutU32(std::vector<uint8_t>* buf, size_t off, uint32_t val) {
  std::memcpy(buf->data() + off, &val, sizeof(val));
}

uint32_t GetU32(const void* ptr, size_t off) {
  uint32_t val = 0;
  std::memcpy(&val, static_cast<const uint8_t*>(ptr) + off, sizeof(val));
  return val;
}

bool ImageContainsU32(const MockMemoryState& mem, uint32_t needle) {
  for (const auto& [ptr, alloc] : mem.allocations) {
    for (size_t off = 0; off + 4 <= alloc.size; off += 4) {
      if (GetU32(ptr, off) == needle) return true;
    }
  }
  return false;
}

struct SynthSym {
  std::string name;
  uint32_t value = 0;
  uint8_t bind = 1;  // STB_GLOBAL
  uint8_t type = 2;  // STT_FUNC
  uint8_t vis = 0;   // STV_DEFAULT
  uint16_t shndx = 1;
};

struct SynthRel {
  uint32_t offset = 0;
  uint32_t sym = 0;
  uint32_t type = 0;
};

struct SynthElfOptions {
  bool use_gnu_hash = false;
  std::vector<uint32_t> gnu_hash_raw;  // Overrides auto-generated DT_GNU_HASH.
  std::vector<SynthSym> syms;          // Index 0 (STN_UNDEF) added automatically.
  std::vector<SynthRel> rels;
  std::vector<SynthRel> jmprels;
  std::vector<uint32_t> init_array;
  std::vector<uint32_t> fini_array;
  std::vector<std::pair<uint32_t, uint32_t>> rw_initial_words;  // (rw_off, val)
  std::vector<std::pair<uint32_t, uint32_t>> extra_dyn;
  std::vector<std::string> needed;
  bool needed_before_strtab = false;
  uint32_t rx_flags = 5u;  // PF_R | PF_X
  uint32_t rw_flags = 6u;  // PF_R | PF_W
  uint32_t rw_vaddr = 0x1000u;
  uint32_t rw_memsz = 0x1000u;
};

// Layout:
//   File 0x0000..0x0fff: ELF header + 3 program headers (RX, RW, PT_DYNAMIC)
//   File 0x1000..0x1fff -> vaddr 0x0000: RX segment (hash, symtab, strtab, rel,
//                                        jmprel, dynamic)
//   File 0x2000..0x2fff -> vaddr 0x1000 (default): RW segment (data slots,
//                                        init_array at +0x100, fini_array at +0x200)
std::vector<uint8_t> BuildSynthElf(const SynthElfOptions& opts) {
  std::vector<uint8_t> buf(0x3000u, 0u);
  const size_t rx_file = 0x1000u;
  const size_t rw_file = 0x2000u;

  // String table.
  std::string strtab(1, '\0');
  std::vector<uint32_t> sym_name_offs = {0u};
  for (const auto& s : opts.syms) {
    sym_name_offs.push_back(static_cast<uint32_t>(strtab.size()));
    strtab += s.name;
    strtab.push_back('\0');
  }
  std::vector<uint32_t> needed_name_offs;
  for (const auto& n : opts.needed) {
    needed_name_offs.push_back(static_cast<uint32_t>(strtab.size()));
    strtab += n;
    strtab.push_back('\0');
  }
  const uint32_t nsyms = static_cast<uint32_t>(opts.syms.size()) + 1u;

  size_t cursor = 0x0000u;  // vaddr within RX segment.
  auto align4 = [&]() { cursor = (cursor + 3u) & ~size_t{3u}; };

  // Hash table.
  const uint32_t hash_vaddr = static_cast<uint32_t>(cursor);
  uint32_t hash_tag = 4u;  // DT_HASH
  if (opts.use_gnu_hash) {
    hash_tag = 0x6ffffef5u;  // DT_GNU_HASH
    if (!opts.gnu_hash_raw.empty()) {
      for (uint32_t w : opts.gnu_hash_raw) {
        PutU32(&buf, rx_file + cursor, w);
        cursor += 4u;
      }
    } else {
      // Valid DT_GNU_HASH covering all [1..nsyms-1] symbols.
      const uint32_t nbuckets = 1u;
      const uint32_t symoffset = 1u;
      const uint32_t bloom_size = 1u;
      PutU32(&buf, rx_file + cursor, nbuckets);
      PutU32(&buf, rx_file + cursor + 4u, symoffset);
      PutU32(&buf, rx_file + cursor + 8u, bloom_size);
      PutU32(&buf, rx_file + cursor + 12u, 0u);  // bloom_shift
      cursor += 16u;
      PutU32(&buf, rx_file + cursor, 0xffffffffu);  // bloom[0]
      cursor += 4u;
      PutU32(&buf, rx_file + cursor, nsyms > symoffset ? symoffset : 0u);
      cursor += 4u;
      for (uint32_t i = symoffset; i < nsyms; ++i) {
        const uint32_t chain = (i + 1u == nsyms) ? 1u : 0u;
        PutU32(&buf, rx_file + cursor, chain);
        cursor += 4u;
      }
    }
  } else {
    PutU32(&buf, rx_file + cursor, 1u);     // nbucket
    PutU32(&buf, rx_file + cursor + 4u, nsyms);  // nchain
    cursor += 8u + 4u * (1u + nsyms);
  }
  align4();

  // Symtab.
  const uint32_t symtab_vaddr = static_cast<uint32_t>(cursor);
  cursor += 16u;  // STN_UNDEF
  for (size_t i = 0; i < opts.syms.size(); ++i) {
    const auto& s = opts.syms[i];
    const size_t off = rx_file + cursor;
    PutU32(&buf, off, sym_name_offs[i + 1]);
    PutU32(&buf, off + 4u, s.value);
    PutU32(&buf, off + 8u, 4u);
    buf[off + 12u] = static_cast<uint8_t>((s.bind << 4u) | (s.type & 0xfu));
    buf[off + 13u] = s.vis;
    PutU16(&buf, off + 14u, s.shndx);
    cursor += 16u;
  }

  // Strtab.
  const uint32_t strtab_vaddr = static_cast<uint32_t>(cursor);
  std::memcpy(buf.data() + rx_file + cursor, strtab.data(), strtab.size());
  cursor += strtab.size();
  align4();

  // DT_REL.
  const uint32_t rel_vaddr = static_cast<uint32_t>(cursor);
  for (const auto& r : opts.rels) {
    PutU32(&buf, rx_file + cursor, r.offset);
    PutU32(&buf, rx_file + cursor + 4u, (r.sym << 8u) | (r.type & 0xffu));
    cursor += 8u;
  }
  const uint32_t relsz = static_cast<uint32_t>(opts.rels.size() * 8u);

  // DT_JMPREL.
  const uint32_t jmprel_vaddr = static_cast<uint32_t>(cursor);
  for (const auto& r : opts.jmprels) {
    PutU32(&buf, rx_file + cursor, r.offset);
    PutU32(&buf, rx_file + cursor + 4u, (r.sym << 8u) | (r.type & 0xffu));
    cursor += 8u;
  }
  const uint32_t pltrelsz = static_cast<uint32_t>(opts.jmprels.size() * 8u);

  // RW contents.
  for (const auto& [off, val] : opts.rw_initial_words) {
    PutU32(&buf, rw_file + off, val);
  }
  const uint32_t init_array_vaddr = opts.rw_vaddr + 0x100u;
  for (size_t i = 0; i < opts.init_array.size(); ++i) {
    PutU32(&buf, rw_file + 0x100u + i * 4u, opts.init_array[i]);
  }
  const uint32_t fini_array_vaddr = opts.rw_vaddr + 0x200u;
  for (size_t i = 0; i < opts.fini_array.size(); ++i) {
    PutU32(&buf, rw_file + 0x200u + i * 4u, opts.fini_array[i]);
  }

  // PT_DYNAMIC inside RX segment.
  const uint32_t dyn_vaddr = static_cast<uint32_t>(cursor);
  std::vector<std::pair<uint32_t, uint32_t>> dyn;
  if (opts.needed_before_strtab) {
    for (uint32_t off : needed_name_offs) {
      dyn.push_back({1u, off});  // DT_NEEDED before DT_STRTAB
    }
  }
  dyn.push_back({hash_tag, hash_vaddr});
  dyn.push_back({5u, strtab_vaddr});  // DT_STRTAB
  dyn.push_back({10u, static_cast<uint32_t>(strtab.size())});  // DT_STRSZ
  dyn.push_back({6u, symtab_vaddr});  // DT_SYMTAB
  dyn.push_back({11u, 16u});          // DT_SYMENT
  if (!opts.needed_before_strtab) {
    for (uint32_t off : needed_name_offs) {
      dyn.push_back({1u, off});  // DT_NEEDED
    }
  }
  if (relsz > 0u) {
    dyn.push_back({17u, rel_vaddr});  // DT_REL
    dyn.push_back({18u, relsz});      // DT_RELSZ
    dyn.push_back({19u, 8u});         // DT_RELENT
  }
  if (pltrelsz > 0u) {
    dyn.push_back({23u, jmprel_vaddr});  // DT_JMPREL
    dyn.push_back({2u, pltrelsz});       // DT_PLTRELSZ
    dyn.push_back({20u, 17u});           // DT_PLTREL = DT_REL
  }
  if (!opts.init_array.empty()) {
    dyn.push_back({25u, init_array_vaddr});  // DT_INIT_ARRAY
    dyn.push_back({27u, static_cast<uint32_t>(opts.init_array.size() * 4u)});
  }
  if (!opts.fini_array.empty()) {
    dyn.push_back({26u, fini_array_vaddr});  // DT_FINI_ARRAY
    dyn.push_back({28u, static_cast<uint32_t>(opts.fini_array.size() * 4u)});
  }
  for (const auto& entry : opts.extra_dyn) {
    dyn.push_back(entry);
  }
  dyn.push_back({0u, 0u});  // DT_NULL
  for (const auto& [tag, val] : dyn) {
    PutU32(&buf, rx_file + cursor, tag);
    PutU32(&buf, rx_file + cursor + 4u, val);
    cursor += 8u;
  }
  assert(cursor <= 0x1000u);
  const uint32_t dyn_sz = static_cast<uint32_t>(dyn.size() * 8u);

  // ELF32 header.
  std::memcpy(buf.data(), "\x7f" "ELF", 4);
  buf[4] = 1u;  // ELFCLASS32
  buf[5] = 1u;  // ELFDATA2LSB
  buf[6] = 1u;  // EV_CURRENT
  PutU16(&buf, 16u, 3u);       // ET_DYN
  PutU16(&buf, 18u, 40u);      // EM_ARM
  PutU32(&buf, 20u, 1u);       // EV_CURRENT
  PutU32(&buf, 28u, 52u);      // e_phoff
  PutU32(&buf, 36u, 0x400u);   // EF_ARM_ABI_FLOAT_HARD
  PutU16(&buf, 40u, 52u);      // e_ehsize
  PutU16(&buf, 42u, 32u);      // e_phentsize
  PutU16(&buf, 44u, 3u);       // e_phnum

  auto write_ph = [&](size_t idx, uint32_t type, uint32_t off, uint32_t vaddr,
                      uint32_t filesz, uint32_t memsz, uint32_t flags,
                      uint32_t align) {
    const size_t p = 52u + idx * 32u;
    PutU32(&buf, p, type);
    PutU32(&buf, p + 4u, off);
    PutU32(&buf, p + 8u, vaddr);
    PutU32(&buf, p + 12u, vaddr);
    PutU32(&buf, p + 16u, filesz);
    PutU32(&buf, p + 20u, memsz);
    PutU32(&buf, p + 24u, flags);
    PutU32(&buf, p + 28u, align);
  };
  write_ph(0, 1u, rx_file, 0x0000u, 0x1000u, 0x1000u, opts.rx_flags, 0x1000u);
  write_ph(1, 1u, rw_file, opts.rw_vaddr, 0x1000u, opts.rw_memsz, opts.rw_flags,
           0x1000u);
  write_ph(2, 2u, rx_file + dyn_vaddr, dyn_vaddr, dyn_sz, dyn_sz, 4u, 4u);
  return buf;
}

void ExpectLoadRejected(const std::string& name,
                        const std::vector<uint8_t>& elf,
                        const char* expected_substring,
                        ctr::SymbolLookupFn resolver = nullptr,
                        void* resolver_ctx = nullptr) {
  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.memory_ops = MakeMockOps(&mem);
  cfg.import_resolver = resolver;
  cfg.import_resolver_ctx = resolver_ctx;
  ctr::DynamicLibraryLoader loader(cfg);
  char* error = nullptr;
  void* h = loader.LoadFromBytes(name, elf.data(), elf.size(), &error);
  assert(h == nullptr && error != nullptr);
  assert(std::strstr(error, expected_substring) != nullptr);
  std::free(error);
  assert(mem.allocations.empty());
}

void TestSyntheticRelocationsAndSymbols() {
  struct ResolverState {
    std::map<std::string, uint32_t> syms;
  } res;
  res.syms["ext_glob"] = 0x00222220u;
  res.syms["ext_jump"] = 0x00333330u;
  res.syms["ext_abs"] = 0x00444440u;
  auto lookup = [](void* ctx, const char* name, uint32_t* out) -> bool {
    auto* r = static_cast<ResolverState*>(ctx);
    auto it = r->syms.find(name);
    if (it == r->syms.end()) return false;
    *out = it->second;
    return true;
  };

  SynthElfOptions opts;
  opts.syms = {
      {"ext_glob", 0u, 1, 2, 0, 0u},        // 1: undefined global
      {"ext_jump", 0u, 1, 2, 0, 0u},        // 2: undefined global
      {"ext_abs", 0u, 1, 2, 0, 0u},         // 3: undefined global
      {"weak_missing", 0u, 2, 2, 0, 0u},    // 4: undefined weak -> 0
      {"abs_sym", 0x12345678u, 1, 1, 0, 0xfff1u},  // 5: SHN_ABS
      {"weak_def", 0x0040u, 2, 2, 0, 1u},   // 6: defined weak
      {"prio_sym", 0x0080u, 2, 2, 0, 1u},   // 7: weak shadowed by global
      {"prio_sym", 0x00c0u, 1, 2, 0, 1u},   // 8: global winner
  };
  opts.rw_initial_words = {
      {0x00u, 0x0050u},  // R_ARM_RELATIVE addend
      {0x0cu, 0x0010u},  // R_ARM_ABS32 addend
  };
  opts.rels = {
      {0x1000u, 0u, 23u},  // R_ARM_RELATIVE -> base + 0x50
      {0x1004u, 1u, 21u},  // R_ARM_GLOB_DAT -> 0x00222220
      {0x100cu, 3u, 2u},   // R_ARM_ABS32 -> 0x00444440 + 0x10
      {0x1010u, 4u, 21u},  // R_ARM_GLOB_DAT weak undef -> 0
      {0x1014u, 5u, 21u},  // R_ARM_GLOB_DAT SHN_ABS -> 0x12345678 (no bias)
  };
  opts.jmprels = {
      {0x1008u, 2u, 22u},  // R_ARM_JUMP_SLOT -> 0x00333330
  };

  const auto elf = BuildSynthElf(opts);
  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.memory_ops = MakeMockOps(&mem);
  cfg.import_resolver = lookup;
  cfg.import_resolver_ctx = &res;
  ctr::DynamicLibraryLoader loader(cfg);
  char* error = nullptr;
  void* h = loader.LoadFromBytes("reloc.so", elf.data(), elf.size(), &error);
  assert(h != nullptr && error == nullptr);
  assert(mem.allocations.size() == 1);
  const auto& [ptr, alloc] = *mem.allocations.begin();
  const size_t rw_off = 0x1000u;
  assert(GetU32(ptr, rw_off + 0x00u) == alloc.base + 0x50u);
  assert(GetU32(ptr, rw_off + 0x04u) == 0x00222220u);
  assert(GetU32(ptr, rw_off + 0x08u) == 0x00333330u);
  assert(GetU32(ptr, rw_off + 0x0cu) == 0x00444450u);
  assert(GetU32(ptr, rw_off + 0x10u) == 0u);
  assert(GetU32(ptr, rw_off + 0x14u) == 0x12345678u);

  // Weak definition resolves when no global exists; global wins otherwise.
  assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "weak_def", &error)) ==
         alloc.base + 0x0040u);
  assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "prio_sym", &error)) ==
         alloc.base + 0x00c0u);
  assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "abs_sym", &error)) ==
         0x12345678u);
  assert(error == nullptr);

  // SHN_COMMON symbol is rejected.
  SynthElfOptions common_opts;
  common_opts.syms = {{"common_sym", 4u, 1, 1, 0, 0xfff2u}};
  common_opts.rels = {{0x1000u, 1u, 21u}};
  ExpectLoadRejected("common.so", BuildSynthElf(common_opts), "SHN_COMMON");
}

void TestSyntheticGnuHashAndRejections() {
  // Valid DT_GNU_HASH with non-empty chains.
  {
    SynthElfOptions opts;
    opts.use_gnu_hash = true;
    opts.syms = {{"gnu_sym", 0x0020u, 1, 2, 0, 1u}};
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const auto elf = BuildSynthElf(opts);
    void* h = loader.LoadFromBytes("gnu.so", elf.data(), elf.size(), &error);
    assert(h != nullptr && error == nullptr);
    assert(loader.Resolve(h, "gnu_sym", &error) != nullptr);
    assert(error == nullptr);
  }
  // Valid DT_GNU_HASH where max_sym < symoffset.
  {
    SynthElfOptions opts;
    opts.use_gnu_hash = true;
    opts.gnu_hash_raw = {1u, 2u, 1u, 0u, 0u, 0u};
    opts.syms = {{"gnu_local", 0x0020u, 1, 2, 0, 1u}};
    const auto elf = BuildSynthElf(opts);
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    void* h = loader.LoadFromBytes("gnu_empty.so", elf.data(), elf.size(),
                                   &error);
    assert(h != nullptr && error == nullptr);
  }
  // Malformed DT_GNU_HASH cases.
  for (const auto& bad : std::vector<std::vector<uint32_t>>{
           {0u, 1u, 1u, 0u, 0u, 0u},        // zero nbuckets
           {1u, 1u, 0u, 0u, 0u, 0u},        // zero bloom_size
           {1u, 1u, 1u, 0u, 0u, 0x4000u},   // bucket far out of bounds
       }) {
    SynthElfOptions opts;
    opts.use_gnu_hash = true;
    opts.gnu_hash_raw = bad;
    ExpectLoadRejected("bad_gnu.so", BuildSynthElf(opts), "DT_GNU_HASH");
  }

  // W+X segment rejection.
  {
    SynthElfOptions opts;
    opts.rx_flags = 7u;  // PF_R | PF_W | PF_X
    ExpectLoadRejected("wx.so", BuildSynthElf(opts),
                       "writable and executable");
  }
  // Overlapping 4 KiB page rejection.
  {
    SynthElfOptions opts;
    opts.rw_vaddr = 0x0800u;  // shares page 0x0000..0x1000 with RX segment
    ExpectLoadRejected("overlap_page.so", BuildSynthElf(opts),
                       "share a 4 KiB page");
  }
  // Unsupported dynamic tags.
  for (const auto& [tag, expected] :
       std::vector<std::pair<uint32_t, const char*>>{
           {12u, "DT_INIT"},
           {13u, "DT_FINI"},
           {7u, "DT_RELA"},
           {22u, "text relocations"},
       }) {
    SynthElfOptions opts;
    opts.extra_dyn = {{tag, 0x100u}};
    ExpectLoadRejected("bad_dyn.so", BuildSynthElf(opts), expected);
  }
  {
    SynthElfOptions opts;
    opts.extra_dyn = {{30u, 0x4u}};  // DT_FLAGS = DF_TEXTREL
    ExpectLoadRejected("df_textrel.so", BuildSynthElf(opts), "DF_TEXTREL");
  }
  // R_ARM_TLS_* relocation rejections.
  for (uint32_t tls_type : {13u, 17u, 18u, 19u}) {
    SynthElfOptions opts;
    opts.syms = {{"tvar", 0u, 1, 6, 0, 0u}};
    opts.rels = {{0x1000u, 1u, tls_type}};
    ExpectLoadRejected("tls_rel.so", BuildSynthElf(opts),
                       "thread-local storage relocation");
  }
  // .init_array / .fini_array bounds checks (relative to loaded base).
  {
    SynthElfOptions bad_init;
    bad_init.init_array = {0x08001000u};  // RW page, not RX (Mock alloc starts at 0x08000000)
    ExpectLoadRejected("bad_init.so", BuildSynthElf(bad_init),
                       ".init_array entry");

    SynthElfOptions bad_init_align;
    bad_init_align.init_array = {0x08000002u};  // misaligned in RX
    ExpectLoadRejected("bad_init_align.so", BuildSynthElf(bad_init_align),
                       ".init_array entry");

    SynthElfOptions bad_fini;
    bad_fini.fini_array = {0x08001000u};  // RW page, not RX
    ExpectLoadRejected("bad_fini.so", BuildSynthElf(bad_fini),
                       ".fini_array entry");
  }
}

void TestProtectFailuresAndLifoUnload() {
  // protect() failure during load cleans up cleanly with zero leaks.
  {
    MockMemoryState mem;
    mem.fail_protect = true;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    const auto elf = BuildSynthElf(SynthElfOptions{});
    char* error = nullptr;
    assert(loader.LoadFromBytes("prot_fail.so", elf.data(), elf.size(),
                                &error) == nullptr);
    assert(error != nullptr &&
           std::strstr(error, "injected failure") != nullptr);
    std::free(error);
    assert(mem.allocations.empty());
  }

  // DestroyModule refuses free_aligned when RW restore fails.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    {
      ctr::DynamicLibraryLoader loader(cfg);
      const auto elf = BuildSynthElf(SynthElfOptions{});
      char* error = nullptr;
      void* h = loader.LoadFromBytes("rw_fail.so", elf.data(), elf.size(),
                                     &error);
      assert(h != nullptr && error == nullptr);
      mem.fail_restore_rw = true;
      loader.Unload(h, &error);
      assert(error == nullptr);
      assert(mem.freed_count == 0);
      assert(mem.allocations.size() == 1);
    }
    // Manually free leaked mock buffer after verifying loader refused to free.
    for (auto& [ptr, _] : mem.allocations) std::free(ptr);
    mem.allocations.clear();
  }

  // LIFO UnloadAll .fini_array ordering across 2 loaded modules.
  {
    MockMemoryState mem;
    // First module gets base 0x08000000 (span 0x2000, stride +0x10000 -> next 0x08012000).
    SynthElfOptions mod1_opts;
    mod1_opts.init_array = {0x08000100u, 0x08000104u};
    mod1_opts.fini_array = {0x08000200u, 0x08000204u};
    SynthElfOptions mod2_opts;
    mod2_opts.init_array = {0x08012100u};
    mod2_opts.fini_array = {0x08012200u, 0x08012204u};

    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const auto elf1 = BuildSynthElf(mod1_opts);
    const auto elf2 = BuildSynthElf(mod2_opts);
    assert(loader.LoadFromBytes("mod1.so", elf1.data(), elf1.size(), &error) !=
           nullptr);
    assert(loader.LoadFromBytes("mod2.so", elf2.data(), elf2.size(), &error) !=
           nullptr);
    assert(error == nullptr);
    assert((mem.inits == std::vector<uint32_t>{0x08000100u, 0x08000104u,
                                               0x08012100u}));
    loader.UnloadAll();
    assert((mem.finis == std::vector<uint32_t>{0x08012204u, 0x08012200u,
                                               0x08000204u, 0x08000200u}));
    assert(mem.allocations.empty());
  }
}

void TestOpenFileTypes() {
  namespace fs = std::filesystem;
  const fs::path base = fs::temp_directory_path();
  std::string tmpl = (base / "ctr_loader_open_test_XXXXXX").string();
  char* created = ::mkdtemp(tmpl.data());
  assert(created != nullptr);
  const fs::path dir(created);
  struct TempDirGuard {
    fs::path path;
    ~TempDirGuard() {
      std::error_code rm_ec;
      fs::remove_all(path, rm_ec);
    }
  } guard{dir};
  std::error_code ec;

  const fs::path valid_path = dir / "valid.so";
  const auto elf = BuildSynthElf(SynthElfOptions{});
  {
    std::ofstream out(valid_path, std::ios::binary);
    out.write(reinterpret_cast<const char*>(elf.data()),
              static_cast<std::streamsize>(elf.size()));
    assert(out.good());
  }
  const fs::path subdir = dir / "adir";
  assert(fs::create_directory(subdir, ec));

  const fs::path dangling_link = dir / "dangling.so";
  fs::create_symlink(dir / "does_not_exist.so", dangling_link, ec);
  const fs::path dir_link = dir / "dir_link.so";
  fs::create_symlink(subdir, dir_link, ec);

  const fs::path huge_path = dir / "huge.so";
  {
    FILE* f = std::fopen(huge_path.c_str(), "wb");
    assert(f != nullptr);
    const int fd = fileno(f);
    assert(ftruncate(fd, static_cast<off_t>(
                             ctr::DynamicLibraryLoader::kMaxSharedObjectBytes +
                             1)) == 0);
    std::fclose(f);
  }

  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.memory_ops = MakeMockOps(&mem);
  ctr::DynamicLibraryLoader loader(cfg);
  char* error = nullptr;

  // Regular valid file loads successfully.
  const std::string abs_valid = valid_path.string();
  void* h = loader.Open(abs_valid.c_str(), &error);
  assert(h != nullptr && error == nullptr);
  loader.Unload(h, &error);
  assert(error == nullptr);

  // Missing file fails with searched paths.
  const std::string abs_missing = (dir / "missing.so").string();
  assert(loader.Open(abs_missing.c_str(), &error) == nullptr);
  assert(error != nullptr && std::strstr(error, "not found") != nullptr);
  std::free(error);
  error = nullptr;

  // Directory (non-regular) rejected.
  const std::string abs_dir = subdir.string();
  assert(loader.Open(abs_dir.c_str(), &error) == nullptr);
  assert(error != nullptr &&
         std::strstr(error, "not a regular file") != nullptr);
  std::free(error);
  error = nullptr;

  // Dangling symlink and symlink to directory rejected.
  const std::string abs_dangling = dangling_link.string();
  assert(loader.Open(abs_dangling.c_str(), &error) == nullptr);
  assert(error != nullptr);
  std::free(error);
  error = nullptr;
  const std::string abs_dir_link = dir_link.string();
  assert(loader.Open(abs_dir_link.c_str(), &error) == nullptr);
  assert(error != nullptr &&
         std::strstr(error, "not a regular file") != nullptr);
  std::free(error);
  error = nullptr;

  // Oversized file rejected before reading into memory.
  const std::string abs_huge = huge_path.string();
  assert(loader.Open(abs_huge.c_str(), &error) == nullptr);
  assert(error != nullptr && std::strstr(error, "out of allowed bounds") != nullptr);
  std::free(error);
}

void TestRealArmSharedObject(const char* good_so_path,
                             const char* tls_so_path,
                             const char* gnu_so_path) {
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
    assert(ImageContainsU32(mem, 0x00102000u));  // host_log relocated slot
    assert(ImageContainsU32(mem, 0x00101000u));  // __aeabi_idiv relocated slot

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
    assert(mem.finis.size() == 1);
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

  // 7. Real devkitARM --hash-style=gnu shared object loads and resolves.
  if (gnu_so_path != nullptr) {
    const auto gnu_bytes = ReadFileBytes(gnu_so_path);
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);

    char* error = nullptr;
    void* h = loader.LoadFromBytes("libgnu.so", gnu_bytes.data(),
                                   gnu_bytes.size(), &error);
    assert(h != nullptr && error == nullptr);
    assert(loader.Resolve(h, "gnu_add", &error) != nullptr);
    assert(error == nullptr);
    loader.Unload(h, &error);
    assert(error == nullptr);
    assert(mem.allocations.empty());
  }
}

void WriteBytesFile(const std::filesystem::path& path,
                    const std::vector<uint8_t>& bytes) {
  std::ofstream out(path, std::ios::binary);
  assert(out.good());
  out.write(reinterpret_cast<const char*>(bytes.data()),
            static_cast<std::streamsize>(bytes.size()));
  assert(out.good());
}

struct ScopedTempDir {
  std::filesystem::path path;
  explicit ScopedTempDir(const char* prefix) {
    std::string tmpl =
        (std::filesystem::temp_directory_path() / prefix).string();
    char* created = ::mkdtemp(tmpl.data());
    assert(created != nullptr);
    path = created;
  }
  ~ScopedTempDir() {
    std::error_code rm_ec;
    std::filesystem::remove_all(path, rm_ec);
  }
};

void TestNeededDiamondAndTierPrecedence() {
  ScopedTempDir tmp("ctr_loader_diamond_XXXXXX");
  // Allocation order is top-down (A -> B -> D, then C); init order is D, B, C, A.
  const uint32_t kBaseA = 0x08000000u;
  const uint32_t kBaseB = 0x08012000u;
  const uint32_t kBaseD = 0x08024000u;
  const uint32_t kBaseC = 0x08036000u;

  SynthElfOptions d_opts;
  d_opts.syms = {
      {"sym_d", 0x0040u, 1, 2, 0, 1u},
      {"tier_bw_dg", 0x0050u, 1, 2, 0, 1u},
  };
  d_opts.init_array = {kBaseD + 0x100u};
  d_opts.fini_array = {kBaseD + 0x200u};

  SynthElfOptions b_opts;
  b_opts.needed = {"libd.so"};
  b_opts.syms = {
      {"sym_b", 0x0040u, 1, 2, 0, 1u},
      {"tier_bw_cg", 0x0060u, 2, 2, 0, 1u},  // weak in tier 1
      {"tier_bw_dg", 0x0070u, 2, 2, 0, 1u},  // weak in tier 1 (beats D global)
  };
  b_opts.init_array = {kBaseB + 0x100u};
  b_opts.fini_array = {kBaseB + 0x200u};

  SynthElfOptions c_opts;
  c_opts.needed = {"libd.so"};
  c_opts.syms = {
      {"sym_c", 0x0040u, 1, 2, 0, 1u},
      {"tier_bw_cg", 0x0080u, 1, 2, 0, 1u},  // global in tier 1 (beats B weak)
  };
  c_opts.init_array = {kBaseC + 0x100u};
  c_opts.fini_array = {kBaseC + 0x200u};

  SynthElfOptions a_opts;
  a_opts.needed = {"libb.so", "libc_dep.so"};
  a_opts.needed_before_strtab = true;  // Exercises arbitrary PT_DYNAMIC order.
  a_opts.syms = {
      {"sym_a", 0x0040u, 1, 2, 0, 1u},
      {"sym_b", 0u, 1, 2, 0, 0u},       // 2
      {"sym_c", 0u, 1, 2, 0, 0u},       // 3
      {"sym_d", 0u, 1, 2, 0, 0u},       // 4
      {"tier_bw_cg", 0u, 1, 2, 0, 0u},  // 5
      {"tier_bw_dg", 0u, 1, 2, 0, 0u},  // 6
  };
  a_opts.rels = {
      {0x1000u, 2u, 21u},  // sym_b
      {0x1004u, 3u, 21u},  // sym_c
      {0x1008u, 4u, 21u},  // sym_d
      {0x100cu, 5u, 21u},  // tier_bw_cg -> C global
      {0x1010u, 6u, 21u},  // tier_bw_dg -> B weak
  };
  a_opts.init_array = {kBaseA + 0x100u};
  a_opts.fini_array = {kBaseA + 0x200u};

  WriteBytesFile(tmp.path / "libd.so", BuildSynthElf(d_opts));
  WriteBytesFile(tmp.path / "libb.so", BuildSynthElf(b_opts));
  WriteBytesFile(tmp.path / "libc_dep.so", BuildSynthElf(c_opts));
  WriteBytesFile(tmp.path / "liba.so", BuildSynthElf(a_opts));

  // Unload(A) tears down A, C, B, D.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string a_path = (tmp.path / "liba.so").string();
    void* h = loader.Open(a_path.c_str(), &error);
    assert(h != nullptr && error == nullptr);
    assert(mem.allocations.size() == 4);
    assert((mem.inits == std::vector<uint32_t>{
                             kBaseD + 0x100u, kBaseB + 0x100u,
                             kBaseC + 0x100u, kBaseA + 0x100u}));

    // Verify A's relocated RW slots resolved from B, C, D with tier precedence.
    const void* a_img = nullptr;
    for (const auto& [ptr, alloc] : mem.allocations) {
      if (alloc.base == kBaseA) a_img = ptr;
    }
    assert(a_img != nullptr);
    assert(GetU32(a_img, 0x1000u) == kBaseB + 0x0040u);
    assert(GetU32(a_img, 0x1004u) == kBaseC + 0x0040u);
    assert(GetU32(a_img, 0x1008u) == kBaseD + 0x0040u);
    assert(GetU32(a_img, 0x100cu) == kBaseC + 0x0080u);
    assert(GetU32(a_img, 0x1010u) == kBaseB + 0x0070u);

    // Verify transitive Resolve(A, ...).
    assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "sym_a", &error)) ==
           kBaseA + 0x0040u);
    assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "sym_b", &error)) ==
           kBaseB + 0x0040u);
    assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "sym_c", &error)) ==
           kBaseC + 0x0040u);
    assert(reinterpret_cast<uintptr_t>(loader.Resolve(h, "sym_d", &error)) ==
           kBaseD + 0x0040u);
    assert(reinterpret_cast<uintptr_t>(
               loader.Resolve(h, "tier_bw_cg", &error)) == kBaseC + 0x0080u);
    assert(reinterpret_cast<uintptr_t>(
               loader.Resolve(h, "tier_bw_dg", &error)) == kBaseB + 0x0070u);
    assert(error == nullptr);

    loader.Unload(h, &error);
    assert(error == nullptr);
    assert((mem.finis == std::vector<uint32_t>{
                             kBaseA + 0x200u, kBaseC + 0x200u,
                             kBaseB + 0x200u, kBaseD + 0x200u}));
    assert(mem.allocations.empty());
    assert(mem.freed_count == 4);
  }

  // UnloadAll() on the same diamond tears down LIFO (A, C, B, D) cleanly.
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string a_path = (tmp.path / "liba.so").string();
    assert(loader.Open(a_path.c_str(), &error) != nullptr);
    assert(error == nullptr);
    loader.UnloadAll();
    assert((mem.finis == std::vector<uint32_t>{
                             kBaseA + 0x200u, kBaseC + 0x200u,
                             kBaseB + 0x200u, kBaseD + 0x200u}));
    assert(mem.allocations.empty());
    assert(mem.freed_count == 4);
  }
}

void TestNeededCyclesAndRollback() {
  ScopedTempDir tmp("ctr_loader_cycle_XXXXXX");

  // 2-node cycle A -> B -> A.
  {
    SynthElfOptions a_opts;
    a_opts.needed = {"libb.so"};
    SynthElfOptions b_opts;
    b_opts.needed = {"liba.so"};
    WriteBytesFile(tmp.path / "liba.so", BuildSynthElf(a_opts));
    WriteBytesFile(tmp.path / "libb.so", BuildSynthElf(b_opts));

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string a_path = (tmp.path / "liba.so").string();
    assert(loader.Open(a_path.c_str(), &error) == nullptr);
    assert(error != nullptr && std::strstr(error, "cyclic") != nullptr);
    std::free(error);
    assert(mem.allocations.empty());
  }

  // Self-cycle self.so -> self.so.
  {
    SynthElfOptions self_opts;
    self_opts.needed = {"self.so"};
    WriteBytesFile(tmp.path / "self.so", BuildSynthElf(self_opts));

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string self_path = (tmp.path / "self.so").string();
    assert(loader.Open(self_path.c_str(), &error) == nullptr);
    assert(error != nullptr && std::strstr(error, "cyclic") != nullptr);
    std::free(error);
    assert(mem.allocations.empty());
  }

  // Missing-dep rollback: A -> B, missing.so where B -> D.
  {
    SynthElfOptions d_opts;
    d_opts.syms = {{"d_sym", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions b_opts;
    b_opts.needed = {"libd.so"};
    SynthElfOptions a_opts;
    a_opts.needed = {"libb.so", "missing.so"};
    WriteBytesFile(tmp.path / "libd.so", BuildSynthElf(d_opts));
    WriteBytesFile(tmp.path / "libb.so", BuildSynthElf(b_opts));
    WriteBytesFile(tmp.path / "liba.so", BuildSynthElf(a_opts));

    // When D is not pre-opened, B and D are both rolled back and freed.
    {
      MockMemoryState mem;
      ctr::DynamicLibraryLoader::Config cfg;
      cfg.memory_ops = MakeMockOps(&mem);
      ctr::DynamicLibraryLoader loader(cfg);
      char* error = nullptr;
      const std::string a_path = (tmp.path / "liba.so").string();
      assert(loader.Open(a_path.c_str(), &error) == nullptr);
      assert(error != nullptr && std::strstr(error, "missing.so") != nullptr);
      std::free(error);
      assert(mem.allocations.empty());
    }

    // When caller holds D open, B is rolled back while D stays alive.
    {
      MockMemoryState mem;
      ctr::DynamicLibraryLoader::Config cfg;
      cfg.memory_ops = MakeMockOps(&mem);
      ctr::DynamicLibraryLoader loader(cfg);
      char* error = nullptr;
      const std::string d_path = (tmp.path / "libd.so").string();
      const std::string a_path = (tmp.path / "liba.so").string();
      void* hd = loader.Open(d_path.c_str(), &error);
      assert(hd != nullptr && error == nullptr);
      assert(mem.allocations.size() == 1);

      assert(loader.Open(a_path.c_str(), &error) == nullptr);
      assert(error != nullptr && std::strstr(error, "missing.so") != nullptr);
      std::free(error);
      error = nullptr;

      assert(mem.allocations.size() == 1);
      assert(loader.Resolve(hd, "d_sym", &error) != nullptr);
      assert(error == nullptr);

      loader.Unload(hd, &error);
      assert(error == nullptr);
      assert(mem.allocations.empty());
    }
  }
}

void TestNeededValidationDepthAndMemoryCap() {
  // Parent-dir-first search order, including scheme roots and "/".
  {
    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.app_dir = "sdmc:/3ds";
    cfg.fixture = "my_app";
    cfg.has_romfs = true;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);

    std::vector<std::string> paths;
    char* error = nullptr;
    assert(loader.BuildSearchPaths("libbase.so", &paths, &error, "/custom/dir"));
    assert(error == nullptr);
    assert(!paths.empty() && paths[0] == "/custom/dir/libbase.so");
    assert(paths[1] == "libbase.so");

    assert(loader.BuildSearchPaths("libbase.so", &paths, &error, "romfs:/"));
    assert(error == nullptr);
    assert(!paths.empty() && paths[0] == "romfs:/libbase.so");

    assert(loader.BuildSearchPaths("libbase.so", &paths, &error, "sdmc:/"));
    assert(error == nullptr);
    assert(!paths.empty() && paths[0] == "sdmc:/libbase.so");

    assert(loader.BuildSearchPaths("libbase.so", &paths, &error, "/"));
    assert(error == nullptr);
    assert(!paths.empty() && paths[0] == "/libbase.so");
  }

  // Versioned soname loaded via DT_NEEDED.
  {
    ScopedTempDir tmp("ctr_loader_versioned_XXXXXX");
    SynthElfOptions base_opts;
    base_opts.syms = {{"ver_sym", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions app_opts;
    app_opts.needed = {"libbase.so.1"};
    WriteBytesFile(tmp.path / "libbase.so.1", BuildSynthElf(base_opts));
    WriteBytesFile(tmp.path / "libapp.so", BuildSynthElf(app_opts));

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string app_path = (tmp.path / "libapp.so").string();
    void* h = loader.Open(app_path.c_str(), &error);
    assert(h != nullptr && error == nullptr);
    assert(mem.allocations.size() == 2);
    assert(loader.Resolve(h, "ver_sym", &error) != nullptr);
    assert(error == nullptr);
    loader.Unload(h, &error);
    assert(error == nullptr);
    assert(mem.allocations.empty());
  }

  // Malicious/malformed DT_NEEDED sonames rejected (including control chars and >255 bytes).
  for (const std::string& bad_name : std::vector<std::string>{
           "../evil.so",
           "sub/lib.so",
           "sdmc:/evil.so",
           "back\\lib.so",
           "",
           ".",
           "..",
           std::string("bad\x01.so", 7),
           "bad\n.so",
           std::string("bad\x7f.so", 7),
           std::string(256, 'a'),
       }) {
    SynthElfOptions opts;
    opts.needed = {bad_name};
    ExpectLoadRejected("bad_needed.so", BuildSynthElf(opts), "DT_NEEDED");
  }

  // Out-of-bounds DT_NEEDED string offset rejected.
  {
    SynthElfOptions opts;
    opts.extra_dyn = {{1u, 0x0010u}};  // strtab only has "\0" (strsz == 1)
    ExpectLoadRejected("oob_needed.so", BuildSynthElf(opts),
                       "out of bounds");
  }

  // > 64 DT_NEEDED entries rejected.
  {
    SynthElfOptions opts;
    for (size_t i = 0; i <= ctr::DynamicLibraryLoader::kMaxNeededCount; ++i) {
      opts.extra_dyn.push_back({1u, 0u});
    }
    ExpectLoadRejected("too_many_needed.so", BuildSynthElf(opts),
                       "exceeds limit");
  }

  // Depth limit: chain of 16 succeeds, chain of 17 fails.
  {
    ScopedTempDir tmp("ctr_loader_depth_XXXXXX");
    for (size_t i = 0; i < ctr::DynamicLibraryLoader::kMaxLoadDepth; ++i) {
      SynthElfOptions opts;
      if (i + 1 < ctr::DynamicLibraryLoader::kMaxLoadDepth) {
        opts.needed = {"lib" + std::to_string(i + 1) + ".so"};
      }
      WriteBytesFile(tmp.path / ("lib" + std::to_string(i) + ".so"),
                     BuildSynthElf(opts));
    }
    {
      MockMemoryState mem;
      ctr::DynamicLibraryLoader::Config cfg;
      cfg.memory_ops = MakeMockOps(&mem);
      ctr::DynamicLibraryLoader loader(cfg);
      char* error = nullptr;
      const std::string root = (tmp.path / "lib0.so").string();
      void* h = loader.Open(root.c_str(), &error);
      assert(h != nullptr && error == nullptr);
      assert(mem.allocations.size() ==
             ctr::DynamicLibraryLoader::kMaxLoadDepth);
      loader.Unload(h, &error);
      assert(error == nullptr);
      assert(mem.allocations.empty());
    }

    // Extend to 17 modules.
    {
      SynthElfOptions opts15;
      opts15.needed = {"lib16.so"};
      WriteBytesFile(tmp.path / "lib15.so", BuildSynthElf(opts15));
      WriteBytesFile(tmp.path / "lib16.so", BuildSynthElf(SynthElfOptions{}));

      MockMemoryState mem;
      ctr::DynamicLibraryLoader::Config cfg;
      cfg.memory_ops = MakeMockOps(&mem);
      ctr::DynamicLibraryLoader loader(cfg);
      char* error = nullptr;
      const std::string root = (tmp.path / "lib0.so").string();
      assert(loader.Open(root.c_str(), &error) == nullptr);
      assert(error != nullptr && std::strstr(error, "depth") != nullptr);
      std::free(error);
      assert(mem.allocations.empty());
    }
  }

  // Cumulative mapped span cap (> 24 MiB).
  {
    SynthElfOptions big_opts;
    big_opts.rw_memsz = 13u * 1024u * 1024u;
    const auto big_elf = BuildSynthElf(big_opts);

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    void* h1 = loader.LoadFromBytes("big1.so", big_elf.data(), big_elf.size(),
                                    &error);
    assert(h1 != nullptr && error == nullptr);
    assert(mem.allocations.size() == 1);

    assert(loader.LoadFromBytes("big2.so", big_elf.data(), big_elf.size(),
                                &error) == nullptr);
    assert(error != nullptr && std::strstr(error, "exceed limit") != nullptr);
    std::free(error);
    error = nullptr;
    assert(mem.allocations.size() == 1);

    loader.Unload(h1, &error);
    assert(error == nullptr);
    assert(mem.allocations.empty());

    // After freeing big1.so, total_mapped_bytes_ is back to 0 so big2.so fits.
    void* h2 = loader.LoadFromBytes("big2.so", big_elf.data(), big_elf.size(),
                                    &error);
    assert(h2 != nullptr && error == nullptr);
    loader.Unload(h2, &error);
    assert(error == nullptr);
    assert(mem.allocations.empty());
  }
}

void TestCacheHitSkipsReadAndPaddedChainReleasesRawBuffers() {
  // 1. Cache hit skips re-reading file on disk: overwrite D during B's init
  // and also open D directly after it is overwritten with "CORRUPT".
  {
    ScopedTempDir tmp("ctr_loader_cache_hit_XXXXXX");
    const uint32_t kBaseB = 0x08012000u;
    const uint32_t kBaseD = 0x08024000u;

    SynthElfOptions d_opts;
    d_opts.syms = {{"sym_d", 0x0040u, 1, 2, 0, 1u}};
    d_opts.init_array = {kBaseD + 0x100u};

    SynthElfOptions b_opts;
    b_opts.needed = {"libd.so"};
    b_opts.init_array = {kBaseB + 0x100u};

    SynthElfOptions c_opts;
    c_opts.needed = {"libd.so"};

    SynthElfOptions a_opts;
    a_opts.needed = {"libb.so", "libc_dep.so"};

    const auto d_path = tmp.path / "libd.so";
    WriteBytesFile(d_path, BuildSynthElf(d_opts));
    WriteBytesFile(tmp.path / "libb.so", BuildSynthElf(b_opts));
    WriteBytesFile(tmp.path / "libc_dep.so", BuildSynthElf(c_opts));
    WriteBytesFile(tmp.path / "liba.so", BuildSynthElf(a_opts));

    MockMemoryState mem;
    bool overwrote_d = false;
    mem.on_init = [&](uint32_t addr) {
      if (addr == kBaseB + 0x100u) {
        const std::string corrupt = "CORRUPT";
        std::ofstream out(d_path, std::ios::binary | std::ios::trunc);
        assert(out.good());
        out.write(corrupt.data(), static_cast<std::streamsize>(corrupt.size()));
        assert(out.good());
        overwrote_d = true;
      }
    };

    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string a_path_str = (tmp.path / "liba.so").string();
    void* ha = loader.Open(a_path_str.c_str(), &error);
    assert(ha != nullptr && error == nullptr);
    assert(overwrote_d);
    assert(mem.allocations.size() == 4);
    assert((mem.inits == std::vector<uint32_t>{kBaseD + 0x100u, kBaseB + 0x100u}));

    void* sym_d_via_a = loader.Resolve(ha, "sym_d", &error);
    assert(sym_d_via_a != nullptr && error == nullptr);

    // Direct second Open("libd.so") also returns cached handle without reading "CORRUPT".
    const std::string d_path_str = d_path.string();
    void* hd = loader.Open(d_path_str.c_str(), &error);
    assert(hd != nullptr && error == nullptr);
    assert(loader.Resolve(hd, "sym_d", &error) == sym_d_via_a);
    assert(error == nullptr);
    assert(mem.inits.size() == 2);
    assert(mem.allocations.size() == 4);

    loader.Unload(ha, &error);
    assert(error == nullptr);
    assert(mem.allocations.size() == 1);
    assert(mem.freed_count == 3);

    loader.Unload(hd, &error);
    assert(error == nullptr);
    assert(mem.allocations.empty());
    assert(mem.freed_count == 4);
  }

  // 2. Depth-8 chain where each .so file on disk is padded with 4 MiB of
  // trailing non-LOAD zeros (total ~32 MiB on disk, 8 x 8 KiB mapped spans).
  {
    ScopedTempDir tmp("ctr_loader_padded_XXXXXX");
    constexpr size_t kChainDepth = 8u;
    constexpr size_t kPadBytes = 4u * 1024u * 1024u;
    for (size_t i = 0; i < kChainDepth; ++i) {
      SynthElfOptions opts;
      if (i + 1 < kChainDepth) {
        opts.needed = {"lib" + std::to_string(i + 1) + ".so"};
      }
      opts.syms = {{"sym_" + std::to_string(i), 0x0040u, 1, 2, 0, 1u}};
      auto elf = BuildSynthElf(opts);
      elf.resize(elf.size() + kPadBytes, 0u);
      WriteBytesFile(tmp.path / ("lib" + std::to_string(i) + ".so"), elf);
    }

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    char* error = nullptr;
    const std::string root = (tmp.path / "lib0.so").string();
    void* h = loader.Open(root.c_str(), &error);
    assert(h != nullptr && error == nullptr);
    assert(mem.allocations.size() == kChainDepth);
    assert(loader.Resolve(h, "sym_7", &error) != nullptr);
    assert(error == nullptr);

    loader.Unload(h, &error);
    assert(error == nullptr);
    assert(mem.freed_count == static_cast<int>(kChainDepth));
    assert(mem.allocations.empty());
  }
}

void TestConcurrentDiamondOpenAndReentrantCallbacks() {
  // 1. Multi-threaded race: 4 threads concurrently Open/Resolve/Unload a shared diamond.
  {
    ScopedTempDir tmp("ctr_loader_mt_XXXXXX");
    SynthElfOptions d_opts;
    d_opts.syms = {{"sym_d", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions b_opts;
    b_opts.needed = {"libd.so"};
    b_opts.syms = {{"sym_b", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions c_opts;
    c_opts.needed = {"libd.so"};
    c_opts.syms = {{"sym_c", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions a_opts;
    a_opts.needed = {"libb.so", "libc_dep.so"};
    a_opts.syms = {{"sym_a", 0x0040u, 1, 2, 0, 1u}};

    WriteBytesFile(tmp.path / "libd.so", BuildSynthElf(d_opts));
    WriteBytesFile(tmp.path / "libb.so", BuildSynthElf(b_opts));
    WriteBytesFile(tmp.path / "libc_dep.so", BuildSynthElf(c_opts));
    WriteBytesFile(tmp.path / "liba.so", BuildSynthElf(a_opts));

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    const std::string a_path = (tmp.path / "liba.so").string();

    constexpr int kThreads = 4;
    std::atomic<int> ready{0};
    std::atomic<bool> go{false};
    void* handles[kThreads] = {};
    void* sym_a_addrs[kThreads] = {};
    void* sym_d_addrs[kThreads] = {};
    std::vector<std::thread> threads;
    threads.reserve(kThreads);
    for (int t = 0; t < kThreads; ++t) {
      threads.emplace_back([&, t]() {
        ready.fetch_add(1, std::memory_order_release);
        while (!go.load(std::memory_order_acquire)) {
          std::this_thread::yield();
        }
        char* error = nullptr;
        void* h = loader.Open(a_path.c_str(), &error);
        assert(h != nullptr && error == nullptr);
        handles[t] = h;
        sym_a_addrs[t] = loader.Resolve(h, "sym_a", &error);
        assert(sym_a_addrs[t] != nullptr && error == nullptr);
        sym_d_addrs[t] = loader.Resolve(h, "sym_d", &error);
        assert(sym_d_addrs[t] != nullptr && error == nullptr);
      });
    }
    while (ready.load(std::memory_order_acquire) < kThreads) {
      std::this_thread::yield();
    }
    go.store(true, std::memory_order_release);
    for (auto& th : threads) th.join();

    for (int t = 1; t < kThreads; ++t) {
      assert(handles[t] == handles[0]);
      assert(sym_a_addrs[t] == sym_a_addrs[0]);
      assert(sym_d_addrs[t] == sym_d_addrs[0]);
    }
    for (int t = 0; t < kThreads; ++t) {
      char* error = nullptr;
      loader.Unload(handles[t], &error);
      assert(error == nullptr);
    }
    assert(mem.allocations.empty());
  }

  // 2. Re-entrant Open/Resolve/Unload from inside run_init and run_fini callbacks.
  {
    ScopedTempDir tmp("ctr_loader_reentrant_XXXXXX");
    const uint32_t kBaseMain = 0x08000000u;

    SynthElfOptions helper_opts;
    helper_opts.syms = {{"helper_sym", 0x0040u, 1, 2, 0, 1u}};
    SynthElfOptions main_opts;
    main_opts.syms = {{"main_sym", 0x0040u, 1, 2, 0, 1u}};
    main_opts.init_array = {kBaseMain + 0x100u};
    main_opts.fini_array = {kBaseMain + 0x200u};

    const std::string helper_path = (tmp.path / "libhelper.so").string();
    const std::string main_path = (tmp.path / "libmain.so").string();
    WriteBytesFile(helper_path, BuildSynthElf(helper_opts));
    WriteBytesFile(main_path, BuildSynthElf(main_opts));

    MockMemoryState mem;
    ctr::DynamicLibraryLoader::Config cfg;
    cfg.memory_ops = MakeMockOps(&mem);
    ctr::DynamicLibraryLoader loader(cfg);
    bool init_reentered = false;
    bool fini_reentered = false;

    auto exercise_reentry = [&]() {
      char* err = nullptr;
      void* hh = loader.Open(helper_path.c_str(), &err);
      assert(hh != nullptr && err == nullptr);
      assert(loader.Resolve(hh, "helper_sym", &err) != nullptr && err == nullptr);
      loader.Unload(hh, &err);
      assert(err == nullptr);
    };
    mem.on_init = [&](uint32_t addr) {
      assert(addr == kBaseMain + 0x100u);
      exercise_reentry();
      init_reentered = true;
    };
    mem.on_fini = [&](uint32_t addr) {
      assert(addr == kBaseMain + 0x200u);
      exercise_reentry();
      fini_reentered = true;
    };

    char* error = nullptr;
    void* hm = loader.Open(main_path.c_str(), &error);
    assert(hm != nullptr && error == nullptr);
    assert(init_reentered);
    assert(mem.allocations.size() == 1);

    loader.Unload(hm, &error);
    assert(error == nullptr);
    assert(fini_reentered);
    assert(mem.allocations.empty());
  }
}

void TestRealArmDiamond(const char* liba_path) {
  MockMemoryState mem;
  ctr::DynamicLibraryLoader::Config cfg;
  cfg.memory_ops = MakeMockOps(&mem);
  ctr::DynamicLibraryLoader loader(cfg);
  char* error = nullptr;
  void* h = loader.Open(liba_path, &error);
  assert(h != nullptr && error == nullptr);
  assert(mem.allocations.size() == 4);

  void* a_ptr = loader.Resolve(h, "a_val", &error);
  void* b_ptr = loader.Resolve(h, "b_val", &error);
  void* c_ptr = loader.Resolve(h, "c_val", &error);
  void* d_ptr = loader.Resolve(h, "d_val", &error);
  void* d_data_ptr = loader.Resolve(h, "d_data", &error);
  assert(a_ptr != nullptr && b_ptr != nullptr && c_ptr != nullptr &&
         d_ptr != nullptr && d_data_ptr != nullptr && error == nullptr);

  const uint32_t a_addr = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(a_ptr));
  const uint32_t b_addr = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(b_ptr));
  const uint32_t c_addr = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(c_ptr));
  const uint32_t d_addr = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(d_ptr));
  const uint32_t d_data_addr =
      static_cast<uint32_t>(reinterpret_cast<uintptr_t>(d_data_ptr));

  // Verify relocated dependency function and data addresses exist in loaded images.
  assert(ImageContainsU32(mem, b_addr));
  assert(ImageContainsU32(mem, c_addr));
  assert(ImageContainsU32(mem, d_addr));
  assert(ImageContainsU32(mem, d_data_addr));

  auto range_for = [&](uint32_t sym_addr) -> std::pair<uint32_t, uint32_t> {
    for (const auto& [ptr, alloc] : mem.allocations) {
      if (sym_addr >= alloc.base && sym_addr < alloc.base + alloc.size) {
        return {alloc.base, alloc.base + static_cast<uint32_t>(alloc.size)};
      }
    }
    assert(false && "symbol address not found in any allocation");
    return {0u, 0u};
  };
  const auto range_a = range_for(a_addr);
  const auto range_b = range_for(b_addr);
  const auto range_c = range_for(c_addr);
  const auto range_d = range_for(d_addr);
  auto owner_of = [&](uint32_t addr) -> char {
    auto in_range = [&](std::pair<uint32_t, uint32_t> r) {
      return addr >= r.first && addr < r.second;
    };
    if (in_range(range_a)) return 'A';
    if (in_range(range_b)) return 'B';
    if (in_range(range_c)) return 'C';
    if (in_range(range_d)) return 'D';
    return '?';
  };

  assert(mem.inits.size() == 4);
  assert(owner_of(mem.inits[0]) == 'D');
  assert(owner_of(mem.inits[3]) == 'A');
  assert((owner_of(mem.inits[1]) == 'B' && owner_of(mem.inits[2]) == 'C'));

  loader.Unload(h, &error);
  assert(error == nullptr);
  assert(mem.finis.size() == 4);
  assert(owner_of(mem.finis[0]) == 'A');
  assert((owner_of(mem.finis[1]) == 'C' && owner_of(mem.finis[2]) == 'B'));
  assert(owner_of(mem.finis[3]) == 'D');
  assert(mem.freed_count == 4);
  assert(mem.allocations.empty());
}

}  // namespace

int main(int argc, char** argv) {
  TestExportTableBinarySearch();
  TestSearchPathsAndTraversalRejection();
  TestNoLumaExecSupport();
  TestSyntheticRelocationsAndSymbols();
  TestSyntheticGnuHashAndRejections();
  TestProtectFailuresAndLifoUnload();
  TestOpenFileTypes();
  TestNeededDiamondAndTierPrecedence();
  TestNeededCyclesAndRollback();
  TestNeededValidationDepthAndMemoryCap();
  TestCacheHitSkipsReadAndPaddedChainReleasesRawBuffers();
  TestConcurrentDiamondOpenAndReentrantCallbacks();
  if (argc >= 3) {
    TestRealArmSharedObject(argv[1], argv[2], argc >= 4 ? argv[3] : nullptr);
  }
  if (argc >= 5) {
    TestRealArmDiamond(argv[4]);
  }
  std::printf("CTR dynamic library loader host tests passed\n");
  return 0;
}
