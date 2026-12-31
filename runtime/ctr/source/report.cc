#include "report.h"
#include <algorithm>
#include <cstring>
namespace ctr {
static std::string Quote(std::string_view text) {
  std::string out = "\"";
  const char* hex = "0123456789abcdef";
  size_t i = 0;
  while (i < text.size()) {
    unsigned char c = static_cast<unsigned char>(text[i]);
    if (c < 0x80) {
      if (c == '"' || c == '\\') { out += '\\'; out += static_cast<char>(c); }
      else if (c < 32) { out += "\\u00"; out += hex[c >> 4]; out += hex[c & 15]; }
      else out += static_cast<char>(c);
      ++i;
      continue;
    }
    size_t len = 0;
    uint32_t cp = 0;
    uint32_t min_cp = 0;
    if ((c & 0xE0) == 0xC0) { len = 2; cp = c & 0x1F; min_cp = 0x80; }
    else if ((c & 0xF0) == 0xE0) { len = 3; cp = c & 0x0F; min_cp = 0x800; }
    else if ((c & 0xF8) == 0xF0) { len = 4; cp = c & 0x07; min_cp = 0x10000; }
    bool valid = len > 0 && i + len <= text.size();
    for (size_t j = 1; valid && j < len; ++j) {
      unsigned char b = static_cast<unsigned char>(text[i + j]);
      if ((b & 0xC0) != 0x80) valid = false;
      else cp = (cp << 6) | (b & 0x3F);
    }
    if (valid && cp >= min_cp && cp <= 0x10FFFF && !(cp >= 0xD800 && cp <= 0xDFFF)) {
      out.append(text.data() + i, len);
      i += len;
    } else {
      // Replace invalid UTF-8 byte with U+FFFD so JSON stays valid UTF-8.
      out.append("\xEF\xBF\xBD", 3);
      ++i;
    }
  }
  return out + '"';
}
static bool Hex(const std::string& text, size_t size) {
  return text.size() == size && text.find_first_not_of("0123456789abcdef") == std::string::npos;
}
static bool ValidFixture(std::string_view fixture) {
  if (fixture.empty() || fixture.size() > 64) return false;
  for (char c : fixture) {
    if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
          (c >= '0' && c <= '9') || c == '_' || c == '-')) {
      return false;
    }
  }
  return true;
}
// The identity keys in begin record and cfg line order.
struct IdentityKey {
  const char* name;
  std::string RunConfig::*value;
  // The linked build value an argv identity may omit, or null when required.
  const char* BuildIdentity::*linked;
};
static const IdentityKey kIdentity[] = {
    {"schema", &RunConfig::schema, nullptr},
    {"run_id", &RunConfig::run_id, nullptr},
    {"fixture", &RunConfig::fixture, &BuildIdentity::fixture},
    {"mode", &RunConfig::mode, &BuildIdentity::mode},
    {"compatibility", &RunConfig::compatibility, &BuildIdentity::compatibility},
    {"artifact_sha256", &RunConfig::artifact_sha256, nullptr},
    {"build_id", &RunConfig::build_id, &BuildIdentity::build_id},
    {"environment", &RunConfig::environment, nullptr},
};
constexpr unsigned kIdentityCount = sizeof(kIdentity) / sizeof(kIdentity[0]);
// Strict decimal in [low, high]: digits only, no sign, at most `width` digits.
static bool Number(const char* begin, const char* end, unsigned width, unsigned long high,
                   unsigned low, unsigned long* value) {
  if (begin == end || static_cast<unsigned>(end - begin) > width) return false;
  unsigned long result = 0;
  for (const char* c = begin; c != end; ++c) {
    if (*c < '0' || *c > '9') return false;
    result = result * 10 + static_cast<unsigned long>(*c - '0');
  }
  if (result < low || result > high) return false;
  *value = result;
  return true;
}
static bool Port(const char* text, uint16_t* port) {
  unsigned long value;
  if (!Number(text, text + strlen(text), 5, 65535, 1, &value)) return false;
  *port = static_cast<uint16_t>(value);
  return true;
}
// host=<a>.<b>.<c>.<d>:<port>, dotted-decimal IPv4 and a port in 1..65535.
static bool Host(const char* text, RunConfig* run) {
  const char* colon = strchr(text, ':');
  if (!colon || !Port(colon + 1, &run->port)) return false;
  const char* part = text;
  for (unsigned i = 0; i < 4; ++i) {
    const char* end = i < 3 ? strchr(part, '.') : colon;
    unsigned long octet;
    if (!end || end > colon || !Number(part, end, 3, 255, 0, &octet)) return false;
    run->address[i] = static_cast<uint8_t>(octet);
    part = end + 1;
  }
  run->host = true;
  return true;
}
enum class LineStatus { ok, eof, error };
static LineStatus ReadLine(FILE* file, std::string* out) {
  out->clear();
  int ch = fgetc(file);
  if (ch == EOF) return ferror(file) ? LineStatus::error : LineStatus::eof;
  while (ch != EOF && ch != '\n') {
    if (out->size() >= kMaxConfigLine) return LineStatus::error;
    out->push_back(static_cast<char>(ch));
    ch = fgetc(file);
  }
  if (ch != '\n' || ferror(file)) return LineStatus::error;
  if (!out->empty() && out->back() == '\r') out->pop_back();
  return LineStatus::ok;
}
static int Base64UrlValue(unsigned char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '-') return 62;
  if (c == '_') return 63;
  return -1;
}
static bool DecodeBase64Url(std::string_view encoded, std::string* out) {
  out->clear();
  if (encoded.empty() || encoded.size() > kMaxEncodedArgs) return false;
  const size_t rem = encoded.size() % 4;
  if (rem == 1) return false;
  out->reserve((encoded.size() / 4) * 3 + (rem ? rem - 1 : 0));
  size_t i = 0;
  for (; i + 4 <= encoded.size(); i += 4) {
    int a = Base64UrlValue(static_cast<unsigned char>(encoded[i]));
    int b = Base64UrlValue(static_cast<unsigned char>(encoded[i + 1]));
    int c = Base64UrlValue(static_cast<unsigned char>(encoded[i + 2]));
    int d = Base64UrlValue(static_cast<unsigned char>(encoded[i + 3]));
    if ((a | b | c | d) < 0) return false;
    out->push_back(static_cast<char>((a << 2) | (b >> 4)));
    out->push_back(static_cast<char>(((b & 0x0F) << 4) | (c >> 2)));
    out->push_back(static_cast<char>(((c & 0x03) << 6) | d));
  }
  if (rem == 2) {
    int a = Base64UrlValue(static_cast<unsigned char>(encoded[i]));
    int b = Base64UrlValue(static_cast<unsigned char>(encoded[i + 1]));
    if ((a | b) < 0 || (b & 0x0F) != 0) return false;
    out->push_back(static_cast<char>((a << 2) | (b >> 4)));
  } else if (rem == 3) {
    int a = Base64UrlValue(static_cast<unsigned char>(encoded[i]));
    int b = Base64UrlValue(static_cast<unsigned char>(encoded[i + 1]));
    int c = Base64UrlValue(static_cast<unsigned char>(encoded[i + 2]));
    if ((a | b | c) < 0 || (c & 0x03) != 0) return false;
    out->push_back(static_cast<char>((a << 2) | (b >> 4)));
    out->push_back(static_cast<char>(((b & 0x0F) << 4) | (c >> 2)));
  }
  return true;
}
static bool ParseHex4(std::string_view text, size_t at, uint32_t* out) {
  if (at + 4 > text.size()) return false;
  uint32_t value = 0;
  for (size_t i = 0; i < 4; ++i) {
    unsigned char c = static_cast<unsigned char>(text[at + i]);
    uint32_t digit;
    if (c >= '0' && c <= '9') digit = c - '0';
    else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
    else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
    else return false;
    value = (value << 4) | digit;
  }
  *out = value;
  return true;
}
static void AppendCodePointUtf8(uint32_t cp, std::string* out) {
  if (cp < 0x80) {
    out->push_back(static_cast<char>(cp));
  } else if (cp < 0x800) {
    out->push_back(static_cast<char>(0xC0 | (cp >> 6)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp < 0x10000) {
    out->push_back(static_cast<char>(0xE0 | (cp >> 12)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else {
    out->push_back(static_cast<char>(0xF0 | (cp >> 18)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  }
}
static bool IsValidUtf8(std::string_view text) {
  size_t i = 0;
  while (i < text.size()) {
    unsigned char b0 = static_cast<unsigned char>(text[i]);
    if (b0 < 0x80) { ++i; continue; }
    size_t len = 0;
    uint32_t cp = 0;
    uint32_t min_cp = 0;
    if ((b0 & 0xE0) == 0xC0) { len = 2; cp = b0 & 0x1F; min_cp = 0x80; }
    else if ((b0 & 0xF0) == 0xE0) { len = 3; cp = b0 & 0x0F; min_cp = 0x800; }
    else if ((b0 & 0xF8) == 0xF0) { len = 4; cp = b0 & 0x07; min_cp = 0x10000; }
    else return false;
    if (i + len > text.size()) return false;
    for (size_t j = 1; j < len; ++j) {
      unsigned char bj = static_cast<unsigned char>(text[i + j]);
      if ((bj & 0xC0) != 0x80) return false;
      cp = (cp << 6) | (bj & 0x3F);
    }
    if (cp < min_cp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
    i += len;
  }
  return true;
}
static bool DecodeJsonStringArray(std::string_view json, std::vector<std::string>* out) {
  out->clear();
  if (!IsValidUtf8(json)) return false;
  auto skip_ws = [&](size_t& pos) {
    while (pos < json.size() &&
           (json[pos] == ' ' || json[pos] == '\t' || json[pos] == '\r' || json[pos] == '\n')) {
      ++pos;
    }
  };
  size_t pos = 0;
  skip_ws(pos);
  if (pos >= json.size() || json[pos] != '[') return false;
  ++pos;
  skip_ws(pos);
  if (pos < json.size() && json[pos] == ']') {
    ++pos;
    skip_ws(pos);
    return pos == json.size();
  }
  while (true) {
    skip_ws(pos);
    if (pos >= json.size() || json[pos] != '"') return false;
    ++pos;
    std::string item;
    bool closed = false;
    while (pos < json.size()) {
      unsigned char c = static_cast<unsigned char>(json[pos++]);
      if (c == '"') { closed = true; break; }
      if (c < 0x20) return false;
      if (c != '\\') { item.push_back(static_cast<char>(c)); continue; }
      if (pos >= json.size()) return false;
      char esc = json[pos++];
      switch (esc) {
        case '"': case '\\': case '/': item.push_back(esc); break;
        case 'b': item.push_back('\b'); break;
        case 'f': item.push_back('\f'); break;
        case 'n': item.push_back('\n'); break;
        case 'r': item.push_back('\r'); break;
        case 't': item.push_back('\t'); break;
        case 'u': {
          uint32_t unit = 0;
          if (!ParseHex4(json, pos, &unit)) return false;
          pos += 4;
          if (unit >= 0xD800 && unit <= 0xDBFF) {
            if (pos + 6 > json.size() || json[pos] != '\\' || json[pos + 1] != 'u') return false;
            uint32_t low = 0;
            if (!ParseHex4(json, pos + 2, &low) || low < 0xDC00 || low > 0xDFFF) return false;
            pos += 6;
            unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
          } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
            return false;
          }
          AppendCodePointUtf8(unit, &item);
          break;
        }
        default: return false;
      }
    }
    if (!closed) return false;
    out->push_back(std::move(item));
    skip_ws(pos);
    if (pos >= json.size()) return false;
    if (json[pos] == ']') {
      ++pos;
      skip_ws(pos);
      return pos == json.size();
    }
    if (json[pos] != ',') return false;
    ++pos;
  }
}
static bool DecodeArgs(std::string_view encoded, std::vector<std::string>* out) {
  std::string decoded;
  return DecodeBase64Url(encoded, &decoded) && DecodeJsonStringArray(decoded, out);
}
static bool ResolveHybridPeerArg(RunConfig* run) {
  if (!run || run->args.empty()) return true;
  std::string& last = run->args.back();
  static constexpr std::string_view kPeerPrefix = "--dartbrew-hybrid=peer:";
  if (last.size() <= kPeerPrefix.size() ||
      last.compare(0, kPeerPrefix.size(), kPeerPrefix) != 0 ||
      last.find('\0') != std::string::npos) {
    return true;
  }
  const size_t port_start = kPeerPrefix.size();
  const size_t port_end = last.find(':', port_start);
  if (port_end == std::string::npos || port_end == port_start ||
      last[port_start] == '0') {
    return true;
  }
  uint16_t port = 0;
  if (!Port(last.substr(port_start, port_end - port_start).c_str(), &port)) {
    return true;
  }
  const size_t token_start = port_end + 1;
  if (last.size() < token_start + 64 ||
      !Hex(last.substr(token_start, 64), 64)) {
    return true;
  }
  const size_t after_token = token_start + 64;
  if (after_token != last.size()) {
    if (last.size() != after_token + 1 + 64 || last[after_token] != ':' ||
        !Hex(last.substr(after_token + 1, 64), 64)) {
      return true;
    }
  }
  if (!run->host ||
      (run->address[0] | run->address[1] | run->address[2] | run->address[3]) ==
          0) {
    return false;
  }
  char ip[16];
  snprintf(ip, sizeof(ip), "%u.%u.%u.%u", run->address[0], run->address[1],
           run->address[2], run->address[3]);
  last.replace(18, 4, ip);
  return true;
}
bool ReadConfig(FILE* config, RunConfig* run) {
  *run = RunConfig();
  if (!config) return false;
  std::string line;
  for (const IdentityKey& key : kIdentity) {
    if (ReadLine(config, &line) != LineStatus::ok) return false;
    const size_t eq = line.find('=');
    if (eq == std::string::npos || line.compare(0, eq, key.name) != 0) return false;
    run->*key.value = line.substr(eq + 1);
  }
  if (run->schema == "2") {
    bool seen_args = false;
    for (;;) {
      const LineStatus status = ReadLine(config, &line);
      if (status == LineStatus::eof) return ResolveHybridPeerArg(run);
      if (status == LineStatus::error) return false;
      if (!run->host && !seen_args && line.rfind("host=", 0) == 0) {
        if (!Host(line.c_str() + 5, run)) return false;
      } else if (run->host && run->host_tls_sha256.empty() && !seen_args &&
                 line.rfind("host_tls=", 0) == 0) {
        const std::string value = line.substr(9);
        if (!Hex(value, 64)) return false;
        run->host_tls_sha256 = value;
      } else if (!seen_args && line.rfind("args=", 0) == 0) {
        if (!DecodeArgs(std::string_view(line).substr(5), &run->args)) return false;
        seen_args = true;
      } else {
        return false;
      }
    }
  }
  return ReadLine(config, &line) == LineStatus::eof &&
         ResolveHybridPeerArg(run);
}
ArgIdentity ReadArgs(int argc, char** argv, const BuildIdentity& build,
                     const uint8_t link_host[4], RunConfig* run) {
  *run = RunConfig();
  static const char kRun[] = "--ctr-run=", kPort[] = "--ctr-host-port=",
                    kHostTls[] = "--ctr-host-tls=",
                    kArgs[] = "--ctr-args=",
                    kVmService[] = "--ctr-vm-service=",
                    kStayResident[] = "--ctr-stay-resident";
  bool seen[kIdentityCount] = {}, any = false, port = false, has_args = false;
  bool has_host_tls = false;
  bool vm_service_enabled = false, vm_service_stay = false;
  uint16_t vm_service_port = 0;
  for (int i = 1; i < argc; ++i) {
    const char* token = argv[i];
    if (strncmp(token, "--ctr-", 6)) continue;
    any = true;
    if (!strncmp(token, kPort, sizeof(kPort) - 1)) {
      if (port || !Port(token + sizeof(kPort) - 1, &run->port)) return ArgIdentity::invalid;
      port = true;
      continue;
    }
    if (!strncmp(token, kHostTls, sizeof(kHostTls) - 1)) {
      const std::string value = token + sizeof(kHostTls) - 1;
      if (has_host_tls || !Hex(value, 64)) return ArgIdentity::invalid;
      has_host_tls = true;
      run->host_tls_sha256 = value;
      continue;
    }
    if (!strncmp(token, kArgs, sizeof(kArgs) - 1)) {
      if (has_args || !DecodeArgs(token + sizeof(kArgs) - 1, &run->args)) {
        return ArgIdentity::invalid;
      }
      has_args = true;
      continue;
    }
    if (!strncmp(token, kVmService, sizeof(kVmService) - 1)) {
      const char* value = token + sizeof(kVmService) - 1;
      unsigned long parsed = 0;
      if (vm_service_enabled ||
          !Number(value, value + strlen(value), 5, 65535, 0, &parsed)) {
        return ArgIdentity::invalid;
      }
      vm_service_enabled = true;
      vm_service_port = static_cast<uint16_t>(parsed);
      continue;
    }
    if (!strcmp(token, kStayResident)) {
      if (vm_service_stay) return ArgIdentity::invalid;
      vm_service_stay = true;
      continue;
    }
    if (strncmp(token, kRun, sizeof(kRun) - 1)) return ArgIdentity::invalid;
    const char* key = token + sizeof(kRun) - 1;
    const char* value = strchr(key, '=');
    if (!value) return ArgIdentity::invalid;
    unsigned index = 0;
    while (index < kIdentityCount &&
           (strlen(kIdentity[index].name) != static_cast<size_t>(value - key) ||
            strncmp(kIdentity[index].name, key, value - key))) ++index;
    if (index == kIdentityCount || seen[index]) return ArgIdentity::invalid;
    seen[index] = true;
    run->*kIdentity[index].value = value + 1;
  }
  if (!any) return ArgIdentity::absent;
  for (unsigned i = 0; i < kIdentityCount; ++i) {
    if (seen[i]) continue;
    if (!kIdentity[i].linked) return ArgIdentity::invalid;
    run->*kIdentity[i].value = build.*kIdentity[i].linked;
  }
  if (run->schema != "2") return ArgIdentity::invalid;
  if (port && (link_host[0] | link_host[1] | link_host[2] | link_host[3])) {
    memcpy(run->address, link_host, 4);
    run->host = true;
  } else {
    run->port = 0;
  }
  if (!run->host_tls_sha256.empty() && !run->host) return ArgIdentity::invalid;
  if (vm_service_stay && !vm_service_enabled) return ArgIdentity::invalid;
  if (vm_service_enabled) {
    if (run->mode == "aot" || !run->host) return ArgIdentity::invalid;
    run->vm_service = {true, vm_service_port, vm_service_stay,
                       !run->host_tls_sha256.empty()};
  }
  if (!ResolveHybridPeerArg(run)) return ArgIdentity::invalid;
  return ArgIdentity::ok;
}
// Strict dotted-decimal IPv4 without leading zeros or trailing characters.
static bool ParseStrictIpv4(const char* text, uint8_t out[4]) {
  if (!text) return false;
  const char* part = text;
  uint8_t parsed[4] = {};
  for (unsigned i = 0; i < 4; ++i) {
    const char* end = i < 3 ? strchr(part, '.') : part + strlen(part);
    if (!end || end == part || static_cast<size_t>(end - part) > 3) {
      return false;
    }
    if (end - part > 1 && part[0] == '0') return false;
    unsigned long octet = 0;
    if (!Number(part, end, 3, 255, 0, &octet)) return false;
    parsed[i] = static_cast<uint8_t>(octet);
    part = end + 1;
  }
  memcpy(out, parsed, sizeof(parsed));
  return true;
}
bool ParseLinkHost(uint32_t netloader_host, int argc, char** argv,
                   uint8_t link_host[4]) {
  memcpy(link_host, &netloader_host, 4);
  if (netloader_host != 0 || argc <= 1 || !argv || !argv[argc - 1]) {
    return false;
  }
  const size_t prefix_len = sizeof(kLinkHostPrefix) - 1;
  const char* trailing = argv[argc - 1];
  if (strncmp(trailing, kLinkHostPrefix, prefix_len) != 0) return false;
  uint8_t parsed[4] = {};
  if (!ParseStrictIpv4(trailing + prefix_len, parsed)) return false;
  if ((parsed[0] | parsed[1] | parsed[2] | parsed[3]) == 0) return false;
  memcpy(link_host, parsed, sizeof(parsed));
  return true;
}
LinkReturnPlan PlanLinkReturn(bool paired, ArgIdentity from_args,
                              const RunConfig& identity) {
  if (!paired) return {};
  if (from_args == ArgIdentity::ok && identity.environment == "hardware" &&
      ValidRunId(identity.run_id)) {
    return {ReturnToLink(identity.run_id, LinkReturn::interrupted),
            ReturnToLink(identity.run_id, LinkReturn::completed)};
  }
  return {ReturnToLink(), std::nullopt};
}
Report::~Report() = default;
void Report::Emit(const std::string& record) {
  Lock lock(mutex_);
  EmitLocked(record);
}
void Report::EmitLocked(const std::string& record) {
  const std::string line = "CTR_RUNTIME " + record + "\n";
  for (FILE* file : {stdout, journal_}) {
    if (fwrite(line.data(), 1, line.size(), file) != line.size() || fflush(file)) failed_ = true;
  }
  if (sink_ && !sink_->Write(line.data(), line.size())) sink_ = nullptr;
}
void Report::EmitSinkOnlyLocked(const std::string& record) {
  const std::string line = "CTR_RUNTIME " + record + "\n";
  if (sink_ && !sink_->Write(line.data(), line.size())) sink_ = nullptr;
}
void Report::Attach(Sink* sink) {
  Lock lock(mutex_);
  sink_ = sink;
}
void Report::Keepalive() {
  Lock lock(mutex_);
  if (sink_ && !sink_->Write("\n", 1)) sink_ = nullptr;
}
void Report::VmService(std::string_view uri, std::string_view tls_sha256) {
  Lock lock(mutex_);
  if (!active_ || ended_) return;
  FlushStdioLocked();
  std::string record = "{\"event\":\"vm_service\",\"run_id\":" + Quote(run_) +
                       ",\"uri\":" + Quote(uri);
  if (!tls_sha256.empty()) {
    record += ",\"tls_sha256\":" + Quote(tls_sha256);
  }
  record += "}";
  EmitSinkOnlyLocked(record);
}
void Report::IsolateState(std::string_view state) {
  Lock lock(mutex_);
  if (!active_ || ended_) return;
  FlushStdioLocked();
  EmitSinkOnlyLocked("{\"event\":\"isolate_state\",\"run_id\":" + Quote(run_) +
                     ",\"state\":" + Quote(state) + "}");
}
bool Report::Begin(const RunConfig& run, FILE* journal, const BuildIdentity& build,
                   const std::string& notice, bool external_kernel) {
  if (active_ || !journal) return false;
  const bool identity_ok =
      external_kernel
          ? (strcmp(build.mode, "jit") == 0 && run.mode == "jit" &&
             ValidFixture(run.fixture))
          : (run.fixture == build.fixture && run.mode == build.mode &&
             run.build_id == build.build_id);
  if ((run.schema != "1" && run.schema != "2") || (run.host && run.schema != "2") ||
      !Hex(run.run_id, 32) || !identity_ok ||
      run.compatibility != build.compatibility || !Hex(run.compatibility, 64) ||
      !Hex(run.artifact_sha256, 64) || !Hex(run.build_id, 64) ||
      (run.environment != "hardware" && run.environment != "azahar" &&
       run.environment != "host")) return false;
  if (run.mode != "aot" && run.mode != "jit") return false;
  journal_ = journal;
  run_ = run.run_id;
  active_ = true;
  // The schema is a number; every other value is a string.
  std::string begin = "{\"event\":\"begin\",\"schema\":" + run.schema;
  for (unsigned i = 1; i < kIdentityCount; ++i)
    begin += "," + Quote(kIdentity[i].name) + ":" + Quote(run.*kIdentity[i].value);
  Emit(begin + "}");
  if (!failed_ && !notice.empty()) Output(notice.c_str());
  return !failed_;
}
// The length of text without a UTF-8 sequence cut off at its end.
static size_t WholeCharacters(std::string_view text) {
  for (size_t back = 1; back <= 3 && back <= text.size(); ++back) {
    const unsigned char c = text[text.size() - back];
    if ((c & 0xC0) == 0x80) continue;
    const size_t length = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : c >= 0xC0 ? 2 : 1;
    return length > back ? text.size() - back : text.size();
  }
  return text.size();
}
void Report::OutputRecordLocked(std::string_view text, bool continues,
                                bool is_stderr) {
  std::string record =
      "{\"event\":\"output\",\"run_id\":" + Quote(run_) + ",\"text\":" + Quote(text);
  if (is_stderr) record += ",\"stream\":\"stderr\"";
  record += continues ? ",\"continues\":true}" : "}";
  EmitLocked(record);
}
void Report::OutputLocked(std::string_view text) {
  while (text.size() > kOutputChunk) {
    const size_t cut = WholeCharacters(text.substr(0, kOutputChunk));
    OutputRecordLocked(text.substr(0, cut), true);
    text.remove_prefix(cut);
  }
  OutputRecordLocked(text, false);
}
// Emits a full stream buffer as a continued record. Called only when more of
// the line is about to be appended, so the record that continues it is never
// empty.
void Report::ContinueLocked(int stream) {
  EndContinuationLocked(stream);
  std::string& line = stdio_[stream];
  const size_t cut = WholeCharacters(line);
  OutputRecordLocked(std::string_view(line).substr(0, cut), true, stream == 1);
  line.erase(0, cut);
  continued_ = stream;
}
// Ends another stream's open continuation with its remaining bytes, so no
// other record comes between a continued record and its continuation.
void Report::EndContinuationLocked(int stream) {
  if (continued_ < 0 || continued_ == stream) return;
  const int open = continued_;
  std::string& line = stdio_[open];
  continued_ = -1;
  OutputRecordLocked(line, false, open == 1);
  line.clear();
}
void Report::FlushStdioLocked() {
  EndContinuationLocked(-1);
  for (int stream = 0; stream < 2; ++stream) {
    std::string& line = stdio_[stream];
    if (line.empty()) continue;
    OutputRecordLocked(line, false, stream == 1);
    line.clear();
  }
}
void Report::Output(const char* text) {
  Lock lock(mutex_);
  if (!active_ || ended_) { failed_ = true; return; }
  FlushStdioLocked();
  OutputLocked(text);
}
void Report::Flush() {
  Lock lock(mutex_);
  if (active_ && !ended_) FlushStdioLocked();
}
void Report::Stdio(int fd, const char* data, size_t size) {
  Lock lock(mutex_);
  if (!active_ || ended_ || (fd != 1 && fd != 2)) { failed_ = true; return; }
  const int stream = fd - 1;
  std::string& line = stdio_[stream];
  while (size) {
    const char* newline = static_cast<const char*>(memchr(data, '\n', size));
    for (size_t take = newline ? static_cast<size_t>(newline - data) : size; take;) {
      if (line.size() == kOutputChunk) ContinueLocked(stream);
      const size_t count = std::min(take, kOutputChunk - line.size());
      line.append(data, count);
      data += count;
      size -= count;
      take -= count;
    }
    if (!newline) break;
    EndContinuationLocked(stream);
    OutputRecordLocked(line, false, stream == 1);
    line.clear();
    continued_ = -1;
    ++data;
    --size;
  }
}
Outcome Report::End(const Completion& completion, bool cleanup) {
  Lock lock(mutex_);
  if (!active_ || ended_) return Outcome::fail;
  Outcome execution = completion.outcome;
  FlushStdioLocked();
  if (!cleanup || failed_) execution = Outcome::fail;
  const char* outcome = execution == Outcome::pass ? "pass" : execution == Outcome::fail ? "fail" : "incomplete";
  EmitLocked("{\"event\":\"assert\",\"run_id\":" + Quote(run_) +
             ",\"name\":\"cleanup\",\"status\":" + Quote(cleanup ? "pass" : "fail") + "}");
  if (failed_) { execution = Outcome::fail; outcome = "fail"; }
  std::string code = completion.exit_code
      ? ",\"exit_code\":" + std::to_string(*completion.exit_code) : "";
  EmitLocked("{\"event\":\"terminal\",\"run_id\":" + Quote(run_) + ",\"outcome\":" + Quote(outcome) +
             ",\"assertions\":1" + code + "}");
  ended_ = true;
  return failed_ ? Outcome::fail : execution;
}
}
