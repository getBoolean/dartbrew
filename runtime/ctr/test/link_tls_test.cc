#include "link.h"

#include <arpa/inet.h>
#include <cassert>
#include <cerrno>
#include <cstring>
#include <netinet/in.h>
#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/evp.h>
#include <openssl/nid.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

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

struct ServerIdentity {
  bssl::UniquePtr<SSL_CTX> ctx;
  std::string sha256_hex;
};

ServerIdentity MakeServerIdentity() {
  ServerIdentity out;
  bssl::UniquePtr<EC_KEY> ec(EC_KEY_new_by_curve_name(NID_X9_62_prime256v1));
  assert(ec && EC_KEY_generate_key(ec.get()) == 1);
  bssl::UniquePtr<EVP_PKEY> pkey(EVP_PKEY_new());
  assert(pkey && EVP_PKEY_set1_EC_KEY(pkey.get(), ec.get()) == 1);
  bssl::UniquePtr<X509> cert(X509_new());
  assert(cert && X509_set_version(cert.get(), 2) == 1);

  uint8_t serial_bytes[8] = {};
  assert(RAND_bytes(serial_bytes, sizeof(serial_bytes)) == 1);
  serial_bytes[0] &= 0x7f;
  serial_bytes[0] |= 0x01;
  bssl::UniquePtr<BIGNUM> serial_bn(
      BN_bin2bn(serial_bytes, sizeof(serial_bytes), nullptr));
  assert(serial_bn &&
         BN_to_ASN1_INTEGER(serial_bn.get(), X509_get_serialNumber(cert.get())));
  assert(ASN1_TIME_set_string_X509(X509_getm_notBefore(cert.get()),
                                   "20000101000000Z") == 1);
  assert(ASN1_TIME_set_string_X509(X509_getm_notAfter(cert.get()),
                                   "20991231235959Z") == 1);
  X509_NAME* name = X509_get_subject_name(cert.get());
  assert(name &&
         X509_NAME_add_entry_by_txt(
             name, "CN", MBSTRING_ASC,
             reinterpret_cast<const unsigned char*>("ctr-link-tls-test"), -1,
             -1, 0) == 1);
  assert(X509_set_issuer_name(cert.get(), name) == 1);
  assert(X509_set_pubkey(cert.get(), pkey.get()) == 1);
  assert(X509_sign(cert.get(), pkey.get(), EVP_sha256()) > 0);

  uint8_t* der = nullptr;
  const int der_len = i2d_X509(cert.get(), &der);
  assert(der_len > 0 && der != nullptr);
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256(der, static_cast<size_t>(der_len), digest);
  OPENSSL_free(der);
  out.sha256_hex = HexSha256(digest);

  out.ctx.reset(SSL_CTX_new(TLS_server_method()));
  assert(out.ctx);
  assert(SSL_CTX_set_min_proto_version(out.ctx.get(), TLS1_2_VERSION) == 1);
  assert(SSL_CTX_use_certificate(out.ctx.get(), cert.get()) == 1);
  assert(SSL_CTX_use_PrivateKey(out.ctx.get(), pkey.get()) == 1);
  assert(SSL_CTX_check_private_key(out.ctx.get()) == 1);
  return out;
}

struct TcpPair {
  int client_fd = -1;
  int server_fd = -1;
};

TcpPair MakeLoopbackTcpPair() {
  const int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
  assert(listen_fd >= 0);
  sockaddr_in addr = {};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  assert(bind(listen_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) ==
         0);
  assert(listen(listen_fd, 1) == 0);
  socklen_t len = sizeof(addr);
  assert(getsockname(listen_fd, reinterpret_cast<sockaddr*>(&addr), &len) == 0);

  const int client_fd = socket(AF_INET, SOCK_STREAM, 0);
  assert(client_fd >= 0);
  assert(connect(client_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) ==
         0);
  const int server_fd = accept(listen_fd, nullptr, nullptr);
  assert(server_fd >= 0);
  close(listen_fd);
  return {client_fd, server_fd};
}

bool SslWriteAll(SSL* ssl, const char* data, size_t size) {
  while (size > 0) {
    const int n = SSL_write(ssl, data, static_cast<int>(size));
    if (n <= 0) return false;
    data += n;
    size -= static_cast<size_t>(n);
  }
  return true;
}

std::string SslReadExact(SSL* ssl, size_t expected) {
  std::string out;
  out.resize(expected);
  size_t got = 0;
  while (got < expected) {
    const int n = SSL_read(ssl, out.data() + got,
                           static_cast<int>(expected - got));
    assert(n > 0);
    got += static_cast<size_t>(n);
  }
  return out;
}

void TestValidPinRoundTrip(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  const std::string to_server = "CTR_RUNTIME {\"event\":\"begin\"}\n";
  const std::string to_client = "stdin-payload-12345\n";
  std::string received_by_server;

  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    received_by_server = SslReadExact(ssl.get(), to_server.size());
    assert(SslWriteAll(ssl.get(), to_client.data(), to_client.size()));
    SSL_shutdown(ssl.get());
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));
  assert(link.connected());
  assert(link.Write(to_server.data(), to_server.size()));

  uint8_t buf[64];
  std::string got;
  while (got.size() < to_client.size()) {
    const intptr_t n = link.Read(buf, sizeof(buf));
    assert(n > 0);
    got.append(reinterpret_cast<const char*>(buf), static_cast<size_t>(n));
  }
  assert(got == to_client);
  link.Close();
  server.join();
  assert(received_by_server == to_server);
}

void TestWrongPinRejectedBeforeAppData(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::string wrong_pin = id.sha256_hex;
  wrong_pin[0] = (wrong_pin[0] == '0') ? '1' : '0';
  int server_app_bytes = 0;

  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    if (SSL_accept(ssl.get()) == 1) {
      char buf[64];
      const int n = SSL_read(ssl.get(), buf, sizeof(buf));
      if (n > 0) server_app_bytes = n;
    }
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(!link.OpenConnectedFd(fds.client_fd, wrong_pin, &error));
  assert(!link.connected());
  assert(error.find("fingerprint mismatch") != std::string::npos);
  assert(!link.Write("secret", 6));
  server.join();
  assert(server_app_bytes == 0);
}

void TestInvalidPinFormatRejected() {
  const TcpPair fds = MakeLoopbackTcpPair();
  close(fds.server_fd);
  ctr::Link link;
  std::string error;
  assert(!link.OpenConnectedFd(fds.client_fd, std::string(64, 'A'), &error));
  assert(!link.connected());
}

void TestConcurrentReadWriteStress(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  constexpr int kMessages = 100;
  std::string server_expected;
  std::string client_expected;
  for (int i = 0; i < kMessages; ++i) {
    server_expected += "c2s-" + std::to_string(i) + "\n";
    client_expected += "s2c-" + std::to_string(i) + "\n";
  }
  std::string server_got;
  std::string client_got;

  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    for (int i = 0; i < kMessages; ++i) {
      const std::string line = "s2c-" + std::to_string(i) + "\n";
      assert(SslWriteAll(ssl.get(), line.data(), line.size()));
      const std::string expected_c2s = "c2s-" + std::to_string(i) + "\n";
      server_got += SslReadExact(ssl.get(), expected_c2s.size());
    }
    SSL_shutdown(ssl.get());
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));

  std::thread writer([&] {
    for (int i = 0; i < kMessages; ++i) {
      const std::string line = "c2s-" + std::to_string(i) + "\n";
      assert(link.Write(line.data(), line.size()));
    }
  });
  std::thread reader([&] {
    uint8_t buf[64];
    while (client_got.size() < client_expected.size()) {
      const intptr_t n = link.Read(buf, sizeof(buf));
      assert(n > 0);
      client_got.append(reinterpret_cast<const char*>(buf),
                        static_cast<size_t>(n));
    }
  });

  writer.join();
  reader.join();
  link.Close();
  server.join();
  assert(server_got == server_expected);
  assert(client_got == client_expected);
}

void TestPeerHalfCloseFinPreservesWrites(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  const std::string terminal = "CTR_RUNTIME {\"event\":\"terminal\"}\n";
  std::string server_received_terminal;

  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    // Simulate Dart SecureSocket.close() write-side TCP FIN without close_notify.
    assert(shutdown(fds.server_fd, SHUT_WR) == 0);
    server_received_terminal = SslReadExact(ssl.get(), terminal.size());
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));

  uint8_t buf[32];
  const intptr_t eof = link.Read(buf, sizeof(buf));
  assert(eof == 0);
  assert(link.Write(terminal.data(), terminal.size()));
  link.Close();
  server.join();
  assert(server_received_terminal == terminal);
}

void TestAbruptPeerResetReturnsError(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    const struct linger rst = {1, 0};
    assert(setsockopt(fds.server_fd, SOL_SOCKET, SO_LINGER, &rst,
                      sizeof(rst)) == 0);
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));

  uint8_t buf[32];
  const intptr_t n = link.Read(buf, sizeof(buf));
  assert(n == -1);
  link.Close();
  server.join();
}

void TestPlaintextRoundTrip() {
  const TcpPair fds = MakeLoopbackTcpPair();
  const std::string to_server = "hello-plain\n";
  const std::string to_client = "reply-plain\n";
  std::string server_got;

  std::thread server([&] {
    server_got.resize(to_server.size());
    size_t got = 0;
    while (got < to_server.size()) {
      const ssize_t n = recv(fds.server_fd, server_got.data() + got,
                             to_server.size() - got, 0);
      assert(n > 0);
      got += static_cast<size_t>(n);
    }
    const ssize_t sent = send(fds.server_fd, to_client.data(), to_client.size(),
                              MSG_NOSIGNAL);
    assert(sent == static_cast<ssize_t>(to_client.size()));
    shutdown(fds.server_fd, SHUT_WR);
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, {}, &error));
  assert(link.connected());
  assert(link.Write(to_server.data(), to_server.size()));

  uint8_t buf[64];
  std::string client_got;
  for (;;) {
    const intptr_t n = link.Read(buf, sizeof(buf));
    assert(n >= 0);
    if (n == 0) break;
    client_got.append(reinterpret_cast<const char*>(buf),
                      static_cast<size_t>(n));
  }
  assert(client_got == to_client);
  link.Close();
  server.join();
  assert(server_got == to_server);
}

void TestPlaintextPeerDuringTlsHandshakeFailsCleanly(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    const char reply[] = "NOT_TLS_PLAINTEXT_REPLY\n";
    send(fds.server_fd, reply, sizeof(reply) - 1, MSG_NOSIGNAL);
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(!link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));
  assert(!link.connected());
  server.join();
}

void TestPeerCloseMidTlsHandshakeFailsCleanly(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    // Wait briefly for ClientHello bytes then reset abruptly.
    char buf[64];
    (void)recv(fds.server_fd, buf, sizeof(buf), 0);
    const struct linger rst = {1, 0};
    setsockopt(fds.server_fd, SOL_SOCKET, SO_LINGER, &rst, sizeof(rst));
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(!link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));
  assert(!link.connected());
  server.join();
}

void TestTls11ServerRejected(const ServerIdentity& id) {
  bssl::UniquePtr<SSL_CTX> ctx11(SSL_CTX_new(TLS_server_method()));
  assert(ctx11);
  assert(SSL_CTX_set_min_proto_version(ctx11.get(), TLS1_1_VERSION) == 1);
  assert(SSL_CTX_set_max_proto_version(ctx11.get(), TLS1_1_VERSION) == 1);
  // Copy cert/key from id.ctx via a temporary dummy SSL.
  bssl::UniquePtr<SSL> id_ssl(SSL_new(id.ctx.get()));
  assert(id_ssl);
  assert(SSL_CTX_use_certificate(ctx11.get(), SSL_get_certificate(id_ssl.get())) ==
         1);
  assert(SSL_CTX_use_PrivateKey(ctx11.get(), SSL_get_privatekey(id_ssl.get())) ==
         1);

  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(ctx11.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    (void)SSL_accept(ssl.get());
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(!link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));
  assert(!link.connected());
  server.join();
}

void TestConcurrentWritesUnderSmallSendBuf(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  const int small_buf = 4096;
  setsockopt(fds.client_fd, SOL_SOCKET, SO_SNDBUF, &small_buf,
             sizeof(small_buf));
  setsockopt(fds.server_fd, SOL_SOCKET, SO_RCVBUF, &small_buf,
             sizeof(small_buf));

  constexpr int kWriters = 3;
  constexpr int kLinesPerWriter = 64;
  constexpr size_t kPayloadLen = 256;
  const size_t total_expected =
      static_cast<size_t>(kWriters * kLinesPerWriter) * (kPayloadLen + 2);
  std::string server_got;
  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    server_got = SslReadExact(ssl.get(), total_expected);
    SSL_shutdown(ssl.get());
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));

  std::vector<std::thread> writers;
  for (int w = 0; w < kWriters; ++w) {
    writers.emplace_back([&, w] {
      const char ch = static_cast<char>('A' + w);
      const std::string line = std::string(1, ch) +
                               std::string(kPayloadLen, ch) + "\n";
      for (int i = 0; i < kLinesPerWriter; ++i) {
        assert(link.Write(line.data(), line.size()));
      }
    });
  }
  for (auto& t : writers) t.join();
  link.Close();
  server.join();

  assert(server_got.size() == total_expected);
  int counts[kWriters] = {};
  for (size_t off = 0; off < server_got.size(); off += kPayloadLen + 2) {
    const char ch = server_got[off];
    assert(ch >= 'A' && ch < 'A' + kWriters);
    for (size_t j = 1; j <= kPayloadLen; ++j) {
      assert(server_got[off + j] == ch);
    }
    assert(server_got[off + kPayloadLen + 1] == '\n');
    counts[ch - 'A']++;
  }
  for (int w = 0; w < kWriters; ++w) {
    assert(counts[w] == kLinesPerWriter);
  }
}

void TestCorruptTlsRecordReturnsEioNotEagain(const ServerIdentity& id) {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    bssl::UniquePtr<SSL> ssl(SSL_new(id.ctx.get()));
    assert(ssl && SSL_set_fd(ssl.get(), fds.server_fd) == 1);
    assert(SSL_accept(ssl.get()) == 1);
    // Send a corrupt TLS 1.2 application_data record with invalid MAC/content.
    const uint8_t bad_record[] = {0x17, 0x03, 0x03, 0x00, 0x10,
                                  0xde, 0xad, 0xbe, 0xef, 0x01,
                                  0x02, 0x03, 0x04, 0x05, 0x06,
                                  0x07, 0x08, 0x09, 0x0a, 0x0b,
                                  0x0c};
    send(fds.server_fd, bad_record, sizeof(bad_record), MSG_NOSIGNAL);
    // Wait until client closes.
    char drain[64];
    while (recv(fds.server_fd, drain, sizeof(drain), 0) > 0) {}
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, id.sha256_hex, &error));
  uint8_t buf[32];
  errno = 0;
  const intptr_t n = link.Read(buf, sizeof(buf));
  assert(n == -1);
  assert(errno == EIO);
  link.Close();
  server.join();
}

void TestSocPollEventTranslation() {
  assert(ctr::Link::ToSocPollEvents(POLLIN) == 0x01);
  assert(ctr::Link::ToSocPollEvents(POLLOUT) == 0x08);
  assert(ctr::Link::ToSocPollEvents(POLLIN | POLLOUT) == 0x09);
  assert(ctr::Link::ToSocPollEvents(0) == 0);
  assert(ctr::Link::FromSocPollEvents(0x01) == POLLIN);
  assert(ctr::Link::FromSocPollEvents(0x08) == POLLOUT);
  assert(ctr::Link::FromSocPollEvents(0x09) == (POLLIN | POLLOUT));
  assert(ctr::Link::FromSocPollEvents(0x20) == POLLERR);
  assert((ctr::Link::FromSocPollEvents(0x20) & POLLNVAL) == 0);
  assert(ctr::Link::FromSocPollEvents(0x40) == POLLHUP);
  assert(ctr::Link::FromSocPollEvents(0x80) == POLLNVAL);
  assert(ctr::Link::FromSocPollEvents(0x69) ==
         (POLLIN | POLLOUT | POLLERR | POLLHUP));
  assert(ctr::Link::FromSocPollEvents(0) == 0);
}

void TestPlaintextPeerResetReturnsError() {
  const TcpPair fds = MakeLoopbackTcpPair();
  std::thread server([&] {
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    const struct linger rst = {1, 0};
    setsockopt(fds.server_fd, SOL_SOCKET, SO_LINGER, &rst, sizeof(rst));
    close(fds.server_fd);
  });

  ctr::Link link;
  std::string error;
  assert(link.OpenConnectedFd(fds.client_fd, "", &error));
  uint8_t buf[32];
  errno = 0;
  const intptr_t n = link.Read(buf, sizeof(buf));
  assert(n == -1);
  assert(errno != 0);
  link.Close();
  server.join();
}

}  // namespace

int main() {
  const ServerIdentity identity = MakeServerIdentity();
  TestValidPinRoundTrip(identity);
  TestWrongPinRejectedBeforeAppData(identity);
  TestInvalidPinFormatRejected();
  TestConcurrentReadWriteStress(identity);
  TestPeerHalfCloseFinPreservesWrites(identity);
  TestAbruptPeerResetReturnsError(identity);
  TestPlaintextRoundTrip();
  TestPlaintextPeerDuringTlsHandshakeFailsCleanly(identity);
  TestPeerCloseMidTlsHandshakeFailsCleanly(identity);
  TestTls11ServerRejected(identity);
  TestConcurrentWritesUnderSmallSendBuf(identity);
  TestCorruptTlsRecordReturnsEioNotEagain(identity);
  TestSocPollEventTranslation();
  TestPlaintextPeerResetReturnsError();
  return 0;
}
