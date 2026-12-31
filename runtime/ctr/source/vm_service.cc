#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "vm_service.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "kernel_loader.h"

#if !defined(CTR_HOST_NO_DART)
#include "bin/dart_io_api.h"
#include "dart_tools_api.h"
#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/crypto.h>
#include <openssl/ec.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/nid.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <openssl/x509.h>
#if defined(__3DS__)
#include <3ds.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif
#endif

namespace ctr {
namespace {

std::atomic<VmServiceContext*> g_vm_service_context{nullptr};

struct FileCloser {
  void operator()(FILE* file) const {
    if (file != nullptr) std::fclose(file);
  }
};

std::string NormalizeRoot(std::string_view root) {
  std::string out(root);
  while (out.size() > 1 && out.back() == '/') {
    out.pop_back();
  }
  return out;
}

bool SplitValidatedSegments(std::string_view relative,
                            std::vector<std::string>* segments,
                            std::string* error_out) {
  if (relative.empty()) {
    if (error_out) *error_out = "Kernel path must name a file under temp root";
    return false;
  }
  size_t pos = 0;
  while (pos <= relative.size()) {
    const size_t slash = relative.find('/', pos);
    const size_t end = slash == std::string_view::npos ? relative.size() : slash;
    const std::string_view seg = relative.substr(pos, end - pos);
    if (seg.empty()) {
      if (error_out) *error_out = "Kernel path contains empty segment";
      return false;
    }
    if (seg == "." || seg == "..") {
      if (error_out) *error_out = "Kernel path must not contain traversal";
      return false;
    }
    if (segments != nullptr) {
      segments->emplace_back(seg);
    }
    if (slash == std::string_view::npos) break;
    pos = slash + 1;
  }
  return true;
}

FILE* OpenRestartFile(const std::string& root,
                      const std::vector<std::string>& segments,
                      const std::string& canonical,
                      struct stat* st,
                      std::string* error_out) {
#if defined(__3DS__)
  (void)root;
  (void)segments;
  const std::string native_path =
      (!canonical.empty() && canonical[0] == '/') ? "sdmc:" + canonical
                                                  : canonical;
  if (stat(native_path.c_str(), st) != 0 || !S_ISREG(st->st_mode)) {
    if (error_out) *error_out = "Kernel path is not a regular file";
    return nullptr;
  }
  FILE* file = std::fopen(native_path.c_str(), "rb");
  if (!file && error_out) *error_out = "Cannot open kernel file";
  return file;
#else
  (void)canonical;
  int dir_fd = open(root.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (dir_fd < 0) {
    if (error_out) *error_out = "Cannot open temp root directory";
    return nullptr;
  }
  for (size_t i = 0; i + 1 < segments.size(); ++i) {
    const int next_fd =
        openat(dir_fd, segments[i].c_str(),
               O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    close(dir_fd);
    if (next_fd < 0) {
      if (error_out) {
        *error_out = "Kernel path traverses symlink or missing directory";
      }
      return nullptr;
    }
    dir_fd = next_fd;
  }
  const int file_fd = openat(dir_fd, segments.back().c_str(),
                             O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
  close(dir_fd);
  if (file_fd < 0) {
    if (error_out) *error_out = "Kernel path is a symlink or cannot be opened";
    return nullptr;
  }
  if (fstat(file_fd, st) != 0 || !S_ISREG(st->st_mode)) {
    close(file_fd);
    if (error_out) *error_out = "Kernel path is not a regular file";
    return nullptr;
  }
  FILE* file = fdopen(file_fd, "rb");
  if (!file) {
    close(file_fd);
    if (error_out) *error_out = "Cannot wrap kernel file descriptor";
  }
  return file;
#endif
}

#if !defined(CTR_HOST_NO_DART)
Dart_Handle NewString(const char* text) {
  return Dart_NewStringFromCString(text);
}

Dart_Handle LookupLib(const char* uri) {
  return Dart_LookupLibrary(NewString(uri));
}

Dart_Handle Invoke(Dart_Handle lib,
                   const char* name,
                   int argc = 0,
                   Dart_Handle* argv = nullptr) {
  if (Dart_IsError(lib)) return lib;
  return Dart_Invoke(lib, NewString(name), argc, argv);
}

char* DupError(const char* text) {
  if (!text) text = "vm-service error";
  const size_t size = std::strlen(text) + 1;
  char* copy = static_cast<char*>(std::malloc(size));
  if (copy) std::memcpy(copy, text, size);
  return copy;
}

char* MallocJson(std::string_view json) {
  char* copy = static_cast<char*>(std::malloc(json.size() + 1));
  if (!copy) std::abort();
  std::memcpy(copy, json.data(), json.size());
  copy[json.size()] = '\0';
  return copy;
}

std::string QuoteJson(std::string_view text) {
  std::string out = "\"";
  static constexpr char kHex[] = "0123456789abcdef";
  for (unsigned char c : text) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += static_cast<char>(c);
    } else if (c < 0x20) {
      out += "\\u00";
      out += kHex[c >> 4];
      out += kHex[c & 0x0f];
    } else {
      out += static_cast<char>(c);
    }
  }
  out += '"';
  return out;
}

char* MallocRpcError(int code, std::string_view message) {
  return MallocJson("{\"code\":" + std::to_string(code) +
                    ",\"message\":" + QuoteJson(message) + "}");
}

// Silent print sink for the VM Service isolate so internal diagnostics never
// leak into stdout or the run journal.
void ServicePrint(Dart_NativeArguments args) {
  Dart_SetReturnValue(args, Dart_Null());
}

Dart_NativeFunction ServiceCtrResolve(Dart_Handle name,
                                      int argc,
                                      bool* auto_setup_scope) {
  const char* text = nullptr;
  if (Dart_IsError(Dart_StringToCString(name, &text))) return nullptr;
  *auto_setup_scope = true;
  if (argc == 1 && std::strcmp(text, "CTR_Print") == 0) return ServicePrint;
  return nullptr;
}

void ServiceIoNotifyServerState(Dart_NativeArguments args) {
  const char* uri = nullptr;
  Dart_Handle arg = Dart_GetNativeArgument(args, 0);
  if (Dart_IsError(arg) || Dart_IsError(Dart_StringToCString(arg, &uri))) {
    return;
  }
  if (uri == nullptr || uri[0] == '\0') return;
  if (VmServiceContext* ctx = CurrentVmServiceContext()) {
    if (ctx->report != nullptr) {
      if (ctx->server_announced.exchange(true, std::memory_order_acq_rel)) {
        return;
      }
      ctx->report->VmService(uri, ctx->tls_sha256);
    }
  }
}

void ServiceIoShutdown(Dart_NativeArguments /*args*/) {}

struct ServiceIoNativeEntry {
  const char* name;
  int num_arguments;
  Dart_NativeFunction function;
};

constexpr ServiceIoNativeEntry kServiceIoNatives[] = {
    {"VMServiceIO_NotifyServerState", 1, ServiceIoNotifyServerState},
    {"VMServiceIO_Shutdown", 0, ServiceIoShutdown},
};

Dart_NativeFunction ServiceIoResolve(Dart_Handle name,
                                     int argc,
                                     bool* auto_setup_scope) {
  const char* text = nullptr;
  if (Dart_IsError(Dart_StringToCString(name, &text))) return nullptr;
  *auto_setup_scope = true;
  for (const auto& entry : kServiceIoNatives) {
    if (std::strcmp(text, entry.name) == 0 && argc == entry.num_arguments) {
      return entry.function;
    }
  }
  return nullptr;
}

const uint8_t* ServiceIoSymbol(Dart_NativeFunction fn) {
  for (const auto& entry : kServiceIoNatives) {
    if (entry.function == fn) {
      return reinterpret_cast<const uint8_t*>(entry.name);
    }
  }
  return nullptr;
}

std::string HexSha256(const uint8_t digest[SHA256_DIGEST_LENGTH]) {
  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.resize(SHA256_DIGEST_LENGTH * 2);
  for (size_t i = 0; i < SHA256_DIGEST_LENGTH; ++i) {
    out[i * 2] = kHex[digest[i] >> 4];
    out[i * 2 + 1] = kHex[digest[i] & 0x0f];
  }
  return out;
}

bool BioToString(BIO* bio, std::string* out) {
  char* data = nullptr;
  const long len = BIO_get_mem_data(bio, &data);
  if (len <= 0 || !data) return false;
  out->assign(data, static_cast<size_t>(len));
  return true;
}

struct StringCleanser {
  std::string* target;
  ~StringCleanser() {
    if (target && !target->empty()) {
      OPENSSL_cleanse(target->data(), target->size());
      target->clear();
    }
  }
};

struct BioCleanser {
  BIO* bio;
  ~BioCleanser() {
    if (!bio) return;
    char* data = nullptr;
    const long len = BIO_get_mem_data(bio, &data);
    if (len > 0 && data) {
      OPENSSL_cleanse(data, static_cast<size_t>(len));
    }
  }
};

bool GenerateEphemeralTlsCert(std::string* cert_pem,
                              std::string* key_pem,
                              std::string* sha256_hex,
                              std::string* error) {
  auto fail = [&](const char* message) {
    ERR_clear_error();
    if (error) *error = message;
    return false;
  };
  bssl::UniquePtr<EC_KEY> ec(EC_KEY_new_by_curve_name(NID_X9_62_prime256v1));
  if (!ec || EC_KEY_generate_key(ec.get()) != 1) {
    return fail("Failed to generate VM service EC P-256 key");
  }
  bssl::UniquePtr<EVP_PKEY> pkey(EVP_PKEY_new());
  if (!pkey || EVP_PKEY_set1_EC_KEY(pkey.get(), ec.get()) != 1) {
    return fail("Failed to wrap VM service EC key");
  }
  bssl::UniquePtr<X509> cert(X509_new());
  if (!cert || X509_set_version(cert.get(), 2) != 1) {
    return fail("Failed to initialize VM service X.509 certificate");
  }
  uint8_t serial_bytes[8] = {};
  if (RAND_bytes(serial_bytes, sizeof(serial_bytes)) != 1) {
    return fail("Failed to generate VM service certificate serial");
  }
  serial_bytes[0] &= 0x7f;
  serial_bytes[0] |= 0x01;
  bssl::UniquePtr<BIGNUM> serial_bn(
      BN_bin2bn(serial_bytes, sizeof(serial_bytes), nullptr));
  if (!serial_bn ||
      !BN_to_ASN1_INTEGER(serial_bn.get(), X509_get_serialNumber(cert.get()))) {
    return fail("Failed to set VM service certificate serial");
  }
  if (ASN1_TIME_set_string_X509(X509_getm_notBefore(cert.get()),
                                "20000101000000Z") != 1 ||
      ASN1_TIME_set_string_X509(X509_getm_notAfter(cert.get()),
                                "20991231235959Z") != 1) {
    return fail("Failed to set VM service certificate validity window");
  }
  X509_NAME* name = X509_get_subject_name(cert.get());
  if (!name ||
      X509_NAME_add_entry_by_txt(
          name, "CN", MBSTRING_ASC,
          reinterpret_cast<const unsigned char*>("dartbrew-ctr-vmservice"), -1,
          -1, 0) != 1 ||
      X509_set_issuer_name(cert.get(), name) != 1 ||
      X509_set_pubkey(cert.get(), pkey.get()) != 1) {
    return fail("Failed to populate VM service certificate fields");
  }
  if (X509_sign(cert.get(), pkey.get(), EVP_sha256()) <= 0) {
    return fail("Failed to sign VM service certificate");
  }
  uint8_t* der = nullptr;
  const int der_len = i2d_X509(cert.get(), &der);
  if (der_len <= 0 || !der) {
    return fail("Failed to DER-encode VM service certificate");
  }
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256(der, static_cast<size_t>(der_len), digest);
  OPENSSL_free(der);
  *sha256_hex = HexSha256(digest);

  bssl::UniquePtr<BIO> cert_bio(BIO_new(BIO_s_mem()));
  bssl::UniquePtr<BIO> key_bio(BIO_new(BIO_s_mem()));
  BioCleanser key_bio_cleanser{key_bio.get()};
  if (!cert_bio || !key_bio ||
      PEM_write_bio_X509(cert_bio.get(), cert.get()) != 1 ||
      PEM_write_bio_PKCS8PrivateKey(key_bio.get(), pkey.get(), nullptr, nullptr,
                                    0, nullptr, nullptr) != 1) {
    return fail("Failed to PEM-encode VM service certificate or key");
  }
  if (!BioToString(cert_bio.get(), cert_pem) ||
      !BioToString(key_bio.get(), key_pem)) {
    OPENSSL_cleanse(key_pem->data(), key_pem->size());
    key_pem->clear();
    return fail("Failed to extract VM service PEM bytes");
  }
  return true;
}

bool ResolveBindIp(std::string* ip_out, std::string* error_out) {
#if defined(__3DS__)
  const long host_id = gethostid();
  struct in_addr addr {};
  addr.s_addr = static_cast<in_addr_t>(host_id);
  if (host_id == -1 || addr.s_addr == 0 || addr.s_addr == INADDR_NONE) {
    if (error_out) *error_out = "VM service refused to bind to invalid IP";
    return false;
  }
  char buffer[INET_ADDRSTRLEN] = {};
  if (inet_ntop(AF_INET, &addr, buffer, sizeof(buffer)) == nullptr) {
    if (error_out) *error_out = "Failed to format console IPv4 address";
    return false;
  }
  *ip_out = buffer;
  return true;
#else
  (void)error_out;
  *ip_out = "127.0.0.1";
  return true;
#endif
}

Dart_Handle ConfigureServiceIsolate(VmServiceContext* ctx) {
  Dart_Handle ctr_hooks = LookupLib("dart:_ctr");
  if (Dart_IsError(ctr_hooks)) return ctr_hooks;
  Dart_Handle result =
      Dart_SetNativeResolver(ctr_hooks, ServiceCtrResolve, nullptr);
  if (Dart_IsError(result)) return result;

  Dart_Handle isolate = LookupLib("dart:isolate");
  if (Dart_IsError(isolate)) return isolate;
  result = Invoke(isolate, "_setupHooks");
  if (Dart_IsError(result)) return result;
  Dart_Handle immediate =
      Invoke(isolate, "_getIsolateScheduleImmediateClosure");
  if (Dart_IsError(immediate)) return immediate;
  result = Invoke(LookupLib("dart:async"), "_setScheduleImmediateClosure", 1,
                  &immediate);
  if (Dart_IsError(result)) return result;

  Dart_Handle silent_print = Invoke(ctr_hooks, "_getPrintClosure");
  if (Dart_IsError(silent_print)) return silent_print;
  result = Dart_SetField(LookupLib("dart:_internal"),
                         NewString("_printClosure"), silent_print);
  if (Dart_IsError(result)) return result;

  Dart_Handle io = LookupLib("dart:io");
  if (Dart_IsError(io)) return io;
  dart::bin::DartIoSettings settings;
  settings.script_uri = "";
  settings.disable_exit = true;
  settings.enable_network_profiling = false;
  result = dart::bin::SetupDartIoLibrary(settings);
  if (Dart_IsError(result)) return result;

  Dart_Handle uri_base = Invoke(io, "_getUriBaseClosure");
  if (Dart_IsError(uri_base)) return uri_base;
  result = Dart_SetField(LookupLib("dart:core"), NewString("_uriBaseClosure"),
                         uri_base);
  if (Dart_IsError(result)) return result;

  Dart_Handle service_io = LookupLib("dart:vmservice_io");
  if (Dart_IsError(service_io)) return service_io;
  result = Dart_SetRootLibrary(service_io);
  if (Dart_IsError(result)) return result;
  result = Dart_SetNativeResolver(service_io, ServiceIoResolve, ServiceIoSymbol);
  if (Dart_IsError(result)) return result;

  result = Dart_FinalizeLoading(false);
  if (Dart_IsError(result)) return result;

  std::string bind_ip;
  std::string ip_error;
  if (!ResolveBindIp(&bind_ip, &ip_error)) {
    return Dart_NewApiError(ip_error.c_str());
  }

  result = Dart_SetField(service_io, NewString("_ip"),
                         NewString(bind_ip.c_str()));
  if (Dart_IsError(result)) return result;
  result = Dart_SetField(service_io, NewString("_port"),
                         Dart_NewInteger(ctx->config.port));
  if (Dart_IsError(result)) return result;
  result = Dart_SetField(service_io, NewString("_autoStart"), Dart_True());
  if (Dart_IsError(result)) return result;
  result = Dart_SetField(service_io, NewString("_authCodesDisabled"),
                         Dart_False());
  if (Dart_IsError(result)) return result;
  result = Dart_SetField(service_io, NewString("_originCheckDisabled"),
                         Dart_False());
  if (Dart_IsError(result)) return result;
  result = Dart_SetField(service_io, NewString("_serveDevtools"), Dart_False());
  if (Dart_IsError(result)) return result;
  // silentVMService lacks @pragma('vm:entry-point'), so Dart_SetField rejects
  // it; _printClosure is already bound to a no-op sink above.
  result = Dart_SetField(service_io, NewString("_signalWatch"), Dart_Null());
  if (Dart_IsError(result)) return result;
  if (ctx->config.tls) {
    std::string cert_pem;
    std::string key_pem;
    StringCleanser key_cleanser{&key_pem};
    std::string sha256_hex;
    std::string tls_error;
    if (!GenerateEphemeralTlsCert(&cert_pem, &key_pem, &sha256_hex,
                                  &tls_error)) {
      return Dart_NewApiError(tls_error.c_str());
    }
    ctx->tls_sha256 = std::move(sha256_hex);
    result = Dart_SetField(service_io, NewString("_tlsCertPem"),
                           NewString(cert_pem.c_str()));
    if (Dart_IsError(result)) return result;
    result = Dart_SetField(service_io, NewString("_tlsKeyPem"),
                           NewString(key_pem.c_str()));
    if (Dart_IsError(result)) return result;
  } else {
    ctx->tls_sha256.clear();
    result = Dart_SetField(service_io, NewString("_tlsCertPem"), Dart_Null());
    if (Dart_IsError(result)) return result;
    result = Dart_SetField(service_io, NewString("_tlsKeyPem"), Dart_Null());
    if (Dart_IsError(result)) return result;
  }

  result = Dart_SetField(service_io, NewString("_isWindows"), Dart_False());
  if (Dart_IsError(result)) return result;
  return Dart_SetField(service_io, NewString("_isFuchsia"), Dart_False());
}

bool HandleRestartRequest(const char* /*method*/,
                          const char** param_keys,
                          const char** param_values,
                          intptr_t num_params,
                          void* user_data,
                          const char** json_object) {
  auto* ctx = static_cast<VmServiceContext*>(user_data);
  if (!ctx || !ctx->runner) {
    *json_object = MallocRpcError(-32000, "VM service context unavailable");
    return false;
  }
  if (ctx->shutting_down.load(std::memory_order_acquire)) {
    *json_object = MallocRpcError(-32000, "VM service shutting down");
    return false;
  }
  if (!ctx->restart_supported) {
    *json_object =
        MallocRpcError(-32601, "Restart is not supported for this build");
    return false;
  }
  if (num_params > 0 && (param_keys == nullptr || param_values == nullptr)) {
    *json_object = MallocRpcError(-32602, "Invalid parameter arrays");
    return false;
  }
  bool seen_kernel_path = false;
  const char* kernel_path = nullptr;
  for (intptr_t i = 0; i < num_params; ++i) {
    if (param_keys[i] != nullptr &&
        std::strcmp(param_keys[i], "kernelPath") == 0) {
      if (seen_kernel_path) {
        *json_object = MallocRpcError(-32602, "Duplicate kernelPath parameter");
        return false;
      }
      seen_kernel_path = true;
      kernel_path = param_values[i];
    }
  }
  if (kernel_path == nullptr || kernel_path[0] == '\0') {
    *json_object = MallocRpcError(-32602, "Missing kernelPath parameter");
    return false;
  }
  std::shared_ptr<const KernelBuffer> buffer;
  std::string load_error;
  if (!LoadRestartKernelFile(ctx->temp_root, kernel_path, &buffer,
                             &load_error)) {
    *json_object = MallocRpcError(-32602, load_error);
    return false;
  }
  if (!Dart_IsKernel(buffer->bytes.get(), buffer->size)) {
    *json_object = MallocRpcError(-32602, "Invalid Dart kernel binary");
    return false;
  }
  std::string restart_error;
  if (!ctx->runner->RequestRestartAndWait(std::move(buffer), &restart_error,
                                          8000, ctx->on_interrupt_stdin)) {
    *json_object = MallocRpcError(
        -32000, restart_error.empty() ? "Restart failed" : restart_error);
    return false;
  }
  *json_object = MallocJson("{\"type\":\"Success\"}");
  return true;
}

bool HandleExitRequest(const char* /*method*/,
                       const char** /*param_keys*/,
                       const char** /*param_values*/,
                       intptr_t /*num_params*/,
                       void* user_data,
                       const char** json_object) {
  auto* ctx = static_cast<VmServiceContext*>(user_data);
  if (!ctx || !ctx->runner) {
    *json_object = MallocRpcError(-32000, "VM service context unavailable");
    return false;
  }
  if (ctx->shutting_down.load(std::memory_order_acquire)) {
    *json_object = MallocRpcError(-32000, "VM service shutting down");
    return false;
  }
  ctx->runner->RequestRemoteExit();
  if (ctx->on_stop_blocking_io) {
    ctx->on_stop_blocking_io();
  }
  *json_object = MallocJson("{\"type\":\"Success\"}");
  return true;
}

bool HandleShuttingDown(const char* /*method*/,
                        const char** /*param_keys*/,
                        const char** /*param_values*/,
                        intptr_t /*num_params*/,
                        void* /*user_data*/,
                        const char** json_object) {
  *json_object = MallocRpcError(-32000, "VM service shutting down");
  return false;
}
#endif  // !defined(CTR_HOST_NO_DART)

}  // namespace

void InstallVmServiceContext(VmServiceContext* context) {
  g_vm_service_context.store(context, std::memory_order_release);
}

VmServiceContext* CurrentVmServiceContext() {
  return g_vm_service_context.load(std::memory_order_acquire);
}

bool ValidateRestartKernelPath(std::string_view temp_root,
                               std::string_view raw_path,
                               std::string* canonical_out,
                               std::string* error_out) {
  if (temp_root.empty() || raw_path.empty()) {
    if (error_out) *error_out = "Kernel path and temp root must be non-empty";
    return false;
  }
  if (temp_root.find('\0') != std::string_view::npos ||
      raw_path.find('\0') != std::string_view::npos) {
    if (error_out) *error_out = "Kernel path must not contain NUL bytes";
    return false;
  }
  if (raw_path.find('\\') != std::string_view::npos) {
    if (error_out) *error_out = "Kernel path must not contain backslashes";
    return false;
  }
  const std::string root = NormalizeRoot(temp_root);
  const std::string prefix = root == "/" ? "/" : root + "/";
  if (raw_path.size() <= prefix.size() ||
      raw_path.compare(0, prefix.size(), prefix) != 0) {
    if (error_out) *error_out = "Kernel path must reside inside temp root";
    return false;
  }
  const std::string_view relative = raw_path.substr(prefix.size());
  if (!SplitValidatedSegments(relative, nullptr, error_out)) {
    return false;
  }
  if (canonical_out != nullptr) {
    *canonical_out = std::string(raw_path);
  }
  return true;
}

bool LoadRestartKernelFile(std::string_view temp_root,
                           std::string_view raw_path,
                           std::shared_ptr<const KernelBuffer>* out,
                           std::string* error_out) {
  if (out == nullptr) {
    if (error_out) *error_out = "Missing output kernel buffer";
    return false;
  }
  out->reset();

  std::string canonical;
  if (!ValidateRestartKernelPath(temp_root, raw_path, &canonical, error_out)) {
    return false;
  }
  const std::string root = NormalizeRoot(temp_root);
  const std::string prefix = root == "/" ? "/" : root + "/";
  std::vector<std::string> segments;
  if (!SplitValidatedSegments(std::string_view(canonical).substr(prefix.size()),
                              &segments, error_out)) {
    return false;
  }

  struct stat st {};
  std::unique_ptr<FILE, FileCloser> file(
      OpenRestartFile(root, segments, canonical, &st, error_out));
  if (!file) {
    return false;
  }
  if (st.st_size < 4 ||
      static_cast<int64_t>(st.st_size) > kMaxExternalKernelBytes) {
    if (error_out) *error_out = "Kernel file size is out of allowed bounds";
    return false;
  }

  const intptr_t size = static_cast<intptr_t>(st.st_size);
  auto buffer = std::make_shared<KernelBuffer>();
  buffer->bytes.reset(new (std::nothrow) uint8_t[size]);
  if (!buffer->bytes) {
    if (error_out) *error_out = "Out of memory loading kernel file";
    return false;
  }
  if (std::fread(buffer->bytes.get(), 1, static_cast<size_t>(size),
                 file.get()) != static_cast<size_t>(size) ||
      std::fgetc(file.get()) != EOF || std::ferror(file.get()) != 0) {
    if (error_out) *error_out = "Failed reading kernel file";
    return false;
  }
  if (!IsKernelMagic(buffer->bytes.get(), static_cast<size_t>(size))) {
    if (error_out) *error_out = "Invalid Dart kernel magic";
    return false;
  }
  buffer->size = size;
  *out = std::move(buffer);
  return true;
}

#if !defined(CTR_HOST_NO_DART)
Dart_Isolate CreateServiceIsolate(const char* script_uri,
                                  const char* name,
                                  Dart_IsolateFlags* flags,
                                  char** error) {
  VmServiceContext* ctx = CurrentVmServiceContext();
  if (ctx == nullptr || !ctx->config.enabled || Dart_IsPrecompiledRuntime()) {
    return nullptr;
  }
  if (ctx->platform_kernel == nullptr || ctx->platform_kernel_size <= 0) {
    if (error) *error = DupError("Missing platform kernel for vm-service");
    return nullptr;
  }
  Dart_IsolateFlags local_flags;
  if (flags != nullptr) {
    local_flags = *flags;
  } else {
    Dart_IsolateFlagsInitialize(&local_flags);
  }
  local_flags.load_vmservice_library = true;
  Dart_Isolate isolate = Dart_CreateIsolateGroupFromKernel(
      script_uri, name, ctx->platform_kernel, ctx->platform_kernel_size,
      &local_flags, /*isolate_group_data=*/nullptr, /*isolate_data=*/nullptr,
      error);
  if (isolate == nullptr) {
    return nullptr;
  }
  Dart_EnterScope();
  Dart_Handle result = ConfigureServiceIsolate(ctx);
  if (Dart_IsError(result)) {
    if (error) *error = DupError(Dart_GetError(result));
    Dart_ExitScope();
    Dart_ShutdownIsolate();
    return nullptr;
  }
  Dart_ExitScope();
  Dart_ExitIsolate();

  char* runnable_error = Dart_IsolateMakeRunnable(isolate);
  if (runnable_error != nullptr) {
    Dart_EnterIsolate(isolate);
    Dart_ShutdownIsolate();
    if (error) *error = runnable_error;
    else std::free(runnable_error);
    return nullptr;
  }
  return isolate;
}

void RegisterVmServiceRootCallbacks(VmServiceContext* context) {
  Dart_RegisterRootServiceRequestCallback("ext.dartbrew.restart",
                                          HandleRestartRequest, context);
  Dart_RegisterRootServiceRequestCallback("ext.dartbrew.exit",
                                          HandleExitRequest, context);
}

void UnregisterVmServiceRootCallbacks() {
  Dart_RegisterRootServiceRequestCallback("ext.dartbrew.restart",
                                          HandleShuttingDown, nullptr);
  Dart_RegisterRootServiceRequestCallback("ext.dartbrew.exit",
                                          HandleShuttingDown, nullptr);
}
#endif  // !defined(CTR_HOST_NO_DART)

}  // namespace ctr
