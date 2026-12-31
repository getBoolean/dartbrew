#include "loader.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/stat.h>

#if defined(__3DS__)
#include <malloc.h>
#include "ctr/runtime_hooks.h"
#endif

// Weak empty defaults overridden by generated exports.S when an app has
// statically exported native symbols.
extern "C" {
extern __attribute__((weak)) const CtrExportedSymbol ctr_exported_symbols[] = {
    {nullptr, nullptr},
};
extern __attribute__((weak)) const size_t ctr_exported_symbol_count = 0;
}

namespace ctr {
namespace {

constexpr uint32_t kPtLoad = 1u;
constexpr uint32_t kPtDynamic = 2u;
constexpr uint32_t kPtTls = 7u;

constexpr uint32_t kPfX = 1u;
constexpr uint32_t kPfW = 2u;

constexpr uint16_t kEtDyn = 3u;
constexpr uint16_t kEmArm = 40u;
constexpr uint32_t kEfArmAbiFloatHard = 0x400u;

constexpr uint16_t kShnUndef = 0u;
constexpr uint16_t kShnAbs = 0xfff1u;
constexpr uint16_t kShnCommon = 0xfff2u;

constexpr uint8_t kStbGlobal = 1u;
constexpr uint8_t kStbWeak = 2u;
constexpr uint8_t kStvDefault = 0u;
constexpr uint8_t kStvProtected = 3u;

constexpr uint32_t kDtNull = 0u;
constexpr uint32_t kDtNeeded = 1u;
constexpr uint32_t kDtPltRelSz = 2u;
constexpr uint32_t kDtHash = 4u;
constexpr uint32_t kDtStrTab = 5u;
constexpr uint32_t kDtSymTab = 6u;
constexpr uint32_t kDtRela = 7u;
constexpr uint32_t kDtStrSz = 10u;
constexpr uint32_t kDtSymEnt = 11u;
constexpr uint32_t kDtInit = 12u;
constexpr uint32_t kDtFini = 13u;
constexpr uint32_t kDtRel = 17u;
constexpr uint32_t kDtRelSz = 18u;
constexpr uint32_t kDtRelEnt = 19u;
constexpr uint32_t kDtPltRel = 20u;
constexpr uint32_t kDtTextRel = 22u;
constexpr uint32_t kDtJmpRel = 23u;
constexpr uint32_t kDtInitArray = 25u;
constexpr uint32_t kDtFiniArray = 26u;
constexpr uint32_t kDtInitArraySz = 27u;
constexpr uint32_t kDtFiniArraySz = 28u;
constexpr uint32_t kDtFlags = 30u;
constexpr uint32_t kDtGnuHash = 0x6ffffef5u;

constexpr uint32_t kDfTextRel = 0x4u;

constexpr uint32_t kRArmNone = 0u;
constexpr uint32_t kRArmAbs32 = 2u;
constexpr uint32_t kRArmTlsDesc = 13u;
constexpr uint32_t kRArmTlsDtpMod32 = 17u;
constexpr uint32_t kRArmTlsDtpOff32 = 18u;
constexpr uint32_t kRArmTlsTpOff32 = 19u;
constexpr uint32_t kRArmGlobDat = 21u;
constexpr uint32_t kRArmJumpSlot = 22u;
constexpr uint32_t kRArmRelative = 23u;

char* VAllocError(const char* format, va_list args) {
  char stack_buf[512];
  va_list copy;
  va_copy(copy, args);
  int needed = std::vsnprintf(stack_buf, sizeof(stack_buf), format, copy);
  va_end(copy);
  if (needed < 0) needed = 0;
  size_t length = static_cast<size_t>(needed);
  char* result = static_cast<char*>(std::malloc(length + 1));
  if (result == nullptr) return nullptr;
  if (length < sizeof(stack_buf)) {
    std::memcpy(result, stack_buf, length + 1);
  } else {
    std::vsnprintf(result, length + 1, format, args);
  }
  return result;
}

char* AllocError(const char* format, ...) {
  va_list args;
  va_start(args, format);
  char* result = VAllocError(format, args);
  va_end(args);
  return result;
}

void SetError(char** out, const char* format, ...) {
  if (out == nullptr) return;
  va_list args;
  va_start(args, format);
  *out = VAllocError(format, args);
  va_end(args);
}

uint32_t ReadU32(const uint8_t* p) {
  uint32_t value = 0;
  std::memcpy(&value, p, sizeof(value));
  return value;
}

uint16_t ReadU16(const uint8_t* p) {
  uint16_t value = 0;
  std::memcpy(&value, p, sizeof(value));
  return value;
}

void WriteU32(uint8_t* p, uint32_t value) {
  std::memcpy(p, &value, sizeof(value));
}

uint32_t RoundDownPage(uint32_t value) {
  return value & ~static_cast<uint32_t>(DynamicLibraryLoader::kPageSize - 1u);
}

bool RoundUpPage(uint32_t value, uint32_t* out) {
  constexpr uint32_t kMask =
      static_cast<uint32_t>(DynamicLibraryLoader::kPageSize - 1u);
  if (value > UINT32_MAX - kMask) return false;
  *out = (value + kMask) & ~kMask;
  return true;
}

const char* RelocationName(uint32_t type) {
  switch (type) {
    case kRArmNone: return "R_ARM_NONE";
    case kRArmAbs32: return "R_ARM_ABS32";
    case 3u: return "R_ARM_REL32";
    case kRArmTlsDesc: return "R_ARM_TLS_DESC";
    case kRArmTlsDtpMod32: return "R_ARM_TLS_DTPMOD32";
    case kRArmTlsDtpOff32: return "R_ARM_TLS_DTPOFF32";
    case kRArmTlsTpOff32: return "R_ARM_TLS_TPOFF32";
    case 20u: return "R_ARM_COPY";
    case kRArmGlobDat: return "R_ARM_GLOB_DAT";
    case kRArmJumpSlot: return "R_ARM_JUMP_SLOT";
    case kRArmRelative: return "R_ARM_RELATIVE";
    case 160u: return "R_ARM_IRELATIVE";
    default: return "R_ARM_(unnamed)";
  }
}

constexpr size_t kMaxSymbolDisplayLen = 128u;
constexpr size_t kMaxMissingImportBytes = 2048u;

std::string TruncateSymbolName(const char* name, size_t max_source_len) {
  if (name == nullptr) return "(null)";
  const size_t limit =
      max_source_len < kMaxSymbolDisplayLen ? max_source_len : kMaxSymbolDisplayLen;
  const size_t len = strnlen(name, limit);
  std::string out(name, len);
  if (len == kMaxSymbolDisplayLen &&
      max_source_len > kMaxSymbolDisplayLen &&
      name[len] != '\0') {
    out += "...";
  }
  return out;
}

bool IsTlsRelocation(uint32_t type) {
  return type == kRArmTlsDesc || type == kRArmTlsDtpMod32 ||
         type == kRArmTlsDtpOff32 || type == kRArmTlsTpOff32;
}

bool ToImageOffset(uint32_t min_vaddr,
                   uint32_t span,
                   uint32_t vaddr,
                   uint32_t size,
                   uint32_t* out) {
  if (vaddr < min_vaddr) return false;
  uint32_t off = vaddr - min_vaddr;
  if (off > span || size > span - off) return false;
  *out = off;
  return true;
}

bool CountGnuHashSymbols(const uint8_t* image,
                         uint32_t span,
                         uint32_t gnu_hash_off,
                         uint32_t* out_nsyms) {
  if (gnu_hash_off > span || span - gnu_hash_off < 16u) return false;
  const uint32_t nbuckets = ReadU32(image + gnu_hash_off);
  const uint32_t symoffset = ReadU32(image + gnu_hash_off + 4u);
  const uint32_t bloom_size = ReadU32(image + gnu_hash_off + 8u);
  if (nbuckets == 0u || bloom_size == 0u) return false;
  const uint64_t buckets_off =
      static_cast<uint64_t>(gnu_hash_off) + 16u +
      static_cast<uint64_t>(bloom_size) * 4u;
  const uint64_t chains_off =
      buckets_off + static_cast<uint64_t>(nbuckets) * 4u;
  if (chains_off > span) return false;

  uint32_t max_sym = 0u;
  for (uint32_t i = 0; i < nbuckets; ++i) {
    const uint32_t bucket =
        ReadU32(image + static_cast<uint32_t>(buckets_off) + i * 4u);
    if (bucket > max_sym) max_sym = bucket;
  }
  if (max_sym < symoffset) {
    *out_nsyms = symoffset;
    return true;
  }
  uint32_t idx = max_sym;
  while (true) {
    const uint64_t entry_off =
        chains_off + static_cast<uint64_t>(idx - symoffset) * 4u;
    if (entry_off + 4u > span) return false;
    const uint32_t chain = ReadU32(image + static_cast<uint32_t>(entry_off));
    if (idx == UINT32_MAX) return false;
    ++idx;
    if ((chain & 1u) != 0u) break;
  }
  *out_nsyms = idx;
  return true;
}

bool HasAbsolutePrefix(const std::string& path) {
  return (!path.empty() && path[0] == '/') ||
         path.rfind("sdmc:/", 0) == 0 ||
         path.rfind("romfs:/", 0) == 0;
}

bool ValidateRelativeLibraryPath(const std::string& path, char** error) {
  if (path.empty()) {
    SetError(error, "shared library path must not be empty");
    return false;
  }
  if (path.find(':') != std::string::npos ||
      path.find('\\') != std::string::npos) {
    SetError(error, "invalid shared library path '%s'", path.c_str());
    return false;
  }
  size_t pos = 0;
  while (pos <= path.size()) {
    size_t slash = path.find('/', pos);
    std::string seg = slash == std::string::npos
                          ? path.substr(pos)
                          : path.substr(pos, slash - pos);
    if (seg.empty() || seg == "." || seg == "..") {
      SetError(error, "invalid path segment in shared library path '%s'",
               path.c_str());
      return false;
    }
    if (slash == std::string::npos) break;
    pos = slash + 1;
  }
  return true;
}

std::string JoinPath(const std::string& base, const std::string& rel) {
  if (base.empty()) return rel;
  if (base.back() == '/') return base + rel;
  return base + "/" + rel;
}

std::string DirnameOf(const std::string& path) {
  const size_t pos = path.rfind('/');
  if (pos == std::string::npos) return std::string();
  if (pos == 0u) return "/";
  if (path[pos - 1u] == ':') return path.substr(0u, pos + 1u);
  return path.substr(0u, pos);
}

bool ValidateNeededSoname(const char* name,
                          size_t max_len,
                          std::string* out,
                          char** error) {
  if (name == nullptr) {
    SetError(error, "DT_NEEDED soname must not be null");
    return false;
  }
  const size_t len = strnlen(name, max_len);
  if (len == 0u || len >= max_len || len > 255u) {
    SetError(error, "DT_NEEDED soname has invalid length (%zu)", len);
    return false;
  }
  for (size_t i = 0; i < len; ++i) {
    const unsigned char c = static_cast<unsigned char>(name[i]);
    if (c == '/' || c == '\\' || c == ':' || c < 0x20u || c == 0x7fu) {
      SetError(error, "DT_NEEDED soname contains forbidden character");
      return false;
    }
  }
  std::string candidate(name, len);
  if (candidate == "." || candidate == ".." ||
      candidate.find("..") != std::string::npos) {
    SetError(error, "invalid DT_NEEDED soname '%s'", candidate.c_str());
    return false;
  }
  *out = std::move(candidate);
  return true;
}

void AppendUnique(std::vector<std::string>* list, const std::string& value) {
  if (std::find(list->begin(), list->end(), value) == list->end()) {
    list->push_back(value);
  }
}

bool ProbeRegularFile(const std::string& path,
                      bool* out_not_found,
                      char** error) {
  *out_not_found = false;
  struct stat st = {};
  if (stat(path.c_str(), &st) != 0) {
    if (errno == ENOENT || errno == ENOTDIR) {
      *out_not_found = true;
      return false;
    }
    SetError(error, "cannot stat '%s': %s", path.c_str(), std::strerror(errno));
    return false;
  }
  if (!S_ISREG(st.st_mode)) {
    SetError(error, "'%s' is not a regular file", path.c_str());
    return false;
  }
  if (st.st_size <= 0 ||
      static_cast<uint64_t>(st.st_size) >
          DynamicLibraryLoader::kMaxSharedObjectBytes) {
    SetError(error, "'%s' size (%lld bytes) is out of allowed bounds",
             path.c_str(), static_cast<long long>(st.st_size));
    return false;
  }
  return true;
}

bool ReadRegularFileBytes(const std::string& path,
                          std::vector<uint8_t>* out,
                          bool* out_not_found,
                          char** error) {
  *out_not_found = false;
  out->clear();
  FILE* file = std::fopen(path.c_str(), "rb");
  if (file == nullptr) {
    if (errno == ENOENT || errno == ENOTDIR) {
      *out_not_found = true;
      return false;
    }
    SetError(error, "cannot open '%s': %s", path.c_str(), std::strerror(errno));
    return false;
  }
  struct stat st = {};
  if (fstat(fileno(file), &st) != 0) {
    const int err = errno;
    std::fclose(file);
    if (err == ENOENT || err == ENOTDIR) {
      *out_not_found = true;
      return false;
    }
    SetError(error, "cannot stat '%s': %s", path.c_str(), std::strerror(err));
    return false;
  }
  if (!S_ISREG(st.st_mode)) {
    std::fclose(file);
    SetError(error, "'%s' is not a regular file", path.c_str());
    return false;
  }
  if (st.st_size <= 0 ||
      static_cast<uint64_t>(st.st_size) >
          DynamicLibraryLoader::kMaxSharedObjectBytes) {
    std::fclose(file);
    SetError(error, "'%s' size (%lld bytes) is out of allowed bounds",
             path.c_str(), static_cast<long long>(st.st_size));
    return false;
  }
  const size_t size = static_cast<size_t>(st.st_size);
  out->resize(size);
  errno = 0;
  const size_t nread = std::fread(out->data(), 1, size, file);
  const bool had_io_error = std::ferror(file) != 0;
  const int read_errno = errno;
  if (nread != size) {
    std::fclose(file);
    out->clear();
    SetError(error, "short read on '%s' (%zu of %zu bytes): %s", path.c_str(),
             nread, size,
             had_io_error ? std::strerror(read_errno) : "unexpected EOF");
    return false;
  }
  errno = 0;
  const int extra = std::fgetc(file);
  const bool had_eof_error = std::ferror(file) != 0;
  const int eof_errno = errno;
  std::fclose(file);
  if (extra != EOF || had_eof_error) {
    out->clear();
    if (had_eof_error) {
      SetError(error, "error verifying EOF on '%s': %s", path.c_str(),
               std::strerror(eof_errno));
    } else {
      SetError(error, "'%s' grew while being read (expected %zu bytes)",
               path.c_str(), size);
    }
    return false;
  }
  return true;
}

#if defined(__3DS__)
bool CtrHasExecSupport(void*) { return DartCtrHasLumaExecSupport(); }

void* CtrAllocAligned(void*, size_t alignment, size_t size) {
  return memalign(alignment, size);
}

void CtrFreeAligned(void*, void* ptr, size_t) { std::free(ptr); }

bool CtrProtect(void*,
                void* address,
                size_t size,
                bool writable,
                bool executable,
                char** error) {
  return DartCtrProtectMemory(address, size, writable, executable, error);
}

void CtrRunFn(void*, uint32_t address) {
  auto fn = reinterpret_cast<void (*)()>(static_cast<uintptr_t>(address));
  fn();
}
#else
bool HostHasExecSupport(void*) { return false; }
void* HostAllocAligned(void*, size_t, size_t) { return nullptr; }
void HostFreeAligned(void*, void*, size_t) {}
bool HostProtect(void*, void*, size_t, bool, bool, char** error) {
  SetError(error, "CTR executable memory is unavailable on host");
  return false;
}
void HostRunFn(void*, uint32_t) {}
#endif

std::atomic<DynamicLibraryLoader*> g_active_loader{nullptr};

#if defined(__3DS__)
void* HookLoad(const char* library_path, char** error) {
  DynamicLibraryLoader* loader =
      g_active_loader.load(std::memory_order_acquire);
  if (loader == nullptr) {
    SetError(error, "CTR dynamic library loader is not active");
    return nullptr;
  }
  return loader->Open(library_path, error);
}

void* HookResolve(void* library_handle, const char* symbol, char** error) {
  DynamicLibraryLoader* loader =
      g_active_loader.load(std::memory_order_acquire);
  if (loader == nullptr) {
    SetError(error, "CTR dynamic library loader is not active");
    return nullptr;
  }
  return loader->Resolve(library_handle, symbol, error);
}

void HookUnload(void* library_handle, char** error) {
  DynamicLibraryLoader* loader =
      g_active_loader.load(std::memory_order_acquire);
  if (loader == nullptr) {
    SetError(error, "CTR dynamic library loader is not active");
    return;
  }
  loader->Unload(library_handle, error);
}
#endif  // defined(__3DS__)

}  // namespace

ExecutableMemoryOps DefaultExecutableMemoryOps() {
#if defined(__3DS__)
  return ExecutableMemoryOps{CtrHasExecSupport, CtrAllocAligned, CtrFreeAligned,
                             CtrProtect,        CtrRunFn,        CtrRunFn,
                             nullptr,           nullptr};
#else
  return ExecutableMemoryOps{HostHasExecSupport, HostAllocAligned,
                             HostFreeAligned,    HostProtect,
                             HostRunFn,          HostRunFn,
                             nullptr,            nullptr};
#endif
}

void* LookupExportedSymbol(const CtrExportedSymbol* table,
                           size_t count,
                           const char* name) {
  if (table == nullptr || count == 0 || name == nullptr || name[0] == '\0') {
    return nullptr;
  }
  size_t lo = 0;
  size_t hi = count;
  while (lo < hi) {
    const size_t mid = lo + (hi - lo) / 2;
    const char* candidate = table[mid].name;
    if (candidate == nullptr) return nullptr;
    const int cmp = std::strcmp(candidate, name);
    if (cmp == 0) return table[mid].address;
    if (cmp < 0) lo = mid + 1;
    else hi = mid;
  }
  return nullptr;
}

// A pure Dart app has no exports.S. Keep the process allocator and standard
// output available to FFI in that case too. Explicit application symbols take
// precedence. A lookup on a named library still searches only that library.
static void* ResolveProcessSymbol(const DynamicLibraryLoader::Config& config,
                                  const char* name) {
  if (void* address =
          LookupExportedSymbol(config.exports, config.export_count, name)) {
    return address;
  }
  static const CtrExportedSymbol baseline[] = {
      {"calloc", reinterpret_cast<void*>(std::calloc)},
      {"fflush", reinterpret_cast<void*>(std::fflush)},
      {"free", reinterpret_cast<void*>(std::free)},
      {"malloc", reinterpret_cast<void*>(std::malloc)},
      {"printf", reinterpret_cast<void*>(std::printf)},
      {"putchar", reinterpret_cast<void*>(std::putchar)},
      {"puts", reinterpret_cast<void*>(std::puts)},
      {"realloc", reinterpret_cast<void*>(std::realloc)},
  };
  return LookupExportedSymbol(baseline, sizeof(baseline) / sizeof(baseline[0]),
                              name);
}

DynamicLibraryLoader::DynamicLibraryLoader(Config config)
    : config_(std::move(config)) {}

DynamicLibraryLoader::~DynamicLibraryLoader() { UnloadAll(); }

bool DynamicLibraryLoader::BuildSearchPaths(const char* library_path,
                                            std::vector<std::string>* out_paths,
                                            char** error,
                                            const std::string& parent_dir) const {
  out_paths->clear();
  if (library_path == nullptr || library_path[0] == '\0') {
    SetError(error, "shared library path must not be empty");
    return false;
  }
  const std::string raw(library_path);
  if (HasAbsolutePrefix(raw)) {
    out_paths->push_back(raw);
    return true;
  }
  if (!ValidateRelativeLibraryPath(raw, error)) return false;
  const bool has_lib_prefix = raw.rfind("lib/", 0) == 0;
  if (!parent_dir.empty()) {
    AppendUnique(out_paths, JoinPath(parent_dir, raw));
  }
  AppendUnique(out_paths, raw);
  if (!config_.app_dir.empty()) {
    AppendUnique(out_paths, JoinPath(config_.app_dir, raw));
    if (!has_lib_prefix) {
      AppendUnique(out_paths, JoinPath(JoinPath(config_.app_dir, "lib"), raw));
    }
  }
  if (!config_.fixture.empty()) {
    AppendUnique(out_paths, has_lib_prefix
                                ? "sdmc:/3ds/" + config_.fixture + "/" + raw
                                : "sdmc:/3ds/" + config_.fixture + "/lib/" + raw);
  }
  if (config_.has_romfs) {
    AppendUnique(out_paths,
                 has_lib_prefix ? "romfs:/" + raw : "romfs:/lib/" + raw);
  }
  return true;
}

void* DynamicLibraryLoader::Open(const char* library_path, char** error) {
  std::vector<std::string> active_keys;
  return OpenInternal(library_path, std::string(), &active_keys, error);
}

void* DynamicLibraryLoader::OpenInternal(
    const char* library_path,
    const std::string& parent_dir,
    std::vector<std::string>* active_keys,
    char** error) {
  if (!config_.memory_ops.has_exec_support(config_.memory_ops.ctx)) {
    SetError(error,
             "DynamicLibrary.open requires Luma3DS executable memory support "
             "on CTR");
    return nullptr;
  }
  std::vector<std::string> candidates;
  if (!BuildSearchPaths(library_path, &candidates, error, parent_dir)) {
    return nullptr;
  }

  std::string chosen_path;
  for (const auto& candidate : candidates) {
    bool not_found = false;
    char* io_error = nullptr;
    if (ProbeRegularFile(candidate, &not_found, &io_error)) {
      chosen_path = candidate;
      break;
    }
    if (!not_found) {
      if (error != nullptr) *error = io_error;
      else std::free(io_error);
      return nullptr;
    }
    std::free(io_error);
  }

  auto set_not_found_error = [&]() {
    std::string searched;
    for (size_t i = 0; i < candidates.size(); ++i) {
      if (i > 0) searched += ", ";
      searched += candidates[i];
    }
    SetError(error, "shared library '%s' not found (searched: %s)",
             library_path, searched.c_str());
  };

  if (chosen_path.empty()) {
    set_not_found_error();
    return nullptr;
  }

  if (std::find(active_keys->begin(), active_keys->end(), chosen_path) !=
      active_keys->end()) {
    SetError(error, "cyclic shared library dependency involving '%s'",
             chosen_path.c_str());
    return nullptr;
  }
  if (active_keys->size() >= kMaxLoadDepth) {
    SetError(error, "shared library dependency depth exceeds limit (%zu)",
             kMaxLoadDepth);
    return nullptr;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (Module* existing : modules_) {
      if (existing->key == chosen_path) {
        existing->ref_count++;
        return existing;
      }
    }
  }

  std::vector<uint8_t> bytes;
  bool not_found = false;
  char* io_error = nullptr;
  if (!ReadRegularFileBytes(chosen_path, &bytes, &not_found, &io_error)) {
    if (not_found) {
      std::free(io_error);
      set_not_found_error();
    } else if (error != nullptr) {
      *error = io_error;
    } else {
      std::free(io_error);
    }
    return nullptr;
  }

  return LoadFromBytesInternal(chosen_path, bytes.data(), bytes.size(),
                               active_keys, &bytes, error);
}

void* DynamicLibraryLoader::LoadFromBytes(const std::string& canonical_key,
                                          const uint8_t* bytes,
                                          size_t size,
                                          char** error) {
  std::vector<std::string> active_keys;
  return LoadFromBytesInternal(canonical_key, bytes, size, &active_keys,
                               /*owned_bytes=*/nullptr, error);
}

void* DynamicLibraryLoader::LoadFromBytesInternal(
    const std::string& canonical_key,
    const uint8_t* bytes,
    size_t size,
    std::vector<std::string>* active_keys,
    std::vector<uint8_t>* owned_bytes,
    char** error) {
  if (!config_.memory_ops.has_exec_support(config_.memory_ops.ctx)) {
    SetError(error,
             "DynamicLibrary.open requires Luma3DS executable memory support "
             "on CTR");
    return nullptr;
  }
  if (std::find(active_keys->begin(), active_keys->end(), canonical_key) !=
      active_keys->end()) {
    SetError(error, "cyclic shared library dependency involving '%s'",
             canonical_key.c_str());
    return nullptr;
  }
  if (active_keys->size() >= kMaxLoadDepth) {
    SetError(error, "shared library dependency depth exceeds limit (%zu)",
             kMaxLoadDepth);
    return nullptr;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (Module* existing : modules_) {
      if (existing->key == canonical_key) {
        existing->ref_count++;
        return existing;
      }
    }
  }

  if (bytes == nullptr || size < 52u || size > kMaxSharedObjectBytes) {
    SetError(error, "invalid ELF size (%zu bytes)", size);
    return nullptr;
  }
  if (std::memcmp(bytes, "\x7f""ELF", 4) != 0) {
    SetError(error, "not an ELF file");
    return nullptr;
  }
  if (bytes[4] != 1u || bytes[5] != 1u) {
    SetError(error, "not an ELF32 little-endian object");
    return nullptr;
  }
  const uint16_t e_type = ReadU16(bytes + 16u);
  if (e_type != kEtDyn) {
    SetError(error, "ELF type %u is not ET_DYN", e_type);
    return nullptr;
  }
  const uint16_t e_machine = ReadU16(bytes + 18u);
  if (e_machine != kEmArm) {
    SetError(error, "ELF machine %u is not EM_ARM", e_machine);
    return nullptr;
  }
  const uint32_t e_flags = ReadU32(bytes + 36u);
  if ((e_flags & kEfArmAbiFloatHard) == 0u) {
    SetError(error, "ELF object is not hard-float EABI (flags=0x%08x)",
             e_flags);
    return nullptr;
  }
  const uint32_t e_phoff = ReadU32(bytes + 28u);
  const uint16_t e_phentsize = ReadU16(bytes + 42u);
  const uint16_t e_phnum = ReadU16(bytes + 44u);
  if (e_phentsize != 32u || e_phnum == 0u || e_phnum > 64u ||
      e_phoff > size || (size - e_phoff) / 32u < e_phnum) {
    SetError(error, "ELF program headers out of bounds");
    return nullptr;
  }

  // Pass 1: inspect program headers, reject PT_TLS and W+X segments, compute
  // virtual address span.
  uint32_t lo_vaddr = UINT32_MAX;
  uint32_t hi_vaddr = 0u;
  bool has_load = false;
  bool has_dynamic = false;
  uint32_t dynamic_vaddr = 0u;
  uint32_t dynamic_filesz = 0u;
  for (uint32_t i = 0; i < e_phnum; ++i) {
    const uint8_t* ph = bytes + e_phoff + i * 32u;
    const uint32_t type = ReadU32(ph);
    const uint32_t offset = ReadU32(ph + 4u);
    const uint32_t vaddr = ReadU32(ph + 8u);
    const uint32_t filesz = ReadU32(ph + 16u);
    const uint32_t memsz = ReadU32(ph + 20u);
    const uint32_t flags = ReadU32(ph + 24u);
    if (type == kPtTls) {
      SetError(error,
               "thread-local storage (PT_TLS) is not supported in CTR shared "
               "libraries");
      return nullptr;
    }
    if (type == kPtDynamic) {
      has_dynamic = true;
      dynamic_vaddr = vaddr;
      dynamic_filesz = filesz;
      continue;
    }
    if (type != kPtLoad) continue;
    if (memsz == 0u || filesz > memsz || offset > size ||
        filesz > size - offset || vaddr > UINT32_MAX - memsz) {
      SetError(error, "PT_LOAD segment %u has invalid bounds", i);
      return nullptr;
    }
    if ((flags & kPfW) != 0u && (flags & kPfX) != 0u) {
      SetError(error, "PT_LOAD segment %u is both writable and executable", i);
      return nullptr;
    }
    has_load = true;
    if (vaddr < lo_vaddr) lo_vaddr = vaddr;
    if (vaddr + memsz > hi_vaddr) hi_vaddr = vaddr + memsz;
  }
  if (!has_load || !has_dynamic) {
    SetError(error, !has_load ? "ELF has no PT_LOAD segments"
                              : "ELF has no PT_DYNAMIC segment");
    return nullptr;
  }
  const uint32_t min_vaddr = RoundDownPage(lo_vaddr);
  uint32_t rounded_hi = 0u;
  if (!RoundUpPage(hi_vaddr, &rounded_hi) || rounded_hi <= min_vaddr) {
    SetError(error, "ELF virtual address span overflows");
    return nullptr;
  }
  const uint32_t span = rounded_hi - min_vaddr;
  if (span > kMaxSharedObjectBytes) {
    SetError(error, "ELF mapped span (%u bytes) exceeds limit", span);
    return nullptr;
  }

  // Validate non-overlapping page ranges for PT_LOAD segments before allocation.
  std::vector<Segment> segments;
  for (uint32_t i = 0; i < e_phnum; ++i) {
    const uint8_t* ph = bytes + e_phoff + i * 32u;
    if (ReadU32(ph) != kPtLoad) continue;
    const uint32_t vaddr = ReadU32(ph + 8u);
    const uint32_t memsz = ReadU32(ph + 20u);
    const uint32_t flags = ReadU32(ph + 24u);
    uint32_t dst = 0u;
    if (!ToImageOffset(min_vaddr, span, vaddr, memsz, &dst)) {
      SetError(error, "PT_LOAD segment %u out of span", i);
      return nullptr;
    }
    const uint32_t page_lo = RoundDownPage(dst);
    uint32_t page_hi = 0u;
    if (!RoundUpPage(dst + memsz, &page_hi) || page_hi > span) {
      SetError(error, "PT_LOAD segment %u page alignment overflow", i);
      return nullptr;
    }
    for (const auto& prev : segments) {
      const uint32_t prev_hi = prev.offset + prev.size;
      if (page_lo < prev_hi && prev.offset < page_hi) {
        SetError(error, "PT_LOAD segments share a 4 KiB page");
        return nullptr;
      }
    }
    segments.push_back(Segment{page_lo, page_hi - page_lo,
                               (flags & kPfW) != 0u, (flags & kPfX) != 0u});
  }

  bool bytes_reserved = false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (span > kMaxTotalSharedObjectBytes ||
        total_mapped_bytes_ > kMaxTotalSharedObjectBytes - span) {
      SetError(error,
               "total mapped shared library memory would exceed limit "
               "(%zu + %u > %zu bytes)",
               total_mapped_bytes_, span, kMaxTotalSharedObjectBytes);
      return nullptr;
    }
    total_mapped_bytes_ += span;
    bytes_reserved = true;
  }

  auto* mod = new Module();
  mod->key = canonical_key;
  mod->min_vaddr = min_vaddr;
  mod->span = span;
  mod->segments = std::move(segments);
  mod->image = static_cast<uint8_t*>(
      config_.memory_ops.alloc_aligned(config_.memory_ops.ctx, kPageSize, span));
  if (mod->image == nullptr) {
    if (bytes_reserved) {
      std::lock_guard<std::mutex> lock(mutex_);
      total_mapped_bytes_ -= span;
    }
    delete mod;
    SetError(error, "failed to allocate %u bytes for shared library", span);
    return nullptr;
  }
  mod->base = config_.memory_ops.virtual_base != nullptr
                  ? config_.memory_ops.virtual_base(config_.memory_ops.ctx,
                                                    mod->image)
                  : static_cast<uint32_t>(
                        reinterpret_cast<uintptr_t>(mod->image));
  std::memset(mod->image, 0, span);

  auto fail_and_cleanup = [&](char* own_error) -> void* {
    if (error != nullptr) *error = own_error;
    else std::free(own_error);
    auto deps = std::move(mod->dependencies);
    DestroyModule(mod, /*run_fini=*/false);
    ReleaseDependencies(std::move(deps));
    return nullptr;
  };

  for (uint32_t i = 0; i < e_phnum; ++i) {
    const uint8_t* ph = bytes + e_phoff + i * 32u;
    if (ReadU32(ph) != kPtLoad) continue;
    const uint32_t offset = ReadU32(ph + 4u);
    const uint32_t vaddr = ReadU32(ph + 8u);
    const uint32_t filesz = ReadU32(ph + 16u);
    const uint32_t memsz = ReadU32(ph + 20u);
    uint32_t dst = 0u;
    if (!ToImageOffset(min_vaddr, span, vaddr, memsz, &dst)) {
      return fail_and_cleanup(AllocError("PT_LOAD %u copy out of bounds", i));
    }
    if (filesz > 0u) {
      std::memcpy(mod->image + dst, bytes + offset, filesz);
    }
  }

  if (owned_bytes != nullptr) {
    std::vector<uint8_t>().swap(*owned_bytes);
    bytes = nullptr;
    size = 0u;
  }

  uint32_t dynamic_off = 0u;
  if (dynamic_filesz < 8u || (dynamic_filesz % 8u) != 0u ||
      !ToImageOffset(min_vaddr, span, dynamic_vaddr, dynamic_filesz,
                     &dynamic_off)) {
    return fail_and_cleanup(AllocError("PT_DYNAMIC out of bounds"));
  }

  uint32_t hash_off = 0u;
  bool have_hash = false;
  uint32_t gnu_hash_off = 0u;
  bool have_gnu_hash = false;
  uint32_t strtab_vaddr = 0u;
  uint32_t strsz = 0u;
  uint32_t symtab_vaddr = 0u;
  uint32_t syment = 16u;
  uint32_t rel_vaddr = 0u;
  uint32_t relsz = 0u;
  uint32_t relent = 8u;
  uint32_t jmprel_vaddr = 0u;
  uint32_t pltrelsz = 0u;
  uint32_t pltrel = kDtRel;
  uint32_t init_array_vaddr = 0u;
  uint32_t init_arraysz = 0u;
  uint32_t fini_array_vaddr = 0u;
  uint32_t fini_arraysz = 0u;
  std::vector<uint32_t> needed_str_offsets;

  for (uint32_t off = 0u; off + 8u <= dynamic_filesz; off += 8u) {
    const uint32_t tag = ReadU32(mod->image + dynamic_off + off);
    const uint32_t val = ReadU32(mod->image + dynamic_off + off + 4u);
    if (tag == kDtNull) break;
    switch (tag) {
      case kDtNeeded:
        if (needed_str_offsets.size() >= kMaxNeededCount) {
          return fail_and_cleanup(AllocError(
              "DT_NEEDED count exceeds limit (%zu)", kMaxNeededCount));
        }
        needed_str_offsets.push_back(val);
        break;
      case kDtHash:
        have_hash = ToImageOffset(min_vaddr, span, val, 8u, &hash_off);
        break;
      case kDtGnuHash:
        have_gnu_hash = ToImageOffset(min_vaddr, span, val, 16u, &gnu_hash_off);
        break;
      case kDtStrTab: strtab_vaddr = val; break;
      case kDtStrSz: strsz = val; break;
      case kDtSymTab: symtab_vaddr = val; break;
      case kDtSymEnt: syment = val; break;
      case kDtRel: rel_vaddr = val; break;
      case kDtRelSz: relsz = val; break;
      case kDtRelEnt: relent = val; break;
      case kDtJmpRel: jmprel_vaddr = val; break;
      case kDtPltRelSz: pltrelsz = val; break;
      case kDtPltRel: pltrel = val; break;
      case kDtInitArray: init_array_vaddr = val; break;
      case kDtInitArraySz: init_arraysz = val; break;
      case kDtFiniArray: fini_array_vaddr = val; break;
      case kDtFiniArraySz: fini_arraysz = val; break;
      case kDtInit:
        return fail_and_cleanup(
            AllocError("DT_INIT is not supported (use .init_array)"));
      case kDtFini:
        return fail_and_cleanup(
            AllocError("DT_FINI is not supported (use .fini_array)"));
      case kDtRela:
        return fail_and_cleanup(AllocError("DT_RELA is not supported on ARM"));
      case kDtTextRel:
        return fail_and_cleanup(AllocError("text relocations are not supported"));
      case kDtFlags:
        if ((val & kDfTextRel) != 0u) {
          return fail_and_cleanup(
              AllocError("text relocations (DF_TEXTREL) are not supported"));
        }
        break;
      default:
        break;
    }
  }

  if (syment != 16u || relent != 8u || pltrel != kDtRel) {
    return fail_and_cleanup(AllocError("unexpected ELF dynamic entry sizes"));
  }
  uint32_t nsyms = 0u;
  if (have_hash) {
    nsyms = ReadU32(mod->image + hash_off + 4u);
  } else if (have_gnu_hash) {
    if (!CountGnuHashSymbols(mod->image, span, gnu_hash_off, &nsyms)) {
      return fail_and_cleanup(AllocError("malformed DT_GNU_HASH table"));
    }
  } else {
    return fail_and_cleanup(
        AllocError("ELF lacks DT_HASH and DT_GNU_HASH (link with --hash-style=sysv)"));
  }
  if (nsyms == 0u || nsyms > span / 16u ||
      !ToImageOffset(min_vaddr, span, symtab_vaddr, nsyms * 16u, &mod->symtab)) {
    return fail_and_cleanup(AllocError("DT_SYMTAB out of bounds"));
  }
  mod->nsyms = nsyms;
  if (strsz == 0u ||
      !ToImageOffset(min_vaddr, span, strtab_vaddr, strsz, &mod->strtab) ||
      mod->image[mod->strtab + strsz - 1u] != '\0') {
    return fail_and_cleanup(
        AllocError("DT_STRTAB out of bounds or not NUL-terminated"));
  }
  mod->strsz = strsz;

  uint32_t rel_off = 0u;
  if (relsz != 0u) {
    if ((relsz % 8u) != 0u ||
        !ToImageOffset(min_vaddr, span, rel_vaddr, relsz, &rel_off)) {
      return fail_and_cleanup(AllocError("DT_REL out of bounds"));
    }
  }
  uint32_t jmprel_off = 0u;
  if (pltrelsz != 0u) {
    if ((pltrelsz % 8u) != 0u ||
        !ToImageOffset(min_vaddr, span, jmprel_vaddr, pltrelsz, &jmprel_off)) {
      return fail_and_cleanup(AllocError("DT_JMPREL out of bounds"));
    }
  }
  if (relsz != 0u && pltrelsz != 0u &&
      rel_off < jmprel_off + pltrelsz && jmprel_off < rel_off + relsz) {
    return fail_and_cleanup(
        AllocError("DT_REL and DT_JMPREL tables must not overlap"));
  }
  constexpr uint32_t kMaxRelocations = 65536u;
  constexpr uint32_t kMaxInitFiniEntries = 4096u;
  if ((relsz / 8u) + (pltrelsz / 8u) > kMaxRelocations) {
    return fail_and_cleanup(
        AllocError("ELF relocation count exceeds CTR loader limit"));
  }
  if (init_arraysz != 0u) {
    if ((init_arraysz % 4u) != 0u || (init_arraysz / 4u) > kMaxInitFiniEntries ||
        !ToImageOffset(min_vaddr, span, init_array_vaddr, init_arraysz,
                       &mod->init_array)) {
      return fail_and_cleanup(AllocError("DT_INIT_ARRAY out of bounds"));
    }
    mod->init_arraysz = init_arraysz;
  }
  if (fini_arraysz != 0u) {
    if ((fini_arraysz % 4u) != 0u || (fini_arraysz / 4u) > kMaxInitFiniEntries ||
        !ToImageOffset(min_vaddr, span, fini_array_vaddr, fini_arraysz,
                       &mod->fini_array)) {
      return fail_and_cleanup(AllocError("DT_FINI_ARRAY out of bounds"));
    }
    mod->fini_arraysz = fini_arraysz;
  }

  auto overlaps_writable_segment = [&](uint32_t off, uint32_t len) -> bool {
    if (len == 0u) return false;
    for (const auto& seg : mod->segments) {
      if (!seg.writable) continue;
      if (off < seg.offset + seg.size && seg.offset < off + len) {
        return true;
      }
    }
    return false;
  };

  if (overlaps_writable_segment(mod->symtab, mod->nsyms * 16u) ||
      overlaps_writable_segment(mod->strtab, mod->strsz) ||
      overlaps_writable_segment(rel_off, relsz) ||
      overlaps_writable_segment(jmprel_off, pltrelsz)) {
    return fail_and_cleanup(AllocError(
        "ELF dynamic metadata tables must not reside in writable segments"));
  }

  std::vector<std::string> needed_names;
  needed_names.reserve(needed_str_offsets.size());
  for (uint32_t name_off : needed_str_offsets) {
    if (name_off >= mod->strsz) {
      return fail_and_cleanup(AllocError(
          "DT_NEEDED string offset %u out of bounds (strsz=%u)", name_off,
          mod->strsz));
    }
    std::string soname;
    char* name_error = nullptr;
    if (!ValidateNeededSoname(
            reinterpret_cast<const char*>(mod->image + mod->strtab + name_off),
            mod->strsz - name_off, &soname, &name_error)) {
      return fail_and_cleanup(
          name_error != nullptr ? name_error
                                : AllocError("invalid DT_NEEDED soname"));
    }
    AppendUnique(&needed_names, soname);
  }

  if (!needed_names.empty()) {
    struct ActiveKeyGuard {
      std::vector<std::string>* keys;
      ActiveKeyGuard(std::vector<std::string>* k, const std::string& key)
          : keys(k) {
        keys->push_back(key);
      }
      ~ActiveKeyGuard() { keys->pop_back(); }
    } active_guard(active_keys, canonical_key);
    const std::string mod_dir = DirnameOf(canonical_key);
    mod->dependencies.reserve(needed_names.size());
    for (const std::string& soname : needed_names) {
      char* dep_error = nullptr;
      void* dep_handle =
          OpenInternal(soname.c_str(), mod_dir, active_keys, &dep_error);
      if (dep_handle == nullptr) {
        return fail_and_cleanup(
            dep_error != nullptr
                ? dep_error
                : AllocError("failed to load dependency '%s' of '%s'",
                             soname.c_str(), canonical_key.c_str()));
      }
      mod->dependencies.push_back(static_cast<Module*>(dep_handle));
    }
  }

  auto sym_name = [&](uint32_t sym_index) -> const char* {
    const uint32_t name_off = ReadU32(mod->image + mod->symtab + 16u * sym_index);
    if (name_off >= mod->strsz) return "(invalid)";
    return reinterpret_cast<const char*>(mod->image + mod->strtab + name_off);
  };
  auto sym_display = [&](uint32_t sym_index) -> std::string {
    const uint32_t name_off = ReadU32(mod->image + mod->symtab + 16u * sym_index);
    if (name_off >= mod->strsz) return "(invalid)";
    return TruncateSymbolName(
        reinterpret_cast<const char*>(mod->image + mod->strtab + name_off),
        mod->strsz - name_off);
  };

  auto in_writable_segment = [&](uint32_t off, uint32_t len) -> bool {
    for (const auto& seg : mod->segments) {
      if (!seg.writable) continue;
      if (off >= seg.offset && off <= seg.offset + seg.size &&
          len <= (seg.offset + seg.size) - off) {
        return true;
      }
    }
    return false;
  };

  auto in_exec_segment = [&](uint32_t addr) -> bool {
    if ((addr & 3u) != 0u) return false;
    const uint32_t bias = mod->base - mod->min_vaddr;
    const uint32_t vaddr = addr - bias;
    uint32_t off = 0u;
    if (!ToImageOffset(mod->min_vaddr, mod->span, vaddr, 4u, &off)) {
      return false;
    }
    for (const auto& seg : mod->segments) {
      if (seg.executable && off >= seg.offset &&
          off + 4u <= seg.offset + seg.size) {
        return true;
      }
    }
    return false;
  };

  struct RelTable {
    uint32_t off;
    uint32_t sz;
  };
  const RelTable tables[2] = {{rel_off, relsz}, {jmprel_off, pltrelsz}};

  struct PlannedReloc {
    uint32_t slot;
    uint32_t type;
    uint32_t value;
  };
  std::vector<PlannedReloc> planned_relocs;
  planned_relocs.reserve((relsz + pltrelsz) / 8u);

  // Pass 1: validate every relocation and resolve all symbols into an immutable
  // plan before mutating mod->image so Pass 2 never re-reads ELF metadata.
  constexpr size_t kMaxMissingImports = 32u;
  std::vector<std::string> missing_imports;
  size_t missing_imports_bytes = 0u;
  size_t extra_missing_imports = 0u;
  const uint32_t bias = mod->base - mod->min_vaddr;
  for (const auto& table : tables) {
    for (uint32_t i = 0; i < table.sz; i += 8u) {
      const uint8_t* entry = mod->image + table.off + i;
      const uint32_t r_offset = ReadU32(entry);
      const uint32_t r_info = ReadU32(entry + 4u);
      const uint32_t r_type = r_info & 0xffu;
      const uint32_t r_sym = r_info >> 8u;
      if (r_type == kRArmNone) continue;
      if (IsTlsRelocation(r_type)) {
        return fail_and_cleanup(AllocError(
            "thread-local storage relocation %s (type %u) is not supported in "
            "CTR shared libraries",
            RelocationName(r_type), r_type));
      }
      if (r_type != kRArmRelative && r_type != kRArmAbs32 &&
          r_type != kRArmGlobDat && r_type != kRArmJumpSlot) {
        return fail_and_cleanup(AllocError(
            "unsupported relocation %s (type %u) at 0x%x",
            RelocationName(r_type), r_type, r_offset));
      }
      if (r_sym >= mod->nsyms) {
        return fail_and_cleanup(AllocError(
            "relocation at 0x%x references symbol %u of %u", r_offset, r_sym,
            mod->nsyms));
      }
      uint32_t slot = 0u;
      if ((r_offset % 4u) != 0u ||
          !ToImageOffset(min_vaddr, span, r_offset, 4u, &slot) ||
          !in_writable_segment(slot, 4u)) {
        return fail_and_cleanup(AllocError(
            "relocation offset 0x%x is misaligned or outside writable segments",
            r_offset));
      }
      if (r_type == kRArmRelative) {
        planned_relocs.push_back(PlannedReloc{slot, r_type, 0u});
        continue;
      }

      const uint8_t* sym = mod->image + mod->symtab + 16u * r_sym;
      const uint16_t shndx = ReadU16(sym + 14u);
      const uint8_t bind = sym[12u] >> 4u;
      if (shndx == kShnCommon) {
        return fail_and_cleanup(
            AllocError("SHN_COMMON symbol '%s' is not supported",
                       sym_display(r_sym).c_str()));
      }
      uint32_t value = 0u;
      if (shndx == kShnAbs) {
        value = ReadU32(sym + 4u);
      } else if (shndx != kShnUndef) {
        value = bias + ReadU32(sym + 4u);
      } else {
        const char* name = sym_name(r_sym);
        bool ok = false;
        if (!mod->dependencies.empty()) {
          void* dep_found = nullptr;
          {
            std::lock_guard<std::mutex> lock(mutex_);
            dep_found =
                ResolveInModuleLocked(mod, name, /*include_root=*/false);
          }
          if (dep_found != nullptr) {
            ok = true;
            value =
                static_cast<uint32_t>(reinterpret_cast<uintptr_t>(dep_found));
          }
        }
        if (!ok) {
          if (config_.import_resolver != nullptr) {
            ok = config_.import_resolver(config_.import_resolver_ctx, name,
                                         &value);
          } else {
            void* found = ResolveProcessSymbol(config_, name);
            if (found != nullptr) {
              ok = true;
              value = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(found));
            }
          }
        }
        if (!ok && bind != kStbWeak) {
          const std::string display = sym_display(r_sym);
          if (std::find(missing_imports.begin(), missing_imports.end(),
                        display) == missing_imports.end()) {
            const size_t added =
                display.size() + (missing_imports.empty() ? 0u : 2u);
            if (missing_imports.size() < kMaxMissingImports &&
                added <= kMaxMissingImportBytes - missing_imports_bytes) {
              missing_imports.push_back(display);
              missing_imports_bytes += added;
            } else {
              ++extra_missing_imports;
            }
          }
        }
      }
      planned_relocs.push_back(PlannedReloc{slot, r_type, value});
    }
  }

  if (!missing_imports.empty()) {
    std::string joined;
    for (size_t i = 0; i < missing_imports.size(); ++i) {
      if (i > 0) joined += ", ";
      joined += missing_imports[i];
    }
    if (extra_missing_imports > 0u) {
      joined += " (+";
      joined += std::to_string(extra_missing_imports);
      joined += " more)";
    }
    return fail_and_cleanup(AllocError("unresolved imports: %s", joined.c_str()));
  }

  // Pass 2: apply only the pre-validated relocation plan.
  for (const auto& rel : planned_relocs) {
    uint8_t* target = mod->image + rel.slot;
    if (rel.type == kRArmRelative) {
      WriteU32(target, bias + ReadU32(target));
    } else if (rel.type == kRArmAbs32) {
      WriteU32(target, rel.value + ReadU32(target));
    } else {
      WriteU32(target, rel.value);
    }
  }

  // Validate and snapshot .init_array / .fini_array entries in executable code.
  std::vector<uint32_t> init_fns;
  for (uint32_t i = 0; i < mod->init_arraysz; i += 4u) {
    const uint32_t fn_addr = ReadU32(mod->image + mod->init_array + i);
    if (fn_addr == 0u || fn_addr == 0xffffffffu) continue;
    if (!in_exec_segment(fn_addr)) {
      return fail_and_cleanup(AllocError(
          ".init_array entry %u (0x%08x) is outside executable segments", i / 4u,
          fn_addr));
    }
    init_fns.push_back(fn_addr);
  }
  for (uint32_t i = 0; i < mod->fini_arraysz; i += 4u) {
    const uint32_t fn_addr = ReadU32(mod->image + mod->fini_array + i);
    if (fn_addr == 0u || fn_addr == 0xffffffffu) continue;
    if (!in_exec_segment(fn_addr)) {
      return fail_and_cleanup(AllocError(
          ".fini_array entry %u (0x%08x) is outside executable segments", i / 4u,
          fn_addr));
    }
    mod->fini_fns.push_back(fn_addr);
  }

  // Protect each segment to its final permissions (RX / RO / RW).
  for (const auto& seg : mod->segments) {
    if (seg.writable && !seg.executable) continue;
    char* prot_error = nullptr;
    if (!config_.memory_ops.protect(config_.memory_ops.ctx,
                                    mod->image + seg.offset, seg.size,
                                    seg.writable, seg.executable, &prot_error)) {
      return fail_and_cleanup(
          prot_error != nullptr
              ? prot_error
              : AllocError("failed to protect shared library segment"));
    }
  }

  // Run .init_array constructors outside the loader mutex so re-entrant loads
  // cannot deadlock.
  for (uint32_t fn_addr : init_fns) {
    config_.memory_ops.run_init(config_.memory_ops.ctx, fn_addr);
  }
  mod->initialized = true;

  Module* duplicate_winner = nullptr;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    // Handle concurrent open of the same path: keep the first registered one.
    for (Module* existing : modules_) {
      if (existing->key == canonical_key) {
        existing->ref_count++;
        duplicate_winner = existing;
        break;
      }
    }
    if (duplicate_winner == nullptr) {
      modules_.push_back(mod);
    }
  }
  if (duplicate_winner != nullptr) {
    // Destroy duplicate outside mutex_ so .fini_array cannot deadlock.
    auto deps = std::move(mod->dependencies);
    DestroyModule(mod, /*run_fini=*/true);
    ReleaseDependencies(std::move(deps));
    return duplicate_winner;
  }
  return mod;
}

bool DynamicLibraryLoader::IsValidHandleLocked(const void* handle) const {
  return std::find(modules_.begin(), modules_.end(), handle) != modules_.end();
}

void* DynamicLibraryLoader::LookupSymbolInSingleModule(const Module* mod,
                                                       const char* symbol,
                                                       void** weak_out) {
  const uint32_t bias = mod->base - mod->min_vaddr;
  for (uint32_t i = 1; i < mod->nsyms; ++i) {
    const uint8_t* sym = mod->image + mod->symtab + 16u * i;
    const uint16_t shndx = ReadU16(sym + 14u);
    if (shndx == kShnUndef || shndx == kShnCommon) continue;
    const uint8_t bind = sym[12u] >> 4u;
    const uint8_t vis = sym[13u] & 0x3u;
    if ((bind != kStbGlobal && bind != kStbWeak) ||
        (vis != kStvDefault && vis != kStvProtected)) {
      continue;
    }
    const uint32_t name_off = ReadU32(sym);
    if (name_off >= mod->strsz) continue;
    const char* candidate =
        reinterpret_cast<const char*>(mod->image + mod->strtab + name_off);
    if (std::strcmp(candidate, symbol) != 0) continue;
    const uint32_t value =
        shndx == kShnAbs ? ReadU32(sym + 4u) : bias + ReadU32(sym + 4u);
    void* addr = reinterpret_cast<void*>(static_cast<uintptr_t>(value));
    if (bind == kStbGlobal) return addr;
    if (weak_out != nullptr && *weak_out == nullptr) *weak_out = addr;
  }
  return nullptr;
}

void* DynamicLibraryLoader::ResolveInModuleLocked(const Module* root,
                                                  const char* symbol,
                                                  bool include_root) {
  if (root == nullptr || symbol == nullptr || symbol[0] == '\0') {
    return nullptr;
  }
  std::vector<const Module*> current_tier;
  std::vector<const Module*> visited;
  visited.push_back(root);
  if (include_root) {
    current_tier.push_back(root);
  } else {
    for (const Module* dep : root->dependencies) {
      if (std::find(visited.begin(), visited.end(), dep) == visited.end()) {
        visited.push_back(dep);
        current_tier.push_back(dep);
      }
    }
  }
  while (!current_tier.empty()) {
    void* weak_match = nullptr;
    for (const Module* mod : current_tier) {
      if (void* global_match =
              LookupSymbolInSingleModule(mod, symbol, &weak_match)) {
        return global_match;
      }
    }
    if (weak_match != nullptr) return weak_match;

    std::vector<const Module*> next_tier;
    for (const Module* mod : current_tier) {
      for (const Module* dep : mod->dependencies) {
        if (std::find(visited.begin(), visited.end(), dep) == visited.end()) {
          visited.push_back(dep);
          next_tier.push_back(dep);
        }
      }
    }
    current_tier = std::move(next_tier);
  }
  return nullptr;
}

void* DynamicLibraryLoader::Resolve(void* handle,
                                    const char* symbol,
                                    char** error) {
  if (symbol == nullptr || symbol[0] == '\0') {
    SetError(error, "symbol name must not be empty");
    return nullptr;
  }
  if (handle == nullptr) {
    void* found = ResolveProcessSymbol(config_, symbol);
    if (found == nullptr) {
      SetError(error, "undefined symbol: %s (not in the CTR export table)",
               symbol);
    }
    return found;
  }

  std::lock_guard<std::mutex> lock(mutex_);
  if (!IsValidHandleLocked(handle)) {
    SetError(error, "invalid or closed dynamic library handle");
    return nullptr;
  }
  const auto* mod = static_cast<const Module*>(handle);
  if (void* found = ResolveInModuleLocked(mod, symbol, /*include_root=*/true)) {
    return found;
  }
  SetError(error, "symbol '%s' not found in '%s'", symbol, mod->key.c_str());
  return nullptr;
}

void DynamicLibraryLoader::ReleaseDependencies(std::vector<Module*> deps) {
  std::vector<Module*> stack;
  stack.reserve(deps.size());
  for (Module* dep : deps) {
    stack.push_back(dep);
  }
  while (!stack.empty()) {
    Module* candidate = stack.back();
    stack.pop_back();
    if (candidate == nullptr) continue;
    Module* dead = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = std::find(modules_.begin(), modules_.end(), candidate);
      if (it != modules_.end() && --(*it)->ref_count == 0u) {
        dead = *it;
        modules_.erase(it);
      }
    }
    if (dead != nullptr) {
      auto sub_deps = std::move(dead->dependencies);
      DestroyModule(dead, /*run_fini=*/true);
      for (Module* sub : sub_deps) {
        stack.push_back(sub);
      }
    }
  }
}

void DynamicLibraryLoader::Unload(void* handle, char** error) {
  if (handle == nullptr) {
    SetError(error,
             "DynamicLibrary.process() and DynamicLibrary.executable() can't "
             "be closed.");
    return;
  }
  Module* to_destroy = nullptr;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = std::find(modules_.begin(), modules_.end(), handle);
    if (it == modules_.end()) {
      SetError(error, "invalid or already-closed dynamic library handle");
      return;
    }
    if (--(*it)->ref_count == 0u) {
      to_destroy = *it;
      modules_.erase(it);
    }
  }
  if (to_destroy != nullptr) {
    auto deps = std::move(to_destroy->dependencies);
    DestroyModule(to_destroy, /*run_fini=*/true);
    ReleaseDependencies(std::move(deps));
  }
}

void DynamicLibraryLoader::UnloadAll() {
  std::vector<Module*> remaining;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    remaining.swap(modules_);
  }
  for (auto it = remaining.rbegin(); it != remaining.rend(); ++it) {
    DestroyModule(*it, /*run_fini=*/true);
  }
}

void DynamicLibraryLoader::DestroyModule(Module* mod, bool run_fini) {
  if (mod == nullptr) return;
  if (run_fini && mod->initialized) {
    for (auto it = mod->fini_fns.rbegin(); it != mod->fini_fns.rend(); ++it) {
      config_.memory_ops.run_fini(config_.memory_ops.ctx, *it);
    }
  }
  if (mod->image != nullptr) {
    // Restore all pages to RW before returning memory to libc's heap; never
    // free pages that failed RW restoration, or libc metadata writes will fault.
    char* ignore_error = nullptr;
    const bool restored = config_.memory_ops.protect(
        config_.memory_ops.ctx, mod->image, mod->span,
        /*writable=*/true, /*executable=*/false, &ignore_error);
    std::free(ignore_error);
    if (restored) {
      config_.memory_ops.free_aligned(config_.memory_ops.ctx, mod->image,
                                      mod->span);
      std::lock_guard<std::mutex> lock(mutex_);
      total_mapped_bytes_ -= mod->span;
    }
  }
  delete mod;
}

void InstallDynamicLibraryLoader(DynamicLibraryLoader* loader) {
  if (loader == nullptr) {
    g_active_loader.store(nullptr, std::memory_order_release);
#if defined(__3DS__)
    DartCtrSetDynamicLibraryHooks(nullptr);
#endif
    return;
  }
  g_active_loader.store(loader, std::memory_order_release);
#if defined(__3DS__)
  const DartCtrDynamicLibraryHooks hooks{HookLoad, HookResolve, HookUnload};
  DartCtrSetDynamicLibraryHooks(&hooks);
#endif
}

}  // namespace ctr
