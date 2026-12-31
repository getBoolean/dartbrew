#include "vm/virtual_memory.h"
#include "vm/cpu_cache_ctr.h"
#include "include/ctr/runtime_hooks.h"
#include <3ds.h>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include <sys/wait.h>
#include <unistd.h>

// Inject at libc/libctru boundaries; compile the real SDK implementations.
static std::mutex mock_mutex;
static thread_local int in_wrap = 0;
struct WrapGuard {
  WrapGuard() { ++in_wrap; }
  ~WrapGuard() { --in_wrap; }
};
static std::map<void*, size_t> allocations;
static void* last_allocation;
static size_t last_extent;
static int memalign_calls;
static size_t max_memalign_bytes;
static int releases, duplicates, closes, cache_calls;
static bool cache_ready;
static bool fail_allocation;
static int releases_before_death;
static size_t allocations_before_death;
static std::string failure;
static s64 mock_luma_version = 0x0d050000;
struct Protection { u32 address, size, mode; bool process; };
static std::vector<Protection> protections;
// Separate kernel regions may have identical permissions and memory state.
// Model one-page regions so crossing a boundary is always exercised.
static std::map<u32, u32> page_permissions;
extern "C" void* __real_memalign(size_t, size_t);
extern "C" void __real_free(void*);
extern "C" void* __wrap_memalign(size_t alignment, size_t size) {
  if (in_wrap > 0) return __real_memalign(alignment, size);
  WrapGuard guard;
  std::lock_guard<std::mutex> lock(mock_mutex);
  if (fail_allocation || (max_memalign_bytes > 0 && size > max_memalign_bytes)) {
    return nullptr;
  }
  ++memalign_calls;
  void* p = __real_memalign(alignment, size);
  assert(p);
  memset(p, 0xa5, size);
  allocations[p] = size;
  for (size_t offset = 0; offset < size; offset += 4096) {
    page_permissions[static_cast<u32>(reinterpret_cast<uintptr_t>(p)) + offset] = MEMPERM_READWRITE;
  }
  last_allocation = p;
  last_extent = size;
  return p;
}
extern "C" void __wrap_free(void* p) {
  if (in_wrap > 0) {
    __real_free(p);
    return;
  }
  WrapGuard guard;
  {
    std::lock_guard<std::mutex> lock(mock_mutex);
    auto it = allocations.find(p);
    if (it != allocations.end()) {
      // Owned extent must be writable again before the allocator reuses it.
      for (size_t offset = 0; offset < it->second; offset += 4096) {
        u32 page = static_cast<u32>(reinterpret_cast<uintptr_t>(p)) + offset;
        assert(page_permissions.at(page) == MEMPERM_READWRITE);
        page_permissions.erase(page);
      }
      allocations.erase(it);
      releases++;
    }
  }
  __real_free(p);
}
Result svcControlMemory(u32* out, u32 address, u32 other, u32 size,
                        MemOp op, MemPerm mode) {
  WrapGuard guard;
  std::lock_guard<std::mutex> lock(mock_mutex);
  assert(other == 0 && op == MEMOP_PROT);
  *out = address;
  protections.push_back({address, size, static_cast<u32>(mode), false});
  return failure == "protect" ? -11 : 0;
}
Result svcQueryMemory(MemInfo* memory, PageInfo* page, u32 address) {
  std::lock_guard<std::mutex> lock(mock_mutex);
  if (failure == "query") return -17;
  const u32 base = address & ~4095u;
  auto found = page_permissions.find(base);
  *memory = {base, failure == "bad-query-range" ? 0u : 4096u,
             found == page_permissions.end() ? 0u : found->second,
             found == page_permissions.end() || failure == "unmapped" ? 0u : 5u};
  *page = {};
  return 0;
}
Result svcDuplicateHandle(Handle* out, Handle process) {
  std::lock_guard<std::mutex> lock(mock_mutex);
  assert(process == CUR_PROCESS_HANDLE);
  duplicates++;
  *out = 17;
  return failure == "duplicate" ? -12 : 0;
}
Result svcCloseHandle(Handle handle) {
  std::lock_guard<std::mutex> lock(mock_mutex);
  assert(handle == 17);
  closes++;
  return failure == "close" ? -13 : 0;
}
Result svcControlProcessMemory(Handle handle, u32 address, u32 other,
                               u32 size, u32 op, u32 mode) {
  WrapGuard guard;
  std::lock_guard<std::mutex> lock(mock_mutex);
  assert(handle == 17 && other == 0 && op == MEMOP_PROT);
  // Reproduce the hardware rejection of an unnecessary protection request,
  // and reject ranges spanning independently queried kernel regions.
  if (size != 4096 || page_permissions.at(address) == mode) {
    return static_cast<Result>(0xd900060cu);
  }
  // Copy-to-executable paths (including VM callback trampolines) do not all
  // call CPU::FlushICache. Executable protection must publish their bytes too.
  if (mode & MEMPERM_EXECUTE) {
    assert(cache_ready);
  }
  protections.push_back({address, size, mode, true});
  if (failure == "execute" || (failure == "protect" && !(mode & MEMPERM_EXECUTE))) return -14;
  page_permissions.at(address) = mode;
  return 0;
}
Result svcGetSystemInfo(s64* version, u32 type, int param) {
  std::lock_guard<std::mutex> lock(mock_mutex);
  assert(type == 0x10000 && param == 0);
  *version = failure == "no-extension" ? 0 : mock_luma_version;
  return failure == "detect" ? -15 : 0;
}
extern "C" void DartCtrFlushAllCoresCache(void) {
  std::lock_guard<std::mutex> lock(mock_mutex);
  cache_calls++;
  cache_ready = true;
}
namespace dart {
bool FLAG_write_protect_code = true;
void Assert::Fail(const char* format, ...) const {
  char message[1024];
  va_list args;
  va_start(args, format);
  vsnprintf(message, sizeof(message), format, args);
  va_end(args);
  throw std::runtime_error(message);
}
}  // namespace dart

static void RunSlabTests() {
  using namespace dart;
  constexpr intptr_t kSlabSize = 512 * 1024;
  assert(allocations.empty());
  {
    // 1. 8-slot slab packing, zeroing, contiguity, and reuse.
    const int before_calls = memalign_calls;
    std::vector<VirtualMemory*> pages;
    for (int i = 0; i < 8; ++i) {
      auto* page = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slab");
      assert(page != nullptr);
      assert(page->start() % kSlabSize == 0 && page->size() == kSlabSize);
      auto* bytes = static_cast<uint8_t*>(page->address());
      assert(bytes[0] == 0 && bytes[kSlabSize - 1] == 0);
      bytes[0] = static_cast<uint8_t>(0x10 + i);
      bytes[kSlabSize - 1] = static_cast<uint8_t>(0x80 + i);
      pages.push_back(page);
    }
    assert(memalign_calls == before_calls + 1);
    assert(last_extent == static_cast<size_t>(8 * kSlabSize));
    const uintptr_t slab_base = reinterpret_cast<uintptr_t>(last_allocation);
    for (int i = 0; i < 8; ++i) {
      const uintptr_t addr = static_cast<uintptr_t>(pages[i]->start());
      assert(addr >= slab_base && addr < slab_base + static_cast<uintptr_t>(8 * kSlabSize));
      assert((addr - slab_base) % kSlabSize == 0);
    }
    const uintptr_t freed_addr = static_cast<uintptr_t>(pages[3]->start());
    delete pages[3];
    pages[3] = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slab-reuse");
    assert(pages[3] != nullptr);
    assert(static_cast<uintptr_t>(pages[3]->start()) == freed_addr);
    assert(memalign_calls == before_calls + 1);
    auto* reused_bytes = static_cast<uint8_t*>(pages[3]->address());
    assert(reused_bytes[0] == 0 && reused_bytes[kSlabSize - 1] == 0);
    for (auto* page : pages) delete page;
    assert(allocations.empty());
  }
  {
    // 2. Fullest-non-full slab beats first-fit (sparser slab sits at index 0).
    const int before_calls = memalign_calls;
    std::vector<VirtualMemory*> slab_a;
    std::vector<VirtualMemory*> slab_b;
    for (int i = 0; i < 8; ++i) {
      slab_a.push_back(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slab-a"));
    }
    for (int i = 0; i < 8; ++i) {
      slab_b.push_back(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slab-b"));
    }
    const uintptr_t base_b = reinterpret_cast<uintptr_t>(last_allocation);
    assert(memalign_calls == before_calls + 2);
    // Leave slab_a (index 0) sparser (2/8 used, 6 free) than slab_b (index 1, 6/8 used, 2 free).
    for (int i = 0; i < 6; ++i) {
      delete slab_a[i];
      slab_a[i] = nullptr;
    }
    for (int i = 0; i < 2; ++i) {
      delete slab_b[i];
      slab_b[i] = nullptr;
    }
    auto* refilled = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slab-b-refill");
    assert(refilled != nullptr && memalign_calls == before_calls + 2);
    const uintptr_t refilled_addr = static_cast<uintptr_t>(refilled->start());
    assert(refilled_addr >= base_b &&
           (refilled_addr - base_b) < static_cast<uintptr_t>(8 * kSlabSize));
    // Free slab_a's remaining 2 live slots -> slab_a is released immediately.
    const int before_releases = releases;
    for (auto* page : slab_a) delete page;
    assert(releases == before_releases + 1);
    assert(allocations.size() == 1);
    delete refilled;
    for (auto* page : slab_b) delete page;
    assert(allocations.empty());
  }
  {
    // 3. Shared slab holds exec + data slots with independent Protect and RW tail restore.
    auto* slot0 = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, true, "slot0");
    auto* slot1 = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "slot1");
    assert(slot0 != nullptr && slot1 != nullptr);
    assert(allocations.size() == 1);
    const uintptr_t slot0_start = static_cast<uintptr_t>(slot0->start());
    cache_ready = false;
    slot0->WriteProtectCode();
    assert(page_permissions.at(static_cast<u32>(slot0_start)) ==
           (MEMPERM_READ | MEMPERM_EXECUTE));
    assert(page_permissions.at(static_cast<u32>(slot0_start + 4096)) ==
           (MEMPERM_READ | MEMPERM_EXECUTE));
    assert(page_permissions.at(static_cast<u32>(slot1->start())) == MEMPERM_READWRITE);
    slot0->Truncate(4096);
    slot1->Truncate(0);
    delete slot0;
    assert(page_permissions.at(static_cast<u32>(slot0_start)) == MEMPERM_READWRITE);
    assert(page_permissions.at(static_cast<u32>(slot0_start + 4096)) == MEMPERM_READWRITE);
    delete slot1;
    assert(allocations.empty());
  }
  {
    // 4. Fallback ladder: 8 -> 4 -> 2 -> 1 -> nullptr, verifying slab bounds.
    max_memalign_bytes = static_cast<size_t>(4 * kSlabSize);
    int before_calls = memalign_calls;
    std::vector<VirtualMemory*> pages;
    for (int i = 0; i < 5; ++i) {
      pages.push_back(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "fb4"));
      assert(pages.back() != nullptr);
    }
    assert(memalign_calls == before_calls + 2);
    assert(last_extent == static_cast<size_t>(4 * kSlabSize));
    for (auto* page : pages) delete page;
    pages.clear();
    assert(allocations.empty());

    max_memalign_bytes = static_cast<size_t>(2 * kSlabSize);
    before_calls = memalign_calls;
    for (int i = 0; i < 3; ++i) {
      pages.push_back(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "fb2"));
      assert(pages.back() != nullptr);
    }
    assert(memalign_calls == before_calls + 2);
    assert(last_extent == static_cast<size_t>(2 * kSlabSize));
    for (auto* page : pages) delete page;
    pages.clear();
    assert(allocations.empty());

    max_memalign_bytes = static_cast<size_t>(kSlabSize);
    before_calls = memalign_calls;
    for (int i = 0; i < 2; ++i) {
      pages.push_back(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "fb1"));
      assert(pages.back() != nullptr);
    }
    assert(memalign_calls == before_calls + 2);
    assert(last_extent == static_cast<size_t>(kSlabSize));
    for (auto* page : pages) delete page;
    pages.clear();
    assert(allocations.empty());

    max_memalign_bytes = static_cast<size_t>(kSlabSize / 2);
    assert(VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "fb0") == nullptr);
    assert(allocations.empty());
    max_memalign_bytes = 0;
  }
  {
    // 5. Mixed 512 KiB size with 4 KiB alignment dispatches separately from slabs.
    auto* slab_page = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "mix-slab");
    auto* direct_page = VirtualMemory::AllocateAligned(kSlabSize, 4096, false, "mix-direct");
    assert(slab_page != nullptr && direct_page != nullptr);
    assert(allocations.size() == 2);
    delete direct_page;
    delete slab_page;
    assert(allocations.empty());

    slab_page = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "mix-slab2");
    direct_page = VirtualMemory::AllocateAligned(kSlabSize, 4096, false, "mix-direct2");
    assert(slab_page != nullptr && direct_page != nullptr);
    assert(allocations.size() == 2);
    delete slab_page;
    delete direct_page;
    assert(allocations.empty());
  }
  {
    // 6. Bounded multithreaded stress test (all threads joined before fork).
    std::vector<std::thread> workers;
    for (int t = 0; t < 4; ++t) {
      workers.emplace_back([t] {
        for (int iter = 0; iter < 64; ++iter) {
          const int count = (iter % 3) + 1;
          std::vector<VirtualMemory*> local;
          for (int k = 0; k < count; ++k) {
            auto* page = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, false, "mt");
            assert(page != nullptr);
            auto* bytes = static_cast<uint8_t*>(page->address());
            assert(bytes[0] == 0 && bytes[kSlabSize - 1] == 0);
            bytes[0] = static_cast<uint8_t>(t);
            bytes[kSlabSize - 1] = static_cast<uint8_t>(iter);
            if ((iter + k) % 4 == 0) page->Truncate(4096);
            local.push_back(page);
          }
          for (auto* page : local) delete page;
        }
      });
    }
    for (auto& worker : workers) worker.join();
    assert(allocations.empty());
  }
  {
    // 7. Slab-backed executable-slot fork death test.
    auto* slab_code = VirtualMemory::AllocateAligned(kSlabSize, kSlabSize, true, "slab-code");
    assert(slab_code != nullptr);
    cache_ready = false;
    slab_code->WriteProtectCode();
    allocations_before_death = allocations.size();
    releases_before_death = releases;
    pid_t slab_child = fork();
    assert(slab_child >= 0);
    if (slab_child == 0) {
      failure = "protect";
      std::set_terminate([] {
        assert(allocations.size() == allocations_before_death &&
               releases == releases_before_death);
        _Exit(71);
      });
      delete slab_code;
      _Exit(72);
    }
    int slab_status;
    assert(waitpid(slab_child, &slab_status, 0) == slab_child);
    assert(WIFEXITED(slab_status) && WEXITSTATUS(slab_status) == 71);
    delete slab_code;
    assert(allocations.empty());
  }
  {
    // 8. Sub-512-KiB large pages (68 KiB, 260 KiB) pack into a single 4 MiB slab,
    //    coexist with 512 KiB pages, survive Truncate, and release cleanly.
    const int before_calls = memalign_calls;
    std::vector<VirtualMemory*> pages;
    const intptr_t sizes[] = {
        68 * 1024, 260 * 1024, kSlabSize, 260 * 1024,
        68 * 1024, kSlabSize,  260 * 1024, 68 * 1024,
    };
    for (int i = 0; i < 8; ++i) {
      auto* page = VirtualMemory::AllocateAligned(sizes[i], kSlabSize, false,
                                                  "sub-slab");
      assert(page != nullptr);
      assert(page->start() % kSlabSize == 0 && page->size() == sizes[i]);
      auto* bytes = static_cast<uint8_t*>(page->address());
      assert(bytes[0] == 0 && bytes[sizes[i] - 1] == 0);
      bytes[0] = static_cast<uint8_t>(0x30 + i);
      bytes[sizes[i] - 1] = static_cast<uint8_t>(0x90 + i);
      pages.push_back(page);
    }
    assert(memalign_calls == before_calls + 1);
    assert(last_extent == static_cast<size_t>(8 * kSlabSize));
    const uintptr_t slab_base = reinterpret_cast<uintptr_t>(last_allocation);
    for (int i = 0; i < 8; ++i) {
      const uintptr_t addr = static_cast<uintptr_t>(pages[i]->start());
      assert(addr >= slab_base &&
             addr < slab_base + static_cast<uintptr_t>(8 * kSlabSize));
      assert((addr - slab_base) % kSlabSize == 0);
      auto* bytes = static_cast<uint8_t*>(pages[i]->address());
      assert(bytes[0] == static_cast<uint8_t>(0x30 + i));
      assert(bytes[sizes[i] - 1] == static_cast<uint8_t>(0x90 + i));
    }
    pages[1]->Truncate(64 * 1024);
    pages[4]->Truncate(4096);
    for (auto* page : pages) delete page;
    assert(allocations.empty());
  }
  {
    // 9. Multi-slot runs (768 KiB = 2, 1536 KiB = 3, 4 MiB = 8) pack without
    //    overlap, respect fallback ladder, and release cleanly.
    const int before_calls = memalign_calls;
    auto* run2 = VirtualMemory::AllocateAligned(768 * 1024, kSlabSize, false, "run2");
    auto* run3 = VirtualMemory::AllocateAligned(1536 * 1024, kSlabSize, false, "run3");
    auto* run1 = VirtualMemory::AllocateAligned(260 * 1024, kSlabSize, false, "run1");
    auto* run2b = VirtualMemory::AllocateAligned(768 * 1024, kSlabSize, false, "run2b");
    assert(run2 != nullptr && run3 != nullptr && run1 != nullptr && run2b != nullptr);
    assert(memalign_calls == before_calls + 1);
    assert(last_extent == static_cast<size_t>(8 * kSlabSize));
    const std::vector<std::pair<uintptr_t, uintptr_t>> ranges = {
        {static_cast<uintptr_t>(run2->start()), static_cast<uintptr_t>(run2->start()) + 2 * kSlabSize},
        {static_cast<uintptr_t>(run3->start()), static_cast<uintptr_t>(run3->start()) + 3 * kSlabSize},
        {static_cast<uintptr_t>(run1->start()), static_cast<uintptr_t>(run1->start()) + 1 * kSlabSize},
        {static_cast<uintptr_t>(run2b->start()), static_cast<uintptr_t>(run2b->start()) + 2 * kSlabSize},
    };
    for (size_t i = 0; i < ranges.size(); ++i) {
      for (size_t j = i + 1; j < ranges.size(); ++j) {
        assert(ranges[i].second <= ranges[j].first ||
               ranges[j].second <= ranges[i].first);
      }
    }
    delete run2;
    delete run3;
    delete run1;
    delete run2b;
    assert(allocations.empty());

    // Exact 8-slot (4 MiB) allocation occupies a full slab.
    auto* full = VirtualMemory::AllocateAligned(8 * kSlabSize, kSlabSize, false, "run8");
    assert(full != nullptr && memalign_calls == before_calls + 2);
    assert(last_extent == static_cast<size_t>(8 * kSlabSize));
    delete full;
    assert(allocations.empty());

    // Fallback when max_memalign_bytes rejects slabs larger than size.
    max_memalign_bytes = static_cast<size_t>(260 * 1024);
    const int fb_before = memalign_calls;
    auto* fb_sub = VirtualMemory::AllocateAligned(260 * 1024, kSlabSize, false, "fb-sub");
    assert(fb_sub != nullptr);
    assert(fb_sub->size() == 260 * 1024 && last_extent == 260 * 1024);
    assert(memalign_calls > fb_before);
    delete fb_sub;
    assert(allocations.empty());

    max_memalign_bytes = static_cast<size_t>(768 * 1024);
    auto* fb_multi = VirtualMemory::AllocateAligned(768 * 1024, kSlabSize, false, "fb-multi");
    assert(fb_multi != nullptr && last_extent == 768 * 1024);
    delete fb_multi;
    assert(allocations.empty());
    max_memalign_bytes = 0;
  }
  {
    // 10. Over-slab (4 MiB + 4 KiB) dispatches directly to memalign/free.
    const intptr_t over_size = 8 * kSlabSize + 4096;
    const int before_calls = memalign_calls;
    auto* over = VirtualMemory::AllocateAligned(over_size, kSlabSize, false, "over-slab");
    assert(over != nullptr);
    assert(memalign_calls == before_calls + 1);
    assert(last_extent == static_cast<size_t>(over_size));
    assert(over->size() == over_size);
    delete over;
    assert(allocations.empty());
  }
  {
    // 11. Bounded multithreaded stress mixing 260 KiB, 512 KiB, and 768 KiB.
    const intptr_t mix_sizes[] = {260 * 1024, kSlabSize, 768 * 1024};
    std::vector<std::thread> workers;
    for (int t = 0; t < 4; ++t) {
      workers.emplace_back([t, &mix_sizes] {
        for (int iter = 0; iter < 64; ++iter) {
          const int count = (iter % 3) + 1;
          std::vector<VirtualMemory*> local;
          for (int k = 0; k < count; ++k) {
            const intptr_t sz = mix_sizes[(t + iter + k) % 3];
            auto* page = VirtualMemory::AllocateAligned(sz, kSlabSize, false, "mt-mix");
            assert(page != nullptr);
            auto* bytes = static_cast<uint8_t*>(page->address());
            assert(bytes[0] == 0 && bytes[sz - 1] == 0);
            bytes[0] = static_cast<uint8_t>(t);
            bytes[sz - 1] = static_cast<uint8_t>(iter);
            if ((iter + k) % 4 == 0) page->Truncate(4096);
            local.push_back(page);
          }
          for (auto* page : local) delete page;
        }
      });
    }
    for (auto& worker : workers) worker.join();
    assert(allocations.empty());
  }
}

int main() {
  using namespace dart;
  VirtualMemory::Init();
  assert(VirtualMemory::PageSize() == 4096);
  for (int i = 0; i < 128; i++) {
    auto* adjacent = VirtualMemory::Allocate(4096, false, "adjacent");
    memset(adjacent->address(), 0x39, 4096);
    auto* memory = VirtualMemory::AllocateAligned(12288, 65536, false, "aligned");
    assert(memory && memory->start() % 65536 == 0 && memory->size() == 12288);
    void* original = last_allocation;
    size_t extent = last_extent;
    assert(extent >= 12288);
    for (int n = 0; n < 12288; n++) assert(static_cast<char*>(memory->address())[n] == 0);
    memory->Truncate(i % 2 ? 0 : 4096);
    delete memory;
    assert(allocations.count(original) == 0);
    assert(protections.empty());  // Entire original extent was already RW.
    for (int n = 0; n < 4096; n++) assert(static_cast<char*>(adjacent->address())[n] == 0x39);
    delete adjacent;
    assert(allocations.empty());
  }
  auto* ordinary = VirtualMemory::Allocate(12288, false, "truncate-whole");
  ordinary->Truncate(4096);
  ordinary->Protect(VirtualMemory::kReadOnly);
  delete ordinary;
  assert(allocations.empty());  // Wrapper validated RW across the original extent.
  alignas(4096) static char image[8192];
  int before_free = releases;
  auto before_protect = protections.size();
  auto* wrapper = VirtualMemory::ForImagePage(image, sizeof(image));
  assert(!wrapper->vm_owns_region());
  delete wrapper;
  assert(releases == before_free && protections.size() == before_protect);
  fail_allocation = true;
  assert(VirtualMemory::Allocate(4096, false, "oom") == nullptr);
  fail_allocation = false;
  // Reclamation is a hint: it must not unmap or overwrite live heap/image data.
  image[0] = 42;
  VirtualMemory::DontNeed(image, sizeof(image));
  assert(image[0] == 42 && protections.size() == before_protect);
  FLAG_write_protect_code = false;
  auto* writable_code = VirtualMemory::Allocate(4096, true, "rwx");
  assert(protections.back().mode == 7 && protections.back().process);
  // Hardware regression: freeing process-protected code must restore RW via
  // the process service before libc may reuse the complete original extent.
  delete writable_code;
  assert(protections.back().process && protections.back().mode == MEMPERM_READWRITE);
  FLAG_write_protect_code = true;
  auto before_code = protections.size();
  auto* code = VirtualMemory::Allocate(8192, true, "code");
  assert(protections.size() == before_code);  // Starts RW with write protection enabled.
  cache_ready = false;
  code->WriteProtectCode();
  assert(protections.back().process);
  assert(protections.back().mode == (MEMPERM_READ | MEMPERM_EXECUTE));
  assert(duplicates == closes && duplicates > 0);
  VirtualMemory::Protect(reinterpret_cast<void*>(code->start() + 17), 4096,
                         VirtualMemory::kReadOnly);
  assert(protections.back().address == static_cast<u32>(code->start() + 4096));
  assert(protections.back().size == 4096);
  assert(page_permissions.at(static_cast<u32>(code->start())) == MEMPERM_READ);
  assert(page_permissions.at(static_cast<u32>(code->start() + 4096)) == MEMPERM_READ);
  for (auto mode : {VirtualMemory::kNoAccess, VirtualMemory::kReadOnly,
                    VirtualMemory::kReadWrite, VirtualMemory::kReadExecute,
                    VirtualMemory::kReadWriteExecute}) {
    code->Protect(mode);
    auto actual = protections.back().mode;
    assert(actual == (mode == VirtualMemory::kNoAccess ? 0u :
                     mode == VirtualMemory::kReadOnly ? 1u :
                     mode == VirtualMemory::kReadWrite ? 3u :
                     mode == VirtualMemory::kReadExecute ? 5u : 7u));
  }
  auto unchanged = protections.size();
  auto unchanged_cache = cache_calls;
  code->Protect(VirtualMemory::kReadWriteExecute);
  assert(protections.size() == unchanged);  // Cache publication still runs.
  assert(cache_calls == unchanged_cache + 1);
  for (const char* error : {"protect", "duplicate", "execute", "close",
                            "query", "unmapped", "bad-query-range"}) {
    failure.clear();
    code->Protect(VirtualMemory::kReadWrite);
    failure = error;
    bool returned = false;
    try {
      code->Protect(failure == "protect" ? VirtualMemory::kReadOnly
                                         : VirtualMemory::kReadExecute);
      returned = true;  // Caller could execute if this wrongly succeeds.
    } catch (const std::runtime_error& error) {
      assert(strstr(error.what(), "CTR") != nullptr);
    }
    assert(!returned);
  }
  failure.clear();
  int before_cache = cache_calls;
  CtrFlushICache(code->start(), 8);
  assert(cache_calls == before_cache + 1);
  CtrFlushICache(code->start(), 0);
  assert(cache_calls == before_cache + 1);
  char* zero_error = nullptr;
  assert(CtrTryFlushICache(code->start(), 0, &zero_error));
  assert(zero_error == nullptr && cache_calls == before_cache + 1);
  struct LumaCase {
    const char* failure_mode;
    s64 version;
    bool expected_ok;
  };
  const LumaCase luma_cases[] = {
      {"detect", 0x0d050000, false},
      {"no-extension", 0x0d050000, false},
      {"", 0x08010100, false},
      {"", 0x08ffffff, false},
      {"", 0x0000000109000000LL, false},
      {"", -1LL, false},
      {"", 0x09000000, true},
      {"", 0x0d050000, true},
  };
  for (const auto& tc : luma_cases) {
    failure = tc.failure_mode;
    mock_luma_version = tc.version;
    assert(DartCtrHasLumaExecSupport() == tc.expected_ok);
    if (!tc.expected_ok) {
      int before = cache_calls;
      char* err = nullptr;
      assert(CtrTryFlushICache(code->start(), 0, &err));
      assert(err == nullptr && cache_calls == before);
      assert(!CtrTryFlushICache(code->start(), 8, &err));
      assert(err != nullptr);
      assert(strstr(err, "CTR") != nullptr);
      assert(strstr(err, "Luma3DS 9.0+") != nullptr);
      free(err);
      assert(!CtrTryFlushICache(code->start(), 8, nullptr));
      bool returned = false;
      try {
        CtrFlushICache(code->start(), 8);
        returned = true;
      } catch (const std::runtime_error&) {
      }
      assert(!returned);
      assert(cache_calls == before);
    } else {
      int before = cache_calls;
      char* err = nullptr;
      assert(CtrTryFlushICache(code->start(), 8, &err));
      assert(err == nullptr && cache_calls == before + 1);
    }
  }
  for (const auto& guard : {LumaCase{"", 0x08010100, false},
                            LumaCase{"no-extension", 0x0d050000, false}}) {
    failure = guard.failure_mode;
    mock_luma_version = guard.version;
    auto before_permissions = protections.size();
    bool published = false;
    try {
      code->WriteProtectCode();
      published = true;
    } catch (const std::runtime_error&) {
    }
    assert(!published && protections.size() == before_permissions);
  }
  failure.clear();
  mock_luma_version = 0x0d050000;
  code->WriteProtectCode();  // Restoration must require an actual RX-to-RW change.
  pid_t child = fork();
  assert(child >= 0);
  if (child == 0) {
    failure = "protect";
    releases_before_death = releases;
    std::set_terminate([] {
      assert(allocations.size() == 1 && releases == releases_before_death);
      _Exit(71);
    });
    delete code;  // The noexcept destructor must stop before free on failure.
    _Exit(72);
  }
  int status;
  assert(waitpid(child, &status, 0) == child);
  assert(WIFEXITED(status) && WEXITSTATUS(status) == 71);
  delete code;
  assert(allocations.empty());
  RunSlabTests();
  VirtualMemory::Cleanup();
  puts("CTR memory adapter: 128 allocation cycles, images, protection/cache errors passed (host only)");
}
