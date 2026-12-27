import ftplib
import hashlib
import io
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
from unittest import mock
import zlib

import client

OUT = Path(__file__).resolve().parents[3] / "out/dartbrew-link"
HOST = "127.0.0.1"
CODE = "12345678"


def _load_app():
    data = (OUT / "return-probe.3dsx").read_bytes()
    return data, hashlib.sha256(data).hexdigest()


class PairingTest(unittest.TestCase):
    def test_pairing_verifies_and_preserves_both_keys(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            home = root / "3ds/dartbrew-link"
            home.mkdir(parents=True)
            (home / "dartbrew-link.3dsx").touch()
            key = root / "pc/console.key"
            client.pair(key, root)
            original = key.read_bytes()
            self.assertEqual(len(original), 32)
            with self.assertRaises(ValueError):
                client.pair(key, root)
            self.assertEqual((home / "pair.key").read_bytes(), original)
            self.assertEqual(key.read_bytes(), original)

    def test_failed_sd_write_leaves_no_partial_key(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            home = root / "3ds/dartbrew-link"
            home.mkdir(parents=True)
            (home / "dartbrew-link.3dsx").touch()
            key = root / "pc/console.key"
            real_read = client._read_key
            calls = {"n": 0}

            def fail_card_verify(path, *, check_mode=True):
                calls["n"] += 1
                if path.parent == home:
                    raise OSError("simulated SD readback error")
                return real_read(path, check_mode=check_mode)

            with mock.patch.object(client, "_read_key", side_effect=fail_card_verify):
                with self.assertRaises(OSError):
                    client.pair(key, root)
            self.assertFalse((home / "pair.key").exists())
            self.assertEqual(list(home.glob("*.tmp")), [])

    def test_rejects_symlink_pairing_key(self):
        if not hasattr(os, "symlink"):
            self.skipTest("symlinks unavailable")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            secret = root / "secret"
            secret.write_bytes(b"s" * 32)
            link = root / "link.key"
            try:
                os.symlink(secret, link)
            except OSError:
                self.skipTest("symlinks unavailable")
            with self.assertRaisesRegex(ValueError, "regular file"):
                client._read_key(link, check_mode=False)

    def test_rejects_nul_args_and_invalid_passive_port(self):
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder) / "app.3dsx"
            app.write_bytes(b"3DSX")
            with self.assertRaisesRegex(ValueError, "NUL"):
                client.deploy(HOST, CODE, app, ["ok", "bad\x00arg"])
        fake = mock.Mock()
        for reply in (
            "227 Entering Passive Mode (127,0,0,1,1,0)",
            "227 Entering Passive Mode (127,0,0,1,68,93)",
            "227 Entering Passive Mode (127,0,0,1,68,110)",
            "227 Entering Passive Mode (127,0,0,1,300,1)",
            "200 Not passive",
        ):
            fake.sendcmd.return_value = reply
            with self.assertRaises(ValueError):
                client._open_passive(fake, HOST)

    def test_main_strips_single_leading_separator(self):
        with tempfile.TemporaryDirectory() as folder:
            key_dir = Path(folder) / ".dartbrew-link"
            key_dir.mkdir(mode=0o700)
            key = key_dir / f"{HOST}.key"
            key.write_bytes(b"k" * 32)
            os.chmod(key, 0o600)
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "deploy") as deploy_mock, \
                 mock.patch("sys.argv", ["client.py", HOST, "run", "app.3dsx", "--", "--flag", "val"]):
                client.main()
            deploy_mock.assert_called_once_with(
                HOST,
                b"k" * 32,
                Path("app.3dsx"),
                ["--flag", "val"],
                return_to_link=True,
            )

    def test_cli_run_no_return_and_push_dispatch(self):
        with tempfile.TemporaryDirectory() as folder:
            key_dir = Path(folder) / ".dartbrew-link"
            key_dir.mkdir(mode=0o700)
            key = key_dir / f"{HOST}.key"
            key.write_bytes(b"k" * 32)
            os.chmod(key, 0o600)
            for argv, expected_call in (
                (
                    ["client.py", HOST, "run", "--no-return", "app.3dsx", "--flag"],
                    mock.call(HOST, b"k" * 32, Path("app.3dsx"), ["--flag"], return_to_link=False),
                ),
                (
                    ["client.py", HOST, "run", "app.3dsx", "--no-return"],
                    mock.call(HOST, b"k" * 32, Path("app.3dsx"), ["--no-return"], return_to_link=True),
                ),
                (
                    ["client.py", HOST, "push", "app.3dsx"],
                    mock.call(HOST, b"k" * 32, Path("app.3dsx")),
                ),
            ):
                with self.subTest(argv=argv):
                    with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                         mock.patch.object(client, "deploy") as deploy_mock, \
                         mock.patch("sys.argv", argv):
                        client.main()
                    self.assertEqual(deploy_mock.call_args_list, [expected_call])

    def test_prepare_launch_args_budget_and_iterators(self):
        # Fixed header is 4 (argc) + len("sdmc:/3ds/dartbrew-link/files/<64hex>.3dsx") + 1 = 104.
        # Worst-case "--dartbrew-link=255.255.255.255\0" is 32 bytes.
        # That leaves 1024 - 104 - 32 - 1 = 887 bytes of payload for a single arg.
        original = ["a" * 887]
        prepared = client._prepare_launch_args(original, paired=True, return_to_link=True)
        self.assertEqual(original, ["a" * 887])
        self.assertEqual(prepared, ["a" * 887, client.LINK_HOST_PEER_ARG])
        with self.assertRaisesRegex(ValueError, "1024 bytes"):
            client._prepare_launch_args(["a" * 888], paired=True, return_to_link=True)
        # Opting out recovers the 32 bytes reserved for the peer IP marker.
        self.assertEqual(
            client._prepare_launch_args(["a" * 919], paired=True, return_to_link=False),
            ["a" * 919],
        )
        with self.assertRaisesRegex(ValueError, "1024 bytes"):
            client._prepare_launch_args(["a" * 920], paired=True, return_to_link=False)
        # Iterator input must be materialized before validation and never fail silently.
        with self.assertRaisesRegex(ValueError, "NUL"):
            client._prepare_launch_args((x for x in ("ok", "bad\x00")), paired=True, return_to_link=True)
        # Oversized args are rejected before deploy() opens the file or any socket.
        with mock.patch.object(client, "connect") as connect_mock:
            with self.assertRaisesRegex(ValueError, "1024 bytes"):
                client.deploy(HOST, b"k" * 32, Path("missing.3dsx"), ["a" * 888])
            connect_mock.assert_not_called()

    def test_default_keys_dir_rejects_empty_and_relative_home(self):
        var = "USERPROFILE" if os.name == "nt" else "HOME"
        for value in ("", "relative/dir"):
            with mock.patch.dict(os.environ, {var: value, "HOME": value}, clear=False):
                with self.assertRaisesRegex(ValueError, "absolute path"):
                    client._default_keys_dir()

    def test_pair_rejects_symlink_ancestor_before_mkdir(self):
        if not hasattr(os, "symlink"):
            self.skipTest("symlinks unavailable")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            home = root / "3ds/dartbrew-link"
            home.mkdir(parents=True)
            (home / "dartbrew-link.3dsx").touch()
            real_base = root / "real"
            real_base.mkdir()
            link_base = root / "link"
            try:
                os.symlink(real_base, link_base)
            except OSError:
                self.skipTest("symlinks unavailable")
            with self.assertRaisesRegex(ValueError, "symbolic link"):
                client.pair(link_base / "newdir/console.key", root)
            self.assertFalse((real_base / "newdir").exists())
            with self.assertRaisesRegex(ValueError, "parent traversal"):
                client.pair(root / "missing" / ".." / "link" / ".dartbrew-link/console.key", root)
            self.assertFalse((root / "missing").exists())

    def test_write_key_exclusive_refuses_existing_target(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "pair.key"
            target.write_bytes(b"e" * 32)
            with self.assertRaisesRegex(ValueError, "already exists"):
                client._write_key_exclusive(target, b"n" * 32)
            self.assertEqual(target.read_bytes(), b"e" * 32)
            self.assertEqual(list(Path(folder).glob("*.tmp")), [])

    def test_download_enforces_byte_cap_and_reparse_detection(self):
        class FakeInfo:
            st_mode = 0o040755
            st_file_attributes = getattr(client, "_REPARSE_POINT", 0x400)

        if client._REPARSE_POINT:
            self.assertTrue(client._is_link_or_reparse(FakeInfo()))
        data_srv = socket.socket()
        data_srv.bind((HOST, 0))
        data_srv.listen(1)
        port = data_srv.getsockname()[1]
        self.addCleanup(data_srv.close)

        def send_big():
            conn, _ = data_srv.accept()
            with conn:
                conn.sendall(b"x" * 20)

        thread = threading.Thread(target=send_big, daemon=True)
        thread.start()
        fake = mock.Mock()
        fake.sendcmd.side_effect = [
            f"227 Passive (127,0,0,1,{port // 256},{port % 256})",
            "150 Opening",
        ]
        with mock.patch.object(client, "PORT", port - 1):
            with self.assertRaisesRegex(ValueError, "exceeded 8 bytes"):
                client._download(fake, HOST, "RETR ctr-runtime.log", lambda _: None, max_bytes=8)
        thread.join(timeout=3)

    def test_link_ftp_bounds_lines_rejects_multiline_enforces_deadline_and_sanitizes(self):
        import time

        cases = [
            (b"220-multiline\r\n220 done\r\n", ValueError, "Unsupported or malformed"),
            (b"A" * (client.MAX_LINE_BYTES + 2) + b"\r\n", ValueError, "exceeded maximum length"),
            (b"220 hi\x00there\r\n", ValueError, "NUL byte"),
            (b"220 \xff\xfe\r\n", ValueError, "Invalid UTF-8"),
            (b"530 \x1b]0;pwn\x07\r\n", ftplib.error_perm, r"530 \?\]0;pwn\?"),
        ]
        for payload, exc_type, pattern in cases:
            srv = socket.socket()
            srv.bind((HOST, 0))
            srv.listen(1)
            port = srv.getsockname()[1]

            def send_payload(data=payload, listener=srv):
                conn, _ = listener.accept()
                with conn:
                    conn.sendall(data)
                listener.close()

            thread = threading.Thread(target=send_payload, daemon=True)
            thread.start()
            with mock.patch.object(client, "PORT", port):
                with self.assertRaisesRegex(exc_type, pattern):
                    client.connect(HOST, b"k" * 32, timeout=2)
            thread.join(timeout=3)

        # Slow drip must fail at the shared handshake deadline.
        srv = socket.socket()
        srv.bind((HOST, 0))
        srv.listen(1)
        port = srv.getsockname()[1]
        stop = threading.Event()

        def drip():
            conn, _ = srv.accept()
            with conn:
                while not stop.is_set():
                    try:
                        conn.sendall(b"2")
                    except OSError:
                        break
                    stop.wait(0.08)
            srv.close()

        thread = threading.Thread(target=drip, daemon=True)
        thread.start()
        start = time.monotonic()
        try:
            with mock.patch.object(client, "PORT", port):
                with self.assertRaises((TimeoutError, OSError)):
                    client.connect(HOST, b"k" * 32, timeout=0.3)
        finally:
            stop.set()
            thread.join(timeout=3)
        self.assertLess(time.monotonic() - start, 1.5)

        # Post-login getline() (deadline=None) still enforces a per-line deadline.
        srv = socket.socket()
        srv.bind((HOST, 0))
        srv.listen(1)
        port = srv.getsockname()[1]
        stop = threading.Event()

        def drip_post_login():
            conn, _ = srv.accept()
            with conn:
                while not stop.is_set():
                    try:
                        conn.sendall(b"2")
                    except OSError:
                        break
                    stop.wait(0.08)
            srv.close()

        thread = threading.Thread(target=drip_post_login, daemon=True)
        thread.start()
        ftp = client._LinkFTP(timeout=0.25)
        start = time.monotonic()
        try:
            ftp.connect(HOST, port)
        except (TimeoutError, OSError):
            pass
        else:
            ftp.close()
            self.fail("Expected timeout on post-login slow drip")
        finally:
            stop.set()
            ftp.close()
            thread.join(timeout=3)
        self.assertLess(time.monotonic() - start, 1.5)

        self.assertEqual(
            client._sanitize_list_bytes(b"ok\r\n\x1b[31mbad\x07\x80\n"),
            b"ok\r\n?[31mbad??\n",
        )
        self.assertEqual(
            client._sanitize_tty_text("ok\t猫\r\n\x1b\x7f\u009b[31m"),
            "ok\t猫\r\n???[31m",
        )


class LinkTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app, cls.hash = _load_app()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.server = subprocess.Popen(
            [OUT / "host"], cwd=self.folder, stdout=subprocess.PIPE, text=True
        )
        self.addCleanup(self.stop)
        self.assertEqual(self.server.stdout.readline().strip(), "Listening")

    def stop(self):
        if self.server.poll() is None:
            self.server.terminate()
            self.server.wait(timeout=3)
        if not self.server.stdout.closed:
            self.server.stdout.close()

    def test_address_loss_leaves_dead_listener_for_reconnect(self):
        (self.folder / ".offline").touch()
        self.assertEqual(self.server.wait(timeout=5), 0)
        self.assertFalse((self.folder / ".launch").exists())

    def test_mutual_auth_rejects_forged_server_and_site_last(self):
        key = b"k" * 32
        seen_pass = False
        srv = socket.socket()
        srv.bind((HOST, 0))
        srv.listen(2)
        port = srv.getsockname()[1]
        self.addCleanup(srv.close)

        def serve_fake():
            nonlocal seen_pass
            conn, _ = srv.accept()
            with conn:
                conn.sendall(b"220 dartbrew-link\r\n")
                conn.recv(256)
                conn.sendall(f"331 {'a' * 32} {'0' * 64}\r\n".encode())
                data = conn.recv(256)
                if data.startswith(b"PASS "):
                    seen_pass = True
            conn, _ = srv.accept()
            with conn:
                conn.sendall(b"220 dartbrew-link\r\n")
                line = conn.recv(256).decode().strip()
                client_nonce = line.split(" ")[2]
                server_nonce = "b" * 32
                tag = client.sign(key, client_nonce, f"{server_nonce} SERVER")
                conn.sendall(f"331 {server_nonce} {tag}\r\n".encode())
                conn.recv(256)
                conn.sendall(b"230 Welcome\r\n")
                conn.recv(256)
                conn.sendall(f"200 {'0' * 64} {'c' * 32}\r\n".encode())

        thread = threading.Thread(target=serve_fake, daemon=True)
        thread.start()
        with mock.patch.object(client, "PORT", port):
            with self.assertRaisesRegex(ValueError, "Server authentication failed"):
                client.connect(HOST, key)
            self.assertFalse(seen_pass)
            with client.connect(HOST, key) as ftp:
                with self.assertRaisesRegex(ValueError, "SITE LAST authentication failed"):
                    client._check_last(ftp, key)
        thread.join(timeout=3)

    def test_second_unauthenticated_user_closes_connection(self):
        with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
            sock.recv(256)
            sock.sendall(f"USER auto {'a' * 32}\r\n".encode())
            self.assertTrue(sock.recv(256).startswith(b"331 "))
            sock.sendall(f"USER auto {'b' * 32}\r\n".encode())
            self.assertTrue(sock.recv(256).startswith(b"530 "))
            self.assertEqual(sock.recv(256), b"")

    def test_stray_passive_peer_does_not_abort_transfer(self):
        with client.connect(HOST, CODE) as ftp:
            reply = ftp.sendcmd("PASV")
            m = client._PASV_PORT_RE.search(reply)
            port = int(m.group(1)) * 256 + int(m.group(2))
            try:
                stray = socket.socket()
                stray.settimeout(2)
                stray.bind(("127.0.0.2", 0))
                stray.connect((HOST, port))
            except OSError:
                stray.close()
                self.skipTest("127.0.0.2 loopback alias unavailable")
            with stray:
                with socket.create_connection((HOST, port), timeout=3) as data:
                    ftp.sendcmd("STOR straytest")
                    data.sendall(b"ok")
            ftp.voidresp()
            self.assertEqual((self.folder / "straytest").read_bytes(), b"ok")

    def test_interrupted_return_never_confirms_completion(self):
        key = b"k" * 32
        receipt = "0123456789abcdef" * 2
        for flag, value, expected in (
            ("--interrupted", receipt, "interrupted:" + receipt),
            ("--receipt", receipt, receipt),
            ("--receipt", receipt[:-1], ""),
            ("--receipt", "x" * 32, ""),
            ("--unrelated", receipt, ""),
        ):
            self.stop()
            self.server = subprocess.Popen(
                [OUT / "host", flag, value], cwd=self.folder,
                stdout=subprocess.PIPE, text=True
            )
            display = self.server.stdout.readline().strip()
            self.assertTrue(display.startswith("Listening"))
            self.assertEqual("interrupted" in display, flag == "--interrupted")
            with client.connect(HOST, key) as ftp:
                self.assertEqual(client._check_last(ftp, key), expected)
            if flag == "--interrupted":
                client.wait_return(HOST, key, receipt, timeout=3, interrupted=True)
                with self.assertRaisesRegex(ValueError, "interrupted"):
                    client.wait_return(HOST, key, receipt, timeout=3)
                with client.connect(HOST, key) as ftp:
                    self.assertEqual(ftp.voidcmd("NOOP"), "200 OK")
            elif expected == receipt:
                with self.assertRaisesRegex(ValueError, "normal completion"):
                    client.wait_return(HOST, key, receipt, timeout=3, interrupted=True)

    def test_download_eof_precedes_completion(self):
        with client.connect(HOST, CODE) as ftp:
            ftp.storbinary("STOR probe", io.BytesIO(self.app))
            for cmd in ("LIST", "NLST", "RETR probe"):
                with ftp.transfercmd(cmd) as data:
                    received = bytearray()
                    while chunk := data.recv(4096):
                        received.extend(chunk)
                    if cmd == "RETR probe":
                        self.assertEqual(received, self.app)
                    else:
                        self.assertTrue(received.endswith(b"probe\r\n"))
                    data.sendall(b"unexpected")
                with self.assertRaisesRegex(ftplib.error_temp, "426"):
                    ftp.voidresp()
                ftp.voidcmd("NOOP")

    def test_login_and_inbox(self):
        with self.assertRaisesRegex(ftplib.error_perm, "530"):
            client.connect(HOST, "wrong")
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd("SITE FREE"), "200 16777216")
            for name in ("../outside", "/absolute", "sdmc:escape", ".approve", "ctr-runtime.log"):
                with self.assertRaises(ftplib.error_temp):
                    ftp.storbinary("STOR " + name, io.BytesIO(b"test"))
            ftp.storbinary("STOR sample", io.BytesIO(b"test"))
            with self.assertRaises(ftplib.error_temp):
                ftp.storbinary("STOR sample", io.BytesIO(b"other"))
            self.assertEqual(ftp.nlst(), ["sample"])
            output = io.BytesIO()
            ftp.retrbinary("RETR sample", output.write)
            self.assertEqual(output.getvalue(), b"test")
            ftp.delete("sample")
            self.assertEqual(ftp.nlst(), [])

    def test_resume_and_launch(self):
        with client.connect(HOST, CODE) as ftp:
            ftp.sendcmd(f"SITE PUT {self.hash} {len(self.app)}")
            with self.assertRaises(ftplib.error_temp):
                ftp.storbinary(f"STOR {self.hash}.part", io.BytesIO(self.app[:321]))
            with self.assertRaises(ftplib.error_perm):
                ftp.sendcmd("SITE COMMIT")
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd(f"SITE PUT {self.hash} {len(self.app)}"), "200 321")
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app), compress=False)
            self.assertEqual((self.folder / (self.hash + ".3dsx")).read_bytes(), self.app)
            with self.assertRaisesRegex(ftplib.error_perm, "declined"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE RUN {self.hash} " + "61" * 1000 + "00")
        (self.folder / ".approve").touch()
        client.deploy(HOST, CODE, OUT / "return-probe.3dsx", ["hello world", "", "猫"])
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (4,))
        self.assertEqual(block[4:].split(b"\0")[:4], [
            f"sdmc:/3ds/dartbrew-link/files/{self.hash}.3dsx".encode(),
            b"hello world", b"", "猫".encode()
        ])

    def test_resume_multi_chunk_and_corrupt_partial(self):
        self.assertGreater(len(self.app), 70000)
        partial_path = self.folder / f"{self.hash}.part"
        partial_path.write_bytes(self.app[:70000])
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd(f"SITE PUT {self.hash} {len(self.app)}"), "200 70000")
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app), compress=False)
            self.assertEqual((self.folder / f"{self.hash}.3dsx").read_bytes(), self.app)
            (self.folder / f"{self.hash}.3dsx").unlink()
            corrupt_prefix = bytes([self.app[0] ^ 1]) + self.app[1:70000]
            partial_path.write_bytes(corrupt_prefix)
            with self.assertRaisesRegex(ftplib.error_perm, "Invalid header or digest"):
                client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app), compress=False)
            self.assertFalse(partial_path.exists())

    def test_invalid_images_and_reloc_size_gt_8(self):
        def change(offset, value):
            data = bytearray(self.app)
            struct.pack_into("<I", data, offset, value)
            return data

        header_size = struct.unpack_from("<H", self.app, 4)[0]
        with client.connect(HOST, CODE) as ftp:
            for data in (self.app[:32], self.app[:-1], change(4, 0), change(16, 0),
                         change(28, 0xffffffff), change(32, 4),
                         change(40, len(self.app) + 1), change(header_size, 0xffffffff)):
                digest = hashlib.sha256(data).hexdigest()
                with self.assertRaisesRegex(ftplib.error_perm, "Invalid header"):
                    client.upload(ftp, HOST, io.BytesIO(data), digest, len(data))
                self.assertFalse((self.folder / (digest + ".part")).exists())
                (self.folder / (digest + ".3dsx")).write_bytes(data)
                with self.assertRaisesRegex(ftplib.error_perm, "Corrupt destination"):
                    ftp.sendcmd(f"SITE PUT {digest} {len(data)}")
                with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                    ftp.sendcmd(f"SITE RUN {digest}")
                self.assertEqual(ftp.voidcmd("NOOP"), "200 OK")

            # Construct a minimal valid 3DSX with relocSize == 12 (non-count trailing word).
            reloc = struct.pack("<III", 0, 0, 0xdeadbeef)
            header = struct.pack("<4sHHIIIIII", b"3DSX", 32, 12, 0, 0, 4, 0, 0, 0)
            valid_big_reloc = header + reloc * 3 + b"\x00\x00\x00\x00"
            digest = hashlib.sha256(valid_big_reloc).hexdigest()
            client.upload(ftp, HOST, io.BytesIO(valid_big_reloc), digest, len(valid_big_reloc))

            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            self.assertFalse((self.folder / ".launch").exists())

    def test_space_integrity_and_tampering(self):
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_temp, "452"):
                ftp.sendcmd(f"SITE PUT {self.hash} 16777216")
            for data in (self.app[:-1] + bytes([self.app[-1] ^ 1]), bytes(len(self.app))):
                digest = self.hash if data.startswith(b"3DSX") else hashlib.sha256(data).hexdigest()
                with self.assertRaisesRegex(ftplib.error_perm, "550"):
                    client.upload(ftp, HOST, io.BytesIO(data), digest, len(self.app))
                self.assertEqual(ftp.nlst(), [])
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            (self.folder / (self.hash + ".3dsx")).write_bytes(bytes(len(self.app)))
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
            # Same-session DELE must invalidate the cached verified digest even
            # if a replacement with a valid 3DSX header and same size appears.
            tampered = self.app[:-1] + bytes([self.app[-1] ^ 1])
            (self.folder / (self.hash + ".3dsx")).write_bytes(self.app)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            ftp.delete(self.hash + ".3dsx")
            (self.folder / (self.hash + ".3dsx")).write_bytes(tampered)
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
            # Same-session non-upload STOR must also invalidate verifiedDigest.
            (self.folder / (self.hash + ".3dsx")).write_bytes(self.app)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            ftp.storbinary("STOR sidecar", io.BytesIO(b"ok"))
            (self.folder / (self.hash + ".3dsx")).write_bytes(tampered)
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
        # Cold session must also detect disk tampering with a valid header.
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")

    def test_putz_validation_and_rejection(self):
        with client.connect(HOST, CODE) as ftp:
            # REST != 0 is refused on compressed uploads.
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 0")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd("REST 1")

            cases = {
                "corrupt": (self.hash, len(self.app), b"not-zlib-at-all"),
                "bomb": (self.hash, len(self.app), zlib.compress(self.app + b"X", level=1)),
                "truncated": (self.hash, len(self.app), zlib.compress(self.app, level=1)[:-6]),
                "trailing": (self.hash, len(self.app), zlib.compress(self.app, level=1) + b"\x00"),
                "short_valid": (self.hash, len(self.app), zlib.compress(self.app[:-1], level=1)),
                "sync_flush_dos": (
                    hashlib.sha256(b"3DSX" + b"\x00" * 28).hexdigest(),
                    32,
                    b"\x78\x01" + b"\x00\x00\x00\xff\xff" * 400,
                ),
            }
            for label, (digest, size, wire) in cases.items():
                with self.subTest(case=label):
                    self.assertEqual(ftp.sendcmd(f"SITE PUTZ {digest} {size}"), "200 0")
                    with client._open_passive(ftp, HOST) as data:
                        client._verify_reply(ftp.sendcmd(f"STOR {digest}.part"), 150)
                        data.sendall(wire)
                    with self.assertRaisesRegex(ftplib.error_temp, "426"):
                        ftp.voidresp()
                    self.assertFalse((self.folder / f"{digest}.part").exists())
                    self.assertFalse((self.folder / f"{digest}.3dsx").exists())
                    self.assertEqual(ftp.voidcmd("NOOP"), "200 OK")

            # Valid compressed upload cleans up stale .part and launches in one session.
            (self.folder / f"{self.hash}.part").write_bytes(b"stale")
            (self.folder / ".approve").touch()
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            self.assertEqual((self.folder / f"{self.hash}.3dsx").read_bytes(), self.app)
            self.assertFalse((self.folder / f"{self.hash}.part").exists())
            self.assertEqual(ftp.sendcmd(f"SITE RUN {self.hash}"), "200 Launch scheduled")
        self.assertEqual(self.server.wait(timeout=3), 0)

    def test_client_upload_falls_back_on_502(self):
        fake = mock.Mock()
        fake.sendcmd.side_effect = [
            ftplib.error_perm("502 Unsupported"),
            "200 ready",
        ]
        client.upload(fake, HOST, io.BytesIO(self.app), self.hash, len(self.app))
        self.assertEqual(
            [c.args[0] for c in fake.sendcmd.call_args_list],
            [f"SITE PUTZ {self.hash} {len(self.app)}", f"SITE PUT {self.hash} {len(self.app)}"],
        )

    def test_dill_inbox_staging_and_run_refusal(self):
        valid_dill = b"\x90\xab\xcd\xef" + (b"dart-kernel" * 64)
        valid_hash = hashlib.sha256(valid_dill).hexdigest()
        bad_dill = b"\x00\x01\x02\x03" + (b"not-kernel" * 16)
        bad_hash = hashlib.sha256(bad_dill).hexdigest()
        with client.connect(HOST, CODE) as ftp:
            # Reject invalid payload type in client and on server, and oversized kernel (> 16 MiB).
            with self.assertRaisesRegex(ValueError, "Unsupported payload kind"):
                client.upload(ftp, HOST, io.BytesIO(valid_dill), valid_hash, len(valid_dill), kind="bogus")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE PUT {valid_hash} {len(valid_dill)} bogus")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE PUT {valid_hash} {len(valid_dill)} dill extra")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE PUTZ {valid_hash} {16 * 1024 * 1024 + 1} dill")
            # Reject bad kernel magic and remove .dill.part.
            with self.assertRaisesRegex(ftplib.error_perm, "Invalid header"):
                client.upload(ftp, HOST, io.BytesIO(bad_dill), bad_hash, len(bad_dill), kind="dill")
            self.assertFalse((self.folder / f"{bad_hash}.dill.part").exists())
            self.assertFalse((self.folder / f"{bad_hash}.dill").exists())
            # Stage valid kernel via PUTZ and refuse SITE RUN on its digest.
            client.upload(ftp, HOST, io.BytesIO(valid_dill), valid_hash, len(valid_dill), kind="dill")
            self.assertEqual((self.folder / f"{valid_hash}.dill").read_bytes(), valid_dill)
            self.assertEqual(
                ftp.sendcmd(f"SITE PUT {valid_hash} {len(valid_dill)} dill"),
                "200 ready",
            )
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {valid_hash}")
            # Uncompressed PUT path for a second kernel.
            second_dill = b"\x90\xab\xcd\xef" + b"second"
            second_hash = hashlib.sha256(second_dill).hexdigest()
            client.upload(
                ftp, HOST, io.BytesIO(second_dill), second_hash, len(second_dill),
                kind="dill", compress=False,
            )
            self.assertEqual((self.folder / f"{second_hash}.dill").read_bytes(), second_dill)

    def test_paired_launch_requires_fresh_signature_and_no_button(self):
        key = b"k" * 32
        with self.assertRaisesRegex(ValueError, "Server authentication failed"):
            client.connect(HOST, b"z" * 32)
        with client.connect(HOST, key) as ftp:
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            tag = client.sign(key, ftp.nonce, "RUN " + self.hash)
            with self.assertRaisesRegex(ftplib.error_perm, "signature"):
                ftp.sendcmd(f"SITE RUN {tag} {self.hash} 6100")
        with client.connect(HOST, key) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "signature"):
                ftp.sendcmd(f"SITE RUN {tag} {self.hash}")
        receipt = "0123456789abcdef" * 2
        client.deploy(HOST, key, OUT / "return-probe.3dsx",
                      ["--auto", receipt, "two words", "--dartbrew-link=peer"])
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (5,))
        self.assertEqual(block[4:].split(b"\0")[1:4],
                         [b"--auto", receipt.encode(), b"two words"])
        self.assertEqual(block[4:].split(b"\0")[4], b"--dartbrew-link=127.0.0.1")
        self.server.stdout.close()
        self.server = subprocess.Popen(
            [OUT / "host", receipt], cwd=self.folder, stdout=subprocess.PIPE, text=True
        )
        self.assertEqual(self.server.stdout.readline().strip(), "Listening")
        client.wait_return(HOST, key, receipt, timeout=3)
        with self.assertRaises(TimeoutError):
            client.wait_return(HOST, key, "stale", timeout=0.5)

    def test_paired_deploy_default_return_to_link(self):
        key = b"k" * 32
        args = ["--ctr-run=schema=2"]
        client.deploy(HOST, key, OUT / "return-probe.3dsx", args)
        self.assertEqual(args, ["--ctr-run=schema=2"])
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (3,))
        self.assertEqual(
            block[4:].split(b"\0")[1:3],
            [b"--ctr-run=schema=2", b"--dartbrew-link=127.0.0.1"],
        )

    def test_paired_deploy_empty_args_appends_peer_marker(self):
        key = b"k" * 32
        client.deploy(HOST, key, OUT / "return-probe.3dsx", [])
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (2,))
        self.assertEqual(block[4:].split(b"\0")[1], b"--dartbrew-link=127.0.0.1")

    def test_paired_deploy_no_duplicate_peer_marker(self):
        key = b"k" * 32
        client.deploy(HOST, key, OUT / "return-probe.3dsx", ["--flag", client.LINK_HOST_PEER_ARG])
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (3,))
        self.assertEqual(
            block[4:].split(b"\0")[1:3],
            [b"--flag", b"--dartbrew-link=127.0.0.1"],
        )

    def test_paired_deploy_return_to_link_false_omits_marker(self):
        key = b"k" * 32
        client.deploy(HOST, key, OUT / "return-probe.3dsx", ["--flag"], return_to_link=False)
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (2,))
        self.assertEqual(block[4:].split(b"\0")[1], b"--flag")
        self.server.stdout.close()
        (self.folder / ".launch").unlink()
        self.server = subprocess.Popen(
            [OUT / "host"], cwd=self.folder, stdout=subprocess.PIPE, text=True
        )
        self.assertEqual(self.server.stdout.readline().strip(), "Listening")
        client.deploy(HOST, key, OUT / "return-probe.3dsx", [], return_to_link=False)
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(struct.unpack("<I", block[:4]), (1,))

    def test_paired_deploy_args_none_does_not_launch(self):
        key = b"k" * 32
        client.deploy(HOST, key, OUT / "return-probe.3dsx", None)
        self.assertFalse((self.folder / ".launch").exists())
        with client.connect(HOST, key) as ftp:
            self.assertEqual(ftp.voidcmd("NOOP"), "200 OK")

    def test_probe_preserves_exact_argv(self):
        key = b"k" * 32
        for interrupt, flag, expected_argc in (
            (False, b"--auto", 4),
            (True, b"--interrupt", 3),
        ):
            with self.subTest(interrupt=interrupt):
                with mock.patch.object(client, "wait_return"):
                    client.probe(HOST, key, OUT / "return-probe.3dsx", interrupt=interrupt)
                self.assertEqual(self.server.wait(timeout=3), 0)
                block = (self.folder / ".launch").read_bytes()
                self.assertEqual(struct.unpack("<I", block[:4]), (expected_argc,))
                self.assertEqual(block[4:].split(b"\0")[1], flag)
                self.server.stdout.close()
                (self.folder / ".launch").unlink()
                self.server = subprocess.Popen(
                    [OUT / "host"], cwd=self.folder, stdout=subprocess.PIPE, text=True
                )
                self.assertEqual(self.server.stdout.readline().strip(), "Listening")
