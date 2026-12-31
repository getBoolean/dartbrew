#include "report.h"
#include <algorithm>
#include <cassert>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {
const std::string hash(64, 'a');
const std::string run_id(32, 'b');
const ctr::BuildIdentity build = {"hello", "jit", hash.c_str(), hash.c_str()};

std::string Identity(const char* schema) {
  return std::string("schema=") + schema + "\nrun_id=" + run_id +
      "\nfixture=hello\nmode=jit\ncompatibility=" + hash + "\nartifact_sha256=" + hash +
      "\nbuild_id=" + hash + "\nenvironment=host\n";
}
FILE* Text(const std::string& text) {
  FILE* file = tmpfile();
  assert(file && fputs(text.c_str(), file) >= 0);
  rewind(file);
  return file;
}
std::string Contents(FILE* file) {
  std::string text;
  rewind(file);
  for (int c; (c = fgetc(file)) != EOF;) text += static_cast<char>(c);
  return text;
}
bool Read(const std::string& text, ctr::RunConfig* run) {
  FILE* config = Text(text);
  bool ok = ctr::ReadConfig(config, run);
  fclose(config);
  return ok;
}
struct Recorder final : ctr::Sink {
  bool Write(const char* data, size_t size) override {
    if (broken) return false;
    text.append(data, size);
    return true;
  }
  std::string text;
  bool broken = false;
};
ctr::ArgIdentity Args(std::initializer_list<const char*> tokens, const uint8_t host[4],
                      ctr::RunConfig* run) {
  char* argv[16] = {};
  int argc = 0;
  argv[argc++] = const_cast<char*>("sdmc:/3ds/hello.3dsx");
  for (const char* token : tokens) argv[argc++] = const_cast<char*>(token);
  return ctr::ReadArgs(argc, argv, build, host, run);
}

const ctr::Completion passed = {ctr::Outcome::pass, std::nullopt};

void SchemaOneBegin() {
  ctr::RunConfig run;
  assert(Read(Identity("1"), &run));
  FILE* journal = tmpfile();
  assert(journal);
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  report.Output("quotes\" slash\\ and\nstack");
  assert(report.End(passed, true) == ctr::Outcome::pass);
  long size = ftell(journal);
  assert(report.End(passed, true) == ctr::Outcome::fail);
  assert(ftell(journal) == size);
  // Schema 1 keeps the exact begin record shape.
  assert(Contents(journal).rfind("CTR_RUNTIME {\"event\":\"begin\",\"schema\":1,\"run_id\":\"" +
                                 run_id + "\",", 0) == 0);
  ctr::Report mismatch;
  assert(!mismatch.Begin(run, journal, {"hello", "aot", hash.c_str(), hash.c_str()}));
  fclose(journal);
}

void ConfigSchemas() {
  ctr::RunConfig run;
  assert(Read(Identity("1"), &run) && !run.host);
  assert(Read(Identity("2"), &run) && !run.host);
  assert(Read(Identity("2") + "host=192.168.1.5:17491\n", &run) && run.host);
  assert(run.address[0] == 192 && run.address[1] == 168 && run.address[2] == 1 &&
         run.address[3] == 5 && run.port == 17491);
  assert(Read(Identity("2") + "host=127.0.0.1:1\n", &run) && run.host && run.port == 1);
  // The ninth line exists only in schema 2 and must be host=.
  assert(!Read(Identity("2") + "port=17491\n", &run));
  assert(!Read(Identity("1") + "host=127.0.0.1:17491\n", &run));
  assert(!Read(Identity("2") + "host=127.0.0.1:17491\nhost=127.0.0.1:17491\n", &run));
  assert(!Read(Identity("2") + "host=127.0.0.1:17491", &run));
  for (const char* bad : {"256.0.0.1:1", "1.2.3:4", "1.2.3.4", "1.2.3.4:0", "1.2.3.4:65536",
                          "1.2.3.4:+1", "1.2.3.4:1x", " 1.2.3.4:1", "1..3.4:1", "1.2.3.4.5:1",
                          "1.2.3.0004:1"}) {
    assert(!Read(Identity("2") + "host=" + bad + "\n", &run));
  }
  // Unknown schemas still fail when the launcher validates identity.
  FILE* journal = tmpfile();
  assert(Read(Identity("3"), &run));
  ctr::Report report;
  assert(!report.Begin(run, journal, build));
  assert(Contents(journal).empty());
  fclose(journal);
}

void SchemaTwoBegin(const std::string& text) {
  ctr::RunConfig run;
  assert(Read(text, &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  assert(report.End(passed, true) == ctr::Outcome::pass);
  assert(Contents(journal).rfind("CTR_RUNTIME {\"event\":\"begin\",\"schema\":2,\"run_id\":\"" +
                                 run_id + "\",", 0) == 0);
  fclose(journal);
}

void LinkedOutput() {
  ctr::RunConfig run;
  assert(Read(Identity("2") + "host=10.0.0.2:17491\n", &run));
  FILE* journal = tmpfile();
  Recorder link;
  ctr::Report report;
  report.Attach(&link);
  // A failed connection is reported only after begin, as the first output record.
  assert(report.Begin(run, journal, build, "host link failed: connect refused"));
  report.Keepalive();
  report.Output("hello");
  assert(report.End(passed, true) == ctr::Outcome::pass);
  std::string records = Contents(journal);
  std::string begin = records.substr(0, records.find('\n') + 1);
  std::string expected_output = "CTR_RUNTIME {\"event\":\"output\",\"run_id\":\"" + run_id +
      "\",\"text\":\"host link failed: connect refused\"}\n";
  assert(records.compare(begin.size(), expected_output.size(), expected_output) == 0);
  // Every record reaches the link; the keepalive reaches only the link.
  size_t keepalive = begin.size() + expected_output.size();
  assert(link.text == records.substr(0, keepalive) + "\n" + records.substr(keepalive));
  assert(records.find("\n\n") == std::string::npos);
  fclose(journal);

  // A link that stops accepting writes is dropped without failing the run.
  journal = tmpfile();
  Recorder lost;
  ctr::Report dropped;
  dropped.Attach(&lost);
  assert(dropped.Begin(run, journal, build));
  lost.broken = true;
  dropped.Output("after loss");
  lost.broken = false;
  dropped.Keepalive();
  assert(dropped.End(passed, true) == ctr::Outcome::pass);
  assert(lost.text.find("after loss") == std::string::npos);
  assert(lost.text.find("terminal") == std::string::npos);
  assert(Contents(journal).find("terminal") != std::string::npos);
  fclose(journal);
}

void ArgvIdentity() {
  const uint8_t host[4] = {192, 168, 1, 5};
  const uint8_t none[4] = {};
  const std::string id = "--ctr-run=run_id=" + run_id;
  const std::string sha = "--ctr-run=artifact_sha256=" + hash;
  ctr::RunConfig run;
  assert(Args({}, host, &run) == ctr::ArgIdentity::absent);
  assert(Args({"user-argument"}, host, &run) == ctr::ArgIdentity::absent);
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware",
               "--ctr-host-port=17491"}, host, &run) == ctr::ArgIdentity::ok);
  assert(run.host && run.port == 17491 && !memcmp(run.address, host, 4));
  assert(run.schema == "2" && run.run_id == run_id && run.fixture == "hello" &&
         run.mode == "jit" && run.compatibility == hash && run.artifact_sha256 == hash &&
         run.build_id == hash && run.environment == "hardware");
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  fclose(journal);
  // Linked identity values may be repeated and must then match at Begin.
  assert(Args({"--ctr-run=fixture=other", "--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware"}, host, &run) == ctr::ArgIdentity::ok);
  assert(!run.host && run.fixture == "other");
  journal = tmpfile();
  ctr::Report mismatch;
  assert(!mismatch.Begin(run, journal, build));
  fclose(journal);
  // Without a netloader address, a port token gives no host.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware",
               "--ctr-host-port=17491"}, none, &run) == ctr::ArgIdentity::ok && !run.host);
  // Malformed identity never falls back to the cfg file.
  const std::initializer_list<const char*> invalid[] = {
      {"--ctr-run=schema=1", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware"},
      {"--ctr-run=schema=2", sha.c_str(), "--ctr-run=environment=hardware"},
      {"--ctr-run=schema=2", id.c_str(), id.c_str(), sha.c_str(), "--ctr-run=environment=hardware"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-run=color=red"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-run"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-host-port=0"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-host-port=99999"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-host-port=1",
       "--ctr-host-port=2"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware", "--ctr-other=1"},
      {"--ctr-host-port=17491"},
  };
  for (const auto& tokens : invalid) assert(Args(tokens, host, &run) == ctr::ArgIdentity::invalid);
}

void ApplicationArgs() {
  const uint8_t host[4] = {192, 168, 1, 5};
  const std::string id = "--ctr-run=run_id=" + run_id;
  const std::string sha = "--ctr-run=artifact_sha256=" + hash;
  // Base64url(JSON(["hello world","","--ctr-run=x","caf\u00e9","😀"]))
  // JSON: ["hello world","","--ctr-run=x","café","😀"]
  const std::string encoded =
      "WyJoZWxsbyB3b3JsZCIsIiIsIi0tY3RyLXJ1bj14IiwiY2Fmw6kiLCLwn5iAIl0";
  const std::vector<std::string> expected = {
      "hello world", "", "--ctr-run=x", "caf\xC3\xA9", "\xF0\x9F\x98\x80"};

  // 1. Config file with host= and args=, and with args= alone.
  ctr::RunConfig run;
  assert(Read(Identity("2") + "host=127.0.0.1:17491\nargs=" + encoded + "\n", &run));
  assert(run.host && run.port == 17491 && run.args == expected);
  assert(Read(Identity("2") + "args=" + encoded + "\n", &run));
  assert(!run.host && run.args == expected);
  // Empty array is valid.
  assert(Read(Identity("2") + "args=W10\n", &run) && run.args.empty());
  // Surrogate pair escape (\uD83D\uDE00 -> 😀) and NUL escape (\u0000).
  // JSON: ["\uD83D\uDE00","a\u0000b"]
  assert(Read(Identity("2") + "args=WyJcdUQ4M0RcdURFMDAiLCJhXHUwMDAwYiJd\n", &run));
  assert(run.args.size() == 2);
  assert(run.args[0] == "\xF0\x9F\x98\x80");
  assert(run.args[1].size() == 3 && run.args[1][0] == 'a' && run.args[1][1] == '\0' &&
         run.args[1][2] == 'b');

  // 2. Netloader --ctr-args= token.
  const std::string arg_token = "--ctr-args=" + encoded;
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware",
               "--ctr-host-port=17491", arg_token.c_str()}, host, &run) == ctr::ArgIdentity::ok);
  assert(run.args == expected);

  // 3. Reject invalid/duplicate/out-of-order/schema-1/oversize args.
  assert(!Read(Identity("1") + "args=" + encoded + "\n", &run));
  assert(!Read(Identity("2") + "args=" + encoded + "\nhost=127.0.0.1:17491\n", &run));
  assert(!Read(Identity("2") + "args=" + encoded + "\nargs=" + encoded + "\n", &run));
  assert(!Read(Identity("2") + "args=\n", &run));
  assert(!Read(Identity("2") + "args=not*base64\n", &run));
  assert(!Read(Identity("2") + "args=e30\n", &run)); // "{}" not an array
  assert(!Read(Identity("2") + "args=WzFd\n", &run)); // "[1]" non-string element
  assert(!Read(Identity("2") + "args=WyJcdUQ4MDAiXQ\n", &run)); // lone surrogate
  assert(!Read(Identity("2") + "args=" + std::string(ctr::kMaxEncodedArgs + 1, 'A') + "\n", &run));
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(), "--ctr-run=environment=hardware",
               arg_token.c_str(), arg_token.c_str()}, host, &run) == ctr::ArgIdentity::invalid);
  assert(Args({"--ctr-args=W10"}, host, &run) == ctr::ArgIdentity::invalid);
}
std::string OutputRecord(const std::string& text, bool is_stderr = false) {
  return "CTR_RUNTIME {\"event\":\"output\",\"run_id\":\"" + run_id + "\",\"text\":\"" + text +
      (is_stderr ? "\",\"stream\":\"stderr\"}\n" : "\"}\n");
}

// stdout and stderr bytes become one output record per line, in order with
// print records; a partial line is flushed before the next print and at End.
void StandardStreams() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  const std::string begin = Contents(journal);
  report.Stdio(1, "one\ntw", 6);
  report.Stdio(1, "o\n", 2);
  report.Stdio(2, "err\n", 4);
  report.Stdio(1, "partial", 7);
  report.Output("print");
  report.Stdio(2, "tail", 4);
  assert(report.End({ctr::Outcome::pass, 0}, true) == ctr::Outcome::pass);
  const std::string records = Contents(journal).substr(begin.size());
  const std::string expected = OutputRecord("one") + OutputRecord("two") +
      OutputRecord("err", true) + OutputRecord("partial") + OutputRecord("print") +
      OutputRecord("tail", true);
  assert(records.compare(0, expected.size(), expected) == 0);
  // exit(0) carries its code on the terminal record.
  assert(records.find("\"outcome\":\"pass\",\"assertions\":1,\"exit_code\":0}") != std::string::npos);
  fclose(journal);
}

void InvalidUtf8Sanitized() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  const char raw[] = {'a', '\xFF', '\x80', 'b', '\n'};
  report.Stdio(1, raw, sizeof(raw));

  // Overlong 2-, 3-, and 4-byte UTF-8 encodings.
  const char overlong2[] = {'\xC0', '\xAF', '\xC1', '\xBF', '\n'};
  report.Stdio(1, overlong2, sizeof(overlong2));
  const char overlong3[] = {'\xE0', '\x80', '\xAF', '\n'};
  report.Stdio(1, overlong3, sizeof(overlong3));
  const char overlong4[] = {'\xF0', '\x80', '\x80', '\xAF', '\n'};
  report.Stdio(1, overlong4, sizeof(overlong4));

  // UTF-8 surrogates (U+D800 and U+DFFF).
  const char surrogates[] = {'\xED', '\xA0', '\x80', '\xED', '\xBF', '\xBF', '\n'};
  report.Stdio(1, surrogates, sizeof(surrogates));

  // Code point above U+10FFFF (U+110000).
  const char above_max[] = {'\xF4', '\x90', '\x80', '\x80', '\n'};
  report.Stdio(1, above_max, sizeof(above_max));

  // Truncated multi-byte sequences at end of record.
  const char trunc2[] = {'x', '\xC3', '\n'};
  report.Stdio(1, trunc2, sizeof(trunc2));
  const char trunc3[] = {'y', '\xE2', '\x82', '\n'};
  report.Stdio(1, trunc3, sizeof(trunc3));
  const char trunc4[] = {'z', '\xF0', '\x9F', '\x98', '\n'};
  report.Stdio(1, trunc4, sizeof(trunc4));

  // Valid 2-, 3-, and 4-byte UTF-8 sequences pass through unchanged.
  const char valid_utf8[] = "\xC3\xA9\xE2\x82\xAC\xF0\x9F\x98\x80\n";
  report.Stdio(1, valid_utf8, sizeof(valid_utf8) - 1);

  assert(report.End(passed, true) == ctr::Outcome::pass);
  const std::string rep = "\xEF\xBF\xBD";
  const std::string out = Contents(journal);
  assert(out.find(OutputRecord("a" + rep + rep + "b")) != std::string::npos);
  assert(out.find(OutputRecord(rep + rep + rep + rep)) != std::string::npos);
  assert(out.find(OutputRecord(rep + rep + rep)) != std::string::npos);
  assert(out.find(OutputRecord(rep + rep + rep + rep + rep + rep)) != std::string::npos);
  assert(out.find(OutputRecord("x" + rep)) != std::string::npos);
  assert(out.find(OutputRecord("y" + rep + rep)) != std::string::npos);
  assert(out.find(OutputRecord("z" + rep + rep + rep)) != std::string::npos);
  assert(out.find(OutputRecord("\xC3\xA9\xE2\x82\xAC\xF0\x9F\x98\x80")) != std::string::npos);
  fclose(journal);
}

void ReadLineEdgeCases() {
  ctr::RunConfig run;
  // CRLF line endings are stripped cleanly for schema 2 and host=.
  const std::string crlf =
      "schema=2\r\nrun_id=" + run_id + "\r\nfixture=hello\r\nmode=jit\r\n"
      "compatibility=" + hash + "\r\nartifact_sha256=" + hash + "\r\n"
      "build_id=" + hash + "\r\nenvironment=host\r\nhost=127.0.0.1:17491\r\n";
  assert(Read(crlf, &run));
  assert(run.schema == "2" && run.run_id == run_id && run.fixture == "hello" &&
         run.mode == "jit" && run.environment == "host" && run.host &&
         run.port == 17491);

  // Exact kMaxConfigLine (4096) bytes before LF is accepted by ReadConfig
  // (and later rejected by Report::Begin as an invalid run_id).
  const std::string prefix = "run_id=";
  const std::string exact_line =
      "schema=2\n" + prefix + std::string(ctr::kMaxConfigLine - prefix.size(), 'b') +
      "\nfixture=hello\nmode=jit\ncompatibility=" + hash +
      "\nartifact_sha256=" + hash + "\nbuild_id=" + hash + "\nenvironment=host\n";
  assert(Read(exact_line, &run));
  assert(run.run_id.size() == ctr::kMaxConfigLine - prefix.size());

  // kMaxConfigLine + 1 (4097) bytes before LF is rejected by ReadLine.
  const std::string overlong_line =
      "schema=2\n" + prefix + std::string(ctr::kMaxConfigLine - prefix.size() + 1, 'b') +
      "\nfixture=hello\nmode=jit\ncompatibility=" + hash +
      "\nartifact_sha256=" + hash + "\nbuild_id=" + hash + "\nenvironment=host\n";
  assert(!Read(overlong_line, &run));

  // Missing trailing LF on the last line is rejected.
  const std::string no_trailing_lf = Identity("1").substr(0, Identity("1").size() - 1);
  assert(!Read(no_trailing_lf, &run));
}

void Base64UrlAndJsonArgsEdgeCases() {
  ctr::RunConfig run;
  // Valid base64url characters '-' (62) and '_' (63): [">"] -> WyI-Il0, ["?"] -> WyI_Il0.
  assert(Read(Identity("2") + "args=WyI-Il0\n", &run));
  assert(run.args == std::vector<std::string>{">"});
  assert(Read(Identity("2") + "args=WyI_Il0\n", &run));
  assert(run.args == std::vector<std::string>{"?"});

  // Valid JSON standard escapes: \" \\ \/ \b \f \n \r \t.
  // JSON: ["\"\\\/\b\f\n\r\t"]
  assert(Read(Identity("2") + "args=WyJcIlxcXC9cYlxmXG5cclx0Il0\n", &run));
  assert(run.args.size() == 1);
  assert(run.args[0] == std::string("\"\\/\b\f\n\r\t", 8));

  // DecodeBase64Url rejections: rem == 1, non-zero trailing bits for rem == 2
  // and rem == 3, and standard base64 characters '+', '/', '='.
  const char* bad_encoded[] = {
      "A",          // rem == 1
      "W10AA",      // rem == 1
      "WyIiXR",     // rem == 2 with non-zero trailing bits (valid is WyIiXQ -> [""])
      "WyJhIl1",    // rem == 3 with non-zero trailing bits (valid is WyJhIl0 -> ["a"])
      "WyI+Il0",    // '+' rejected (must be '-')
      "WyI/Il0",    // '/' rejected (must be '_')
      "W10=",       // '=' padding rejected
  };
  for (const char* bad : bad_encoded) {
    assert(!Read(Identity("2") + "args=" + bad + "\n", &run));
  }

  // DecodeJsonStringArray rejections: invalid UTF-8, unescaped < 0x20,
  // trailing comma, trailing garbage, lone low surrogate, broken surrogate pair.
  const char* bad_json_args[] = {
      "WyL_Il0",                   // ["\xFF"] invalid UTF-8
      "WyJhCmIiXQ",                // ["a\nb"] unescaped LF
      "WyJhAQIiXQ",                // ["a\x01\x02"] unescaped control bytes
      "WyJhIixd",                  // ["a",] trailing comma
      "W114",                      // []x trailing garbage
      "WyJhIl0gZ2FyYmFnZQ",        // ["a"] garbage
      "WyJcdURDMDAiXQ",            // ["\uDC00"] lone low surrogate
      "WyJcdUQ4MDBcdTAwNDEiXQ",    // ["\uD800\u0041"] broken surrogate pair
      "WyJcdUQ4MDBhYmMiXQ",        // ["\uD800abc"] missing low surrogate
      "WyJhYmM",                   // ["abc unterminated string
      "WyJceCJd",                  // ["\x"] unknown escape
  };
  for (const char* bad : bad_json_args) {
    assert(!Read(Identity("2") + "args=" + bad + "\n", &run));
  }
}

void ReportStateAndEndEdgeCases() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));

  // Output before Begin marks the report failed so Begin returns false.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    report.Output("too early");
    assert(!report.Begin(run, journal, build));
    assert(report.End(passed, true) == ctr::Outcome::fail);
    fclose(journal);
  }

  // Stdio before Begin marks the report failed so Begin returns false.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    report.Stdio(1, "too early\n", 10);
    assert(!report.Begin(run, journal, build));
    fclose(journal);
  }

  // Stdio on invalid fd emits nothing and fails the run at End.
  for (int bad_fd : {-1, 0, 3}) {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    const long after_begin = ftell(journal);
    report.Stdio(bad_fd, "bad\n", 4);
    assert(ftell(journal) == after_begin);
    assert(report.End(passed, true) == ctr::Outcome::fail);
    assert(Contents(journal).find("\"outcome\":\"fail\"") != std::string::npos);
    fclose(journal);
  }

  // Output and Stdio after End write nothing further to the journal.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    assert(report.End(passed, true) == ctr::Outcome::pass);
    const long after_end = ftell(journal);
    report.Output("late print");
    report.Stdio(1, "late stdout\n", 12);
    report.Stdio(2, "late stderr\n", 12);
    assert(ftell(journal) == after_end);
    fclose(journal);
  }

  // End(..., cleanup=false) never emits outcome:pass with cleanup:fail.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    assert(report.End(passed, false) == ctr::Outcome::fail);
    const std::string text = Contents(journal);
    assert(text.find("\"name\":\"cleanup\",\"status\":\"fail\"") != std::string::npos);
    assert(text.find("\"outcome\":\"fail\"") != std::string::npos);
    assert(text.find("\"outcome\":\"pass\"") == std::string::npos);
    fclose(journal);
  }

  // End({Outcome::incomplete}, true) emits cleanup:pass and outcome:incomplete.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    assert(report.End({ctr::Outcome::incomplete, std::nullopt}, true) ==
           ctr::Outcome::incomplete);
    const std::string text = Contents(journal);
    assert(text.find("\"name\":\"cleanup\",\"status\":\"pass\"") != std::string::npos);
    assert(text.find("\"outcome\":\"incomplete\"") != std::string::npos);
    assert(text.find("exit_code") == std::string::npos);
    fclose(journal);
  }

  // End({Outcome::incomplete}, false) degrades to fail.
  {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    assert(report.End({ctr::Outcome::incomplete, std::nullopt}, false) ==
           ctr::Outcome::fail);
    const std::string text = Contents(journal);
    assert(text.find("\"name\":\"cleanup\",\"status\":\"fail\"") != std::string::npos);
    assert(text.find("\"outcome\":\"fail\"") != std::string::npos);
    fclose(journal);
  }
}

void LaunchEncodeEdgeCases() {
  uint32_t block[ctr::kArgBytes / 4];

  // Exact fit: 4-byte count + "sdmc:" (5) + path (1014) + NUL (1) == 1024.
  ctr::Launch exact_path = {std::string(1014, 'p'), {}};
  assert(exact_path.encode(block));
  assert(block[0] == 1);

  // One byte over kArgBytes via path is rejected.
  ctr::Launch overflow_path = {std::string(1015, 'p'), {}};
  assert(!overflow_path.encode(block));

  // Exact fit via path + arg: 4 + (5 + 4 + 1) + (1009 + 1) == 1024.
  ctr::Launch exact_arg = {"/a.x", {std::string(1009, 'q')}};
  assert(exact_arg.encode(block));
  assert(block[0] == 2);

  // One byte over kArgBytes via arg is rejected.
  ctr::Launch overflow_arg = {"/a.x", {std::string(1010, 'q')}};
  assert(!overflow_arg.encode(block));

  // Embedded NUL byte in path or arg is rejected.
  std::string nul_path = "/app";
  nul_path.push_back('\0');
  nul_path.append(".3dsx");
  assert(!(ctr::Launch{nul_path, {}}).encode(block));

  std::string nul_arg = "ab";
  nul_arg.push_back('\0');
  nul_arg.append("cd");
  assert(!(ctr::Launch{"/app.3dsx", {nul_arg}}).encode(block));
}

// A prompt written without a newline is shown before the program reads stdin.
void PromptFlush() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  report.Stdio(1, "Name: ", 6);
  report.Flush();
  assert(Contents(journal).find(OutputRecord("Name: ")) != std::string::npos);
  report.Flush();  // Nothing pending: no empty record.
  assert(report.End(passed, true) == ctr::Outcome::pass);
  assert(Contents(journal).find(OutputRecord("")) == std::string::npos);
  fclose(journal);
}

// exit(n) with n != 0 fails carrying n; without a code the terminal is unchanged.
void ExitCodes() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report exited;
  assert(exited.Begin(run, journal, build));
  assert(exited.End({ctr::Outcome::fail, 3}, true) == ctr::Outcome::fail);
  assert(Contents(journal).find("\"outcome\":\"fail\",\"assertions\":1,\"exit_code\":3}") !=
         std::string::npos);
  fclose(journal);
  journal = tmpfile();
  ctr::Report plain;
  assert(plain.Begin(run, journal, build));
  assert(plain.End(passed, true) == ctr::Outcome::pass);
  assert(Contents(journal).find("exit_code") == std::string::npos);
  fclose(journal);
}

// A minimal JSON reader for the shared verdict vectors.
struct Json {
  std::string text;  // A string's value, or a number or literal as written.
  std::vector<std::pair<std::string, Json>> members;
  std::vector<Json> items;
  const Json* Find(const std::string& key) const {
    for (const auto& [name, value] : members)
      if (name == key) return &value;
    return nullptr;
  }
};
void AppendUtf8(unsigned code, std::string* out) {
  assert(code < 0xD800 || code > 0xDFFF);
  if (code < 0x80) {
    *out += static_cast<char>(code);
  } else if (code < 0x800) {
    *out += static_cast<char>(0xC0 | code >> 6);
    *out += static_cast<char>(0x80 | (code & 0x3F));
  } else {
    *out += static_cast<char>(0xE0 | code >> 12);
    *out += static_cast<char>(0x80 | (code >> 6 & 0x3F));
    *out += static_cast<char>(0x80 | (code & 0x3F));
  }
}
Json Parse(const char*& p) {
  while (strchr(" \t\r\n", *p) && *p) ++p;
  Json value;
  if (*p == '{' || *p == '[') {
    const char close = *p == '{' ? '}' : ']';
    for (++p;;) {
      while (strchr(" \t\r\n,", *p) && *p) ++p;
      if (*p == close) { ++p; return value; }
      if (close == ']') { value.items.push_back(Parse(p)); continue; }
      std::string key = Parse(p).text;
      while (*p != ':') ++p;
      ++p;
      value.members.emplace_back(key, Parse(p));
    }
  }
  if (*p != '"') {
    while (*p && !strchr(",]} \t\r\n", *p)) value.text += *p++;
    return value;
  }
  for (++p; *p != '"'; ++p) {
    if (*p != '\\') { value.text += *p; continue; }
    switch (*++p) {
      case 'n': value.text += '\n'; break;
      case 't': value.text += '\t'; break;
      case 'u': AppendUtf8(static_cast<unsigned>(std::stoul(std::string(p + 1, 4), nullptr, 16)),
                           &value.text);
                p += 4;
                break;
      default: value.text += *p;
    }
  }
  ++p;
  return value;
}

// Every vector with stdout: the launcher writes it to fd 1, ends the run as a
// pass, and produces exactly the vector's record lines.
void SharedVectors(const char* path) {
  std::ifstream file(path, std::ios::binary);
  assert(file);
  const std::string source((std::istreambuf_iterator<char>(file)), {});
  const char* cursor = source.c_str();
  const Json vectors = Parse(cursor);
  unsigned checked = 0;
  for (const Json& vector : vectors.Find("cases")->items) {
    const Json* stdout_text = vector.Find("stdout");
    if (!stdout_text) continue;
    const Json& id = *vector.Find("identity");
    ctr::RunConfig run;
    run.schema = id.Find("schema")->text;
    run.run_id = id.Find("run_id")->text;
    run.fixture = id.Find("fixture")->text;
    run.mode = id.Find("mode")->text;
    run.compatibility = id.Find("compatibility")->text;
    run.artifact_sha256 = id.Find("artifact_sha256")->text;
    run.build_id = id.Find("build_id")->text;
    run.environment = id.Find("environment")->text;
    const ctr::BuildIdentity linked = {run.fixture.c_str(), run.mode.c_str(),
                                       run.compatibility.c_str(), run.build_id.c_str()};
    std::string expected;
    for (const Json& line : vector.Find("lines")->items) expected += line.text + "\n";
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, linked));
    report.Stdio(1, stdout_text->text.data(), stdout_text->text.size());
    assert(report.End(passed, true) == ctr::Outcome::pass);
    assert(Contents(journal) == expected);
    fclose(journal);
    ++checked;
  }
  assert(checked > 0);
}

// Counts the bytes of record text that reach it; record text here is plain.
struct TextCounter final : ctr::Sink {
  bool Write(const char* data, size_t size) override {
    const std::string line(data, size);
    const size_t text = line.find("\"text\":\"");
    if (text != std::string::npos) {
      const size_t start = text + 8;
      bytes += line.find('"', start) - start;
    }
    return true;
  }
  size_t bytes = 0;
};

// Output records after begin, as journal lines.
std::vector<std::string> Records(FILE* journal) {
  std::vector<std::string> lines;
  const std::string text = Contents(journal);
  for (size_t start = text.find('\n') + 1, end; (end = text.find('\n', start)) != std::string::npos;
       start = end + 1) {
    lines.push_back(text.substr(start, end + 1 - start));
  }
  return lines;
}
std::string Continued(const std::string& text) {
  return "CTR_RUNTIME {\"event\":\"output\",\"run_id\":\"" + run_id + "\",\"text\":\"" + text +
      "\",\"continues\":true}\n";
}

// A line of exactly one chunk is one record, with no empty continuation.
void ExactChunk() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  const std::string chunk(ctr::kOutputChunk, 'x');
  for (const std::string& written : {chunk + "\n", chunk}) {
    FILE* journal = tmpfile();
    ctr::Report report;
    assert(report.Begin(run, journal, build));
    report.Stdio(1, written.data(), written.size());
    assert(report.End(passed, true) == ctr::Outcome::pass);
    const std::vector<std::string> records = Records(journal);
    assert(records.size() == 3 && records[0] == OutputRecord(chunk));
    fclose(journal);
  }
}

// At most one chunk of a stream waits on the device, however the line is
// written.
void BoundedBuffer() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  const std::string megabyte(1024 * 1024, 'x');
  for (size_t piece : {size_t{1000}, megabyte.size()}) {
    FILE* journal = tmpfile();
    TextCounter counter;
    ctr::Report report;
    report.Attach(&counter);
    assert(report.Begin(run, journal, build));
    for (size_t written = 0; written < megabyte.size();) {
      const size_t size = std::min(piece, megabyte.size() - written);
      report.Stdio(1, megabyte.data() + written, size);
      written += size;
      assert(written - counter.bytes <= ctr::kOutputChunk);
    }
    report.Stdio(1, "\n", 1);
    assert(counter.bytes == megabyte.size());
    assert(report.End(passed, true) == ctr::Outcome::pass);
    fclose(journal);
  }
}

// A control byte is quoted as six bytes; a record line still fits the host's
// 64 KiB line limit.
void QuotedChunkFits() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  const std::string controls(3 * ctr::kOutputChunk, '\x01');
  report.Stdio(2, controls.data(), controls.size());
  assert(report.End(passed, true) == ctr::Outcome::pass);
  const std::vector<std::string> records = Records(journal);
  assert(records.size() == 5);
  for (const std::string& record : records) assert(record.size() <= 64 * 1024);
  fclose(journal);
}

// Another stream's line or a print ends an open continuation first, so the
// record after a continued one always continues it.
void ContinuationsStayAdjacent() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  const std::string chunk(ctr::kOutputChunk, 'a');
  const std::string long_line = chunk + "tail";
  report.Stdio(1, long_line.data(), long_line.size());
  report.Stdio(2, "err\n", 4);
  report.Stdio(1, "next\n", 5);
  const std::string print(2 * ctr::kOutputChunk + 1, 'p');
  report.Output(print.c_str());
  assert(report.End(passed, true) == ctr::Outcome::pass);
  const std::vector<std::string> records = Records(journal);
  const std::vector<std::string> expected = {
      Continued(chunk), OutputRecord("tail"), OutputRecord("err", true), OutputRecord("next"),
      Continued(std::string(ctr::kOutputChunk, 'p')),
      Continued(std::string(ctr::kOutputChunk, 'p')), OutputRecord("p")};
  assert(records.size() == expected.size() + 2);
  assert(std::equal(expected.begin(), expected.end(), records.begin()));
  fclose(journal);
}

// Multiple child isolate threads emitting print() and stdout/stderr lines
// concurrently must never interleave partial JSON records or drop lines.
void ConcurrentOutputFromIsolates() {
  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  FILE* journal = tmpfile();
  ctr::Report report;
  assert(report.Begin(run, journal, build));
  constexpr int kThreads = 6;
  constexpr int kMessages = 40;
  std::vector<std::thread> workers;
  workers.reserve(kThreads);
  for (int t = 0; t < kThreads; ++t) {
    workers.emplace_back([&, t]() {
      for (int i = 0; i < kMessages; ++i) {
        const std::string text =
            "iso-" + std::to_string(t) + "-" + std::to_string(i);
        if ((i & 1) == 0) {
          report.Output(text.c_str());
        } else {
          const std::string line = text + "\n";
          report.Stdio(1, line.data(), line.size());
        }
      }
    });
  }
  for (auto& worker : workers) worker.join();
  assert(report.End(passed, true) == ctr::Outcome::pass);
  const std::vector<std::string> records = Records(journal);
  // kThreads * kMessages output records + 1 assertion + 1 terminal record.
  assert(records.size() == static_cast<size_t>(kThreads * kMessages + 2));
  int output_count = 0;
  for (const std::string& record : records) {
    assert(record.rfind("CTR_RUNTIME {", 0) == 0);
    assert(record.size() >= 2 && record[record.size() - 2] == '}');
    if (record.find("\"event\":\"output\"") != std::string::npos) {
      ++output_count;
    }
  }
  assert(output_count == kThreads * kMessages);
  fclose(journal);
}

void LinkHostAndReturnPlan() {
  uint8_t host[4] = {};
  const uint32_t netloader_ip = 0x1e08a8c0u;  // 192.168.8.30 little-endian.
  char prog[] = "app.3dsx";
  char marker[] = "--dartbrew-link=192.168.8.30";
  char zero_marker[] = "--dartbrew-link=0.0.0.0";
  char leading_zero[] = "--dartbrew-link=01.2.3.4";
  char peer_literal[] = "--dartbrew-link=peer";
  char trailing_garbage[] = "--dartbrew-link=192.168.8.30x";
  char extra[] = "arg";

  char* valid_argv[] = {prog, marker};
  assert(ctr::ParseLinkHost(0, 2, valid_argv, host));
  assert(host[0] == 192 && host[1] == 168 && host[2] == 8 && host[3] == 30);

  // Non-zero __3dslink_host is never overridden by argv.
  char other_marker[] = "--dartbrew-link=10.0.0.1";
  char* override_argv[] = {prog, other_marker};
  uint8_t expected_netloader[4] = {};
  memcpy(expected_netloader, &netloader_ip, 4);
  assert(!ctr::ParseLinkHost(netloader_ip, 2, override_argv, host));
  assert(memcmp(host, expected_netloader, 4) == 0);

  // Invalid markers fail without mutating host from netloader_ip (0).
  for (char* bad : {zero_marker, leading_zero, peer_literal, trailing_garbage}) {
    char* bad_argv[] = {prog, bad};
    memset(host, 0xaa, sizeof(host));
    assert(!ctr::ParseLinkHost(0, 2, bad_argv, host));
    assert(host[0] == 0 && host[1] == 0 && host[2] == 0 && host[3] == 0);
  }
  // Non-trailing marker is ignored.
  char* middle_argv[] = {prog, marker, extra};
  assert(!ctr::ParseLinkHost(0, 3, middle_argv, host));
  // argc <= 1 and null argv are rejected safely.
  char* only_prog[] = {prog};
  assert(!ctr::ParseLinkHost(0, 1, only_prog, host));
  assert(!ctr::ParseLinkHost(0, 2, nullptr, host));

  // ReadArgs ignores trailing --dartbrew-link=<ip>.
  char schema_arg[] = "--ctr-run=schema=2";
  char run_id_arg[] = "--ctr-run=run_id=0123456789abcdef0123456789abcdef";
  char sha_arg[] =
      "--ctr-run=artifact_sha256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  char env_arg[] = "--ctr-run=environment=hardware";
  char* run_argv[] = {prog, schema_arg, run_id_arg, sha_arg, env_arg, marker};
  ctr::RunConfig parsed;
  uint8_t parsed_host[4] = {};
  assert(ctr::ParseLinkHost(0, 6, run_argv, parsed_host));
  assert(ctr::ReadArgs(6, run_argv, build, parsed_host, &parsed) ==
         ctr::ArgIdentity::ok);

  // PlanLinkReturn covers unpaired, hardware receipt, cfg fallback, invalid,
  // azahar, and bad run_id.
  const ctr::LinkReturnPlan unpaired =
      ctr::PlanLinkReturn(false, ctr::ArgIdentity::ok, parsed);
  assert(!unpaired.on_start && !unpaired.on_complete);

  const ctr::LinkReturnPlan receipt =
      ctr::PlanLinkReturn(true, ctr::ArgIdentity::ok, parsed);
  assert(receipt.on_start && receipt.on_start->path == ctr::kLinkPath);
  assert(receipt.on_start->args.size() == 2 &&
         receipt.on_start->args[0] == "--interrupted" &&
         receipt.on_start->args[1] == parsed.run_id);
  assert(receipt.on_complete && receipt.on_complete->path == ctr::kLinkPath);
  assert(receipt.on_complete->args.size() == 2 &&
         receipt.on_complete->args[0] == "--receipt" &&
         receipt.on_complete->args[1] == parsed.run_id);

  // Stale ctr-runtime-run.cfg (ArgIdentity::absent) never arms a receipt.
  const ctr::LinkReturnPlan cfg_fallback =
      ctr::PlanLinkReturn(true, ctr::ArgIdentity::absent, parsed);
  assert(cfg_fallback.on_start && cfg_fallback.on_start->path == ctr::kLinkPath);
  assert(cfg_fallback.on_start->args.empty());
  assert(!cfg_fallback.on_complete);

  const ctr::LinkReturnPlan invalid =
      ctr::PlanLinkReturn(true, ctr::ArgIdentity::invalid, parsed);
  assert(invalid.on_start && invalid.on_start->args.empty());
  assert(!invalid.on_complete);

  ctr::RunConfig azahar = parsed;
  azahar.environment = "azahar";
  const ctr::LinkReturnPlan azahar_plan =
      ctr::PlanLinkReturn(true, ctr::ArgIdentity::ok, azahar);
  assert(azahar_plan.on_start && azahar_plan.on_start->args.empty());
  assert(!azahar_plan.on_complete);

  ctr::RunConfig bad_id = parsed;
  bad_id.run_id = "not-a-valid-run-id";
  const ctr::LinkReturnPlan bad_id_plan =
      ctr::PlanLinkReturn(true, ctr::ArgIdentity::ok, bad_id);
  assert(bad_id_plan.on_start && bad_id_plan.on_start->args.empty());
  assert(!bad_id_plan.on_complete);
}

void ExternalKernelBeginPolicy() {
  const std::string runner_build_id(64, 'c');
  const std::string app_build_id(64, 'd');
  const ctr::BuildIdentity runner_build = {
      "split_jit_runner", "jit", hash.c_str(), runner_build_id.c_str()};
  const ctr::BuildIdentity aot_runner_build = {
      "split_jit_runner", "aot", hash.c_str(), runner_build_id.c_str()};

  ctr::RunConfig run;
  assert(Read(Identity("2"), &run));
  run.fixture = "snake-test_01";
  run.build_id = app_build_id;

  // Embedded builds strictly reject differing fixture or build_id.
  FILE* journal = tmpfile();
  ctr::Report strict;
  assert(!strict.Begin(run, journal, runner_build));
  assert(Contents(journal).empty());
  fclose(journal);

  // External-kernel JIT builds accept validated per-app fixture and build_id.
  journal = tmpfile();
  ctr::Report split;
  assert(split.Begin(run, journal, runner_build, {}, /*external_kernel=*/true));
  assert(split.End(passed, true) == ctr::Outcome::pass);
  assert(Contents(journal).find("\"fixture\":\"snake-test_01\"") !=
         std::string::npos);
  fclose(journal);

  // Invalid fixtures are rejected.
  for (const std::string& bad_fixture :
       {std::string(), std::string(65, 'a'), std::string("bad/fixture"),
        std::string("bad fixture")}) {
    ctr::RunConfig bad = run;
    bad.fixture = bad_fixture;
    journal = tmpfile();
    ctr::Report r;
    assert(!r.Begin(bad, journal, runner_build, {}, /*external_kernel=*/true));
    fclose(journal);
  }

  // External-kernel relaxation never permits AOT mode or compatibility drift.
  {
    ctr::RunConfig aot_run = run;
    aot_run.mode = "aot";
    journal = tmpfile();
    ctr::Report r;
    assert(!r.Begin(aot_run, journal, runner_build, {},
                    /*external_kernel=*/true));
    assert(!r.Begin(aot_run, journal, aot_runner_build, {},
                    /*external_kernel=*/true));
    fclose(journal);
  }
  {
    ctr::RunConfig bad_compat = run;
    bad_compat.compatibility = std::string(64, 'e');
    journal = tmpfile();
    ctr::Report r;
    assert(!r.Begin(bad_compat, journal, runner_build, {},
                    /*external_kernel=*/true));
    fclose(journal);
  }
}

void VmServiceArgsAndSinkOnlyEvents() {
  const uint8_t host[4] = {192, 168, 1, 5};
  const uint8_t none[4] = {};
  const std::string id = "--ctr-run=run_id=" + run_id;
  const std::string sha = "--ctr-run=artifact_sha256=" + hash;
  const ctr::BuildIdentity aot_build = {"hello", "aot", hash.c_str(),
                                        hash.c_str()};
  ctr::RunConfig run;

  // Valid ports 0, 8181, 65535 with optional --ctr-stay-resident.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               "--ctr-vm-service=0"},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.vm_service.enabled && run.vm_service.port == 0 &&
         !run.vm_service.stay_resident);

  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               "--ctr-vm-service=8181", "--ctr-stay-resident"},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.vm_service.enabled && run.vm_service.port == 8181 &&
         run.vm_service.stay_resident);

  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               "--ctr-vm-service=65535"},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.vm_service.enabled && run.vm_service.port == 65535);

  // Reject invalid forms: missing host link, AOT mode (explicit or default),
  // stay-resident without vm-service, duplicates, bad port, schema 1.
  const std::initializer_list<const char*> bad_with_host[] = {
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-vm-service=0"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-stay-resident"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=1", "--ctr-vm-service=2"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=0", "--ctr-stay-resident", "--ctr-stay-resident"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=65536"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=-1"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=abc"},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service="},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=0", "--ctr-stay-resident=1"},
      {"--ctr-run=schema=2", "--ctr-run=mode=aot", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=0"},
      {"--ctr-run=schema=1", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-vm-service=0"},
  };
  for (const auto& tokens : bad_with_host) {
    assert(Args(tokens, host, &run) == ctr::ArgIdentity::invalid);
  }
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               "--ctr-vm-service=0"},
              none, &run) == ctr::ArgIdentity::invalid);
  {
    char* argv[] = {
        const_cast<char*>("sdmc:/3ds/hello.3dsx"),
        const_cast<char*>("--ctr-run=schema=2"),
        const_cast<char*>(id.c_str()),
        const_cast<char*>(sha.c_str()),
        const_cast<char*>("--ctr-run=environment=hardware"),
        const_cast<char*>("--ctr-host-port=17491"),
        const_cast<char*>("--ctr-vm-service=0"),
    };
    assert(ctr::ReadArgs(7, argv, aot_build, host, &run) ==
           ctr::ArgIdentity::invalid);
  }

  // Sink-only events: flush stdio, write to sink only, never journal or stdout.
  FILE* captured_stdout = tmpfile();
  assert(captured_stdout);
  const int saved_stdout = dup(fileno(stdout));
  assert(saved_stdout >= 0);
  fflush(stdout);
  assert(dup2(fileno(captured_stdout), fileno(stdout)) >= 0);

  FILE* journal = tmpfile();
  Recorder sink;
  ctr::Report report;
  report.Attach(&sink);
  // Before Begin: emits nothing.
  report.VmService("http://127.0.0.1:1234/secret=/");
  report.IsolateState("running");
  assert(sink.text.empty());

  assert(Read(Identity("2"), &run));
  assert(report.Begin(run, journal, build));
  report.Stdio(1, "partial", 7);
  report.VmService("http://127.0.0.1:1234/secret=/");
  report.IsolateState("running");
  report.IsolateState("crashed");
  report.IsolateState("idle");
  assert(report.End(passed, true) == ctr::Outcome::pass);
  const size_t sink_after_end = sink.text.size();
  report.VmService("http://127.0.0.1:9999/late=/");
  report.IsolateState("running");
  assert(sink.text.size() == sink_after_end);

  fflush(stdout);
  assert(dup2(saved_stdout, fileno(stdout)) >= 0);
  close(saved_stdout);

  const std::string journal_text = Contents(journal);
  const std::string stdout_text = Contents(captured_stdout);
  fclose(captured_stdout);
  fclose(journal);

  assert(journal_text.find("vm_service") == std::string::npos);
  assert(journal_text.find("isolate_state") == std::string::npos);
  assert(journal_text.find("secret") == std::string::npos);
  assert(stdout_text.find("vm_service") == std::string::npos);
  assert(stdout_text.find("isolate_state") == std::string::npos);
  assert(stdout_text.find("secret") == std::string::npos);
  assert(journal_text.find(OutputRecord("partial")) != std::string::npos);

  const std::string expected_vm_service =
      "CTR_RUNTIME {\"event\":\"vm_service\",\"run_id\":\"" + run_id +
      "\",\"uri\":\"http://127.0.0.1:1234/secret=/\"}\n";
  const std::string expected_state =
      "CTR_RUNTIME {\"event\":\"isolate_state\",\"run_id\":\"" + run_id +
      "\",\"state\":\"running\"}\n";
  const size_t partial_pos = sink.text.find(OutputRecord("partial"));
  const size_t vm_pos = sink.text.find(expected_vm_service);
  const size_t state_pos = sink.text.find(expected_state);
  assert(partial_pos != std::string::npos);
  assert(vm_pos != std::string::npos && partial_pos < vm_pos);
  assert(state_pos != std::string::npos && vm_pos < state_pos);
  assert(sink.text.find("\"state\":\"crashed\"") != std::string::npos);
  assert(sink.text.find("\"state\":\"idle\"") != std::string::npos);
}

void HostTlsPinAndVmServiceTls() {
  const uint8_t host[4] = {192, 168, 1, 5};
  const uint8_t none[4] = {};
  const std::string id = "--ctr-run=run_id=" + run_id;
  const std::string sha = "--ctr-run=artifact_sha256=" + hash;
  const std::string pin(64, 'c');
  const std::string upper_pin(64, 'C');
  const std::string short_pin(63, 'c');
  const std::string long_pin(65, 'c');
  const std::string bad_hex_pin = std::string(63, 'c') + "g";
  const std::string pin_arg = "--ctr-host-tls=" + pin;
  ctr::RunConfig run;

  // Argv: valid pin with host link and vm-service enables vm_service.tls.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               pin_arg.c_str(), "--ctr-vm-service=0"},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.host && run.host_tls_sha256 == pin);
  assert(run.vm_service.enabled && run.vm_service.tls);

  // Argv: valid pin without vm-service keeps vm_service disabled and tls false.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               pin_arg.c_str()},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.host && run.host_tls_sha256 == pin);
  assert(!run.vm_service.enabled && !run.vm_service.tls);

  // Argv: vm-service without host_tls leaves tls false.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               "--ctr-vm-service=0"},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.host_tls_sha256.empty());
  assert(run.vm_service.enabled && !run.vm_service.tls);

  // Argv: reject invalid hex, duplicates, and missing host.
  const std::string upper_arg = "--ctr-host-tls=" + upper_pin;
  const std::string short_arg = "--ctr-host-tls=" + short_pin;
  const std::string long_arg = "--ctr-host-tls=" + long_pin;
  const std::string bad_hex_arg = "--ctr-host-tls=" + bad_hex_pin;
  const std::initializer_list<const char*> bad_tokens[] = {
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       "--ctr-host-tls="},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       upper_arg.c_str()},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       short_arg.c_str()},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       long_arg.c_str()},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       bad_hex_arg.c_str()},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", "--ctr-host-port=17491",
       pin_arg.c_str(), pin_arg.c_str()},
      {"--ctr-run=schema=2", id.c_str(), sha.c_str(),
       "--ctr-run=environment=hardware", pin_arg.c_str()},
  };
  for (const auto& tokens : bad_tokens) {
    assert(Args(tokens, host, &run) == ctr::ArgIdentity::invalid);
  }
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               pin_arg.c_str()},
              none, &run) == ctr::ArgIdentity::invalid);

  // Config schema 2: valid host_tls= after host= (alone or before args=).
  assert(Read(Identity("2") + "host=127.0.0.1:17491\nhost_tls=" + pin + "\n",
              &run));
  assert(run.host && run.host_tls_sha256 == pin);
  assert(Read(Identity("2") + "host=127.0.0.1:17491\nhost_tls=" + pin +
                  "\nargs=W10\n",
              &run));
  assert(run.host && run.host_tls_sha256 == pin && run.args.empty());

  // Config: reject host_tls= without host=, out of order, duplicate, schema 1,
  // or invalid hex.
  assert(!Read(Identity("1") + "host=127.0.0.1:17491\nhost_tls=" + pin + "\n",
               &run));
  assert(!Read(Identity("2") + "host_tls=" + pin + "\n", &run));
  assert(!Read(Identity("2") + "host_tls=" + pin + "\nhost=127.0.0.1:17491\n",
               &run));
  assert(!Read(Identity("2") + "host=127.0.0.1:17491\nargs=W10\nhost_tls=" +
                   pin + "\n",
               &run));
  assert(!Read(Identity("2") + "host=127.0.0.1:17491\nhost_tls=" + pin +
                   "\nhost_tls=" + pin + "\n",
               &run));
  for (const std::string& bad :
       {std::string(), upper_pin, short_pin, long_pin, bad_hex_pin}) {
    assert(!Read(Identity("2") + "host=127.0.0.1:17491\nhost_tls=" + bad + "\n",
                 &run));
  }

  // Report::VmService JSON emission with and without tls_sha256.
  FILE* journal = tmpfile();
  Recorder sink;
  ctr::Report report;
  report.Attach(&sink);
  assert(Read(Identity("2"), &run));
  assert(report.Begin(run, journal, build));
  report.VmService("http://127.0.0.1:1234/secret=/");
  report.VmService("https://127.0.0.1:5678/secret=/", pin);
  assert(report.End(passed, true) == ctr::Outcome::pass);
  const std::string journal_text = Contents(journal);
  fclose(journal);

  const std::string plain_event =
      "CTR_RUNTIME {\"event\":\"vm_service\",\"run_id\":\"" + run_id +
      "\",\"uri\":\"http://127.0.0.1:1234/secret=/\"}\n";
  const std::string tls_event =
      "CTR_RUNTIME {\"event\":\"vm_service\",\"run_id\":\"" + run_id +
      "\",\"uri\":\"https://127.0.0.1:5678/secret=/\",\"tls_sha256\":\"" +
      pin + "\"}\n";
  assert(sink.text.find(plain_event) != std::string::npos);
  assert(sink.text.find(tls_event) != std::string::npos);
  assert(journal_text.find("tls_sha256") == std::string::npos);
}

void HybridPeerResolution() {
  const uint8_t host[4] = {192, 168, 1, 5};
  const uint8_t none[4] = {};
  const std::string id = "--ctr-run=run_id=" + run_id;
  const std::string sha = "--ctr-run=artifact_sha256=" + hash;
  const std::string tok(64, 'a');
  const std::string pin(64, 'b');
  const std::string plain_peer = "--dartbrew-hybrid=peer:17491:" + tok;
  const std::string tls_peer =
      "--dartbrew-hybrid=peer:17491:" + tok + ":" + pin;
  auto b64_args = [](const std::vector<std::string>& items) {
    std::string json = "[";
    for (size_t i = 0; i < items.size(); ++i) {
      if (i > 0) json += ',';
      json += '"' + items[i] + '"';
    }
    json += ']';
    static const char kTable[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    std::string out;
    size_t i = 0;
    while (i + 3 <= json.size()) {
      const uint32_t v =
          (static_cast<uint8_t>(json[i]) << 16) |
          (static_cast<uint8_t>(json[i + 1]) << 8) |
          static_cast<uint8_t>(json[i + 2]);
      out.push_back(kTable[(v >> 18) & 0x3F]);
      out.push_back(kTable[(v >> 12) & 0x3F]);
      out.push_back(kTable[(v >> 6) & 0x3F]);
      out.push_back(kTable[v & 0x3F]);
      i += 3;
    }
    if (json.size() - i == 1) {
      const uint32_t v = static_cast<uint8_t>(json[i]) << 16;
      out.push_back(kTable[(v >> 18) & 0x3F]);
      out.push_back(kTable[(v >> 12) & 0x3F]);
    } else if (json.size() - i == 2) {
      const uint32_t v =
          (static_cast<uint8_t>(json[i]) << 16) |
          (static_cast<uint8_t>(json[i + 1]) << 8);
      out.push_back(kTable[(v >> 18) & 0x3F]);
      out.push_back(kTable[(v >> 12) & 0x3F]);
      out.push_back(kTable[(v >> 6) & 0x3F]);
    }
    return out;
  };

  ctr::RunConfig run;
  // ReadArgs expands trailing plain and TLS-pinned peer args to link_host.
  const std::string plain_arg = "--ctr-args=" + b64_args({"u", plain_peer});
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               plain_arg.c_str()},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.args.size() == 2 && run.args[0] == "u" &&
         run.args[1] == "--dartbrew-hybrid=192.168.1.5:17491:" + tok);

  const std::string tls_arg = "--ctr-args=" + b64_args({tls_peer});
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", "--ctr-host-port=17491",
               tls_arg.c_str()},
              host, &run) == ctr::ArgIdentity::ok);
  assert(run.args.size() == 1 &&
         run.args[0] ==
             "--dartbrew-hybrid=192.168.1.5:17491:" + tok + ":" + pin);

  // ReadConfig expands trailing peer arg to host= IPv4.
  assert(Read(Identity("2") + "host=10.0.0.2:17491\nargs=" +
                  b64_args({plain_peer}) + "\n",
              &run));
  assert(run.args.size() == 1 &&
         run.args[0] == "--dartbrew-hybrid=10.0.0.2:17491:" + tok);

  // Reject valid trailing peer arg when no non-zero host is available.
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", plain_arg.c_str()},
              none, &run) == ctr::ArgIdentity::invalid);
  assert(!Read(Identity("2") + "args=" + b64_args({plain_peer}) + "\n", &run));
  assert(!Read(Identity("2") + "host=0.0.0.0:17491\nargs=" +
                   b64_args({plain_peer}) + "\n",
               &run));

  // Leave non-trailing or malformed peer-looking arguments untouched.
  const std::string nul_port_json =
      "--dartbrew-hybrid=peer:17\\u0000x:" + tok;
  const std::string nul_port =
      std::string("--dartbrew-hybrid=peer:17") + '\0' + "x:" + tok;
  const std::vector<std::vector<std::string>> untouched = {
      {plain_peer, "trailing"},
      {"--dartbrew-hybrid=peer:0:" + tok},
      {"--dartbrew-hybrid=peer:017491:" + tok},
      {"--dartbrew-hybrid=peer:99999:" + tok},
      {"--dartbrew-hybrid=peer:17491:" + std::string(64, 'A')},
      {"--dartbrew-hybrid=peer:17491:" + std::string(63, 'a')},
      {"--dartbrew-hybrid=peer:17491:" + tok + ":" + std::string(64, 'B')},
      {"--dartbrew-hybrid=peer:17491:" + tok + ":" + pin + ":extra"},
  };
  for (const auto& items : untouched) {
    const std::string arg = "--ctr-args=" + b64_args(items);
    assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
                 "--ctr-run=environment=hardware", arg.c_str()},
                none, &run) == ctr::ArgIdentity::ok);
    assert(run.args == items);
  }
  const std::string nul_arg = "--ctr-args=" + b64_args({nul_port_json});
  assert(Args({"--ctr-run=schema=2", id.c_str(), sha.c_str(),
               "--ctr-run=environment=hardware", nul_arg.c_str()},
              none, &run) == ctr::ArgIdentity::ok);
  assert(run.args.size() == 1 && run.args[0] == nul_port);
  assert(Read(Identity("2") + "host=10.0.0.2:17491\nargs=" +
                  b64_args({nul_port_json}) + "\n",
              &run));
  assert(run.args.size() == 1 && run.args[0] == nul_port);
}
}  // namespace

int main(int argc, char** argv) {
  assert(argc == 2);
  // Records also go to stdout; the tests read them from the journal and sinks.
  assert(freopen("/dev/null", "w", stdout));
  SharedVectors(argv[1]);
  ExactChunk();
  BoundedBuffer();
  QuotedChunkFits();
  ContinuationsStayAdjacent();
  ConcurrentOutputFromIsolates();
  StandardStreams();
  InvalidUtf8Sanitized();
  ReadLineEdgeCases();
  Base64UrlAndJsonArgsEdgeCases();
  ReportStateAndEndEdgeCases();
  LaunchEncodeEdgeCases();
  PromptFlush();
  ExitCodes();
  SchemaOneBegin();
  ConfigSchemas();
  SchemaTwoBegin(Identity("2"));
  SchemaTwoBegin(Identity("2") + "host=127.0.0.1:17491\n");
  LinkedOutput();
  ArgvIdentity();
  ApplicationArgs();
  LinkHostAndReturnPlan();
  ExternalKernelBeginPolicy();
  VmServiceArgsAndSinkOnlyEvents();
  HostTlsPinAndVmServiceTls();
  HybridPeerResolution();
}
