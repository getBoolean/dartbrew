import errno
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

    def test_deploy_retries_transient_stops_on_452_and_never_replays_launch(self):
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder) / "app.3dsx"
            app.write_bytes(b"3DSX" + b"\x00" * 28)

            # Transient errors before upload completes retry up to 3 times and succeed.
            fake_ok = mock.Mock()
            fake_ok.nonce = "a" * 32
            fake_ok.sendcmd.return_value = "200 Launch scheduled"
            with mock.patch.object(client, "connect", side_effect=[
                    EOFError("dropped"),
                    ftplib.error_temp("426 Temporary failure"),
                    fake_ok,
                 ]) as conn_mock, \
                 mock.patch.object(client, "upload"), \
                 mock.patch.object(client.time, "sleep") as sleep_mock:
                client.deploy(HOST, b"k" * 32, app, ["--flag"])
            self.assertEqual(conn_mock.call_count, 3)
            self.assertEqual(sleep_mock.call_count, 2)

            # 452 full-SD error must NOT retry.
            with mock.patch.object(client, "connect", side_effect=[
                    ftplib.error_temp("452 Insufficient SD space"),
                 ]) as conn_mock, \
                 mock.patch.object(client.time, "sleep") as sleep_mock:
                with self.assertRaisesRegex(ftplib.error_temp, "452"):
                    client.deploy(HOST, b"k" * 32, app, ["--flag"])
            self.assertEqual(conn_mock.call_count, 1)
            sleep_mock.assert_not_called()

            # Connection drop after upload during SITE RUN raises ConnectionError without replay.
            fake_drop = mock.Mock()
            fake_drop.nonce = "b" * 32
            fake_drop.sendcmd.side_effect = EOFError("lost ack")
            with mock.patch.object(client, "connect", return_value=fake_drop) as conn_mock, \
                 mock.patch.object(client, "upload"):
                with self.assertRaisesRegex(ConnectionError, "Launch unconfirmed"):
                    client.deploy(HOST, b"k" * 32, app, ["--flag"])
            self.assertEqual(conn_mock.call_count, 1)

    def test_write_key_exclusive_hardlink_unsupported_fallback(self):
        for err in (
            PermissionError(errno.EPERM, "Operation not permitted"),
            OSError(errno.EOPNOTSUPP, "Operation not supported"),
        ):
            with self.subTest(errno=err.errno):
                with tempfile.TemporaryDirectory() as folder:
                    target = Path(folder) / "pair.key"
                    with mock.patch.object(client.os, "link", side_effect=err):
                        client._write_key_exclusive(target, b"f" * 32)
                    self.assertEqual(target.read_bytes(), b"f" * 32)
                    self.assertEqual(list(Path(folder).glob("*.tmp")), [])
                    with mock.patch.object(client.os, "link", side_effect=err):
                        with self.assertRaisesRegex(ValueError, "already exists"):
                            client._write_key_exclusive(target, b"x" * 32)
                    self.assertEqual(target.read_bytes(), b"f" * 32)
                    self.assertEqual(list(Path(folder).glob("*.tmp")), [])

    def test_posix_key_and_dir_permissions_enforced(self):
        if os.name != "posix":
            self.skipTest("POSIX permissions unavailable")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            home = root / "3ds/dartbrew-link"
            home.mkdir(parents=True)
            (home / "dartbrew-link.3dsx").touch()
            key_dir = root / ".dartbrew-link"
            key_dir.mkdir(mode=0o755)
            key = key_dir / f"{HOST}.key"
            key.write_bytes(b"k" * 32)
            os.chmod(key, 0o644)

            with self.assertRaisesRegex(ValueError, "Key directory permissions"):
                client.pair(key, root)
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch("sys.argv", ["client.py", HOST, "status"]):
                with self.assertRaisesRegex(ValueError, "Key directory permissions"):
                    client.main()

            os.chmod(key_dir, 0o700)
            with self.assertRaisesRegex(ValueError, "Pairing key permissions"):
                client._read_key(key, check_mode=True)
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch("sys.argv", ["client.py", HOST, "status"]):
                with self.assertRaisesRegex(ValueError, "Pairing key permissions"):
                    client.main()

    def test_upload_propagates_non_502_and_rejects_bad_offsets(self):
        digest = "0" * 64
        fake = mock.Mock()
        fake.sendcmd.side_effect = ftplib.error_perm("550 Corrupt destination")
        with self.assertRaisesRegex(ftplib.error_perm, "550"):
            client.upload(fake, HOST, io.BytesIO(b"x" * 32), digest, 32)
        self.assertEqual(fake.sendcmd.call_count, 1)

        for compress, bad_offset in ((False, "-1"), (False, "33"), (True, "1")):
            with self.subTest(compress=compress, bad_offset=bad_offset):
                fake = mock.Mock()
                fake.sendcmd.return_value = f"200 {bad_offset}"
                with self.assertRaisesRegex(ValueError, "offset"):
                    client.upload(fake, HOST, io.BytesIO(b"x" * 32), digest, 32, compress=compress)

    def test_cli_status_log_manual_and_invalid_ipv4(self):
        import ipaddress

        with tempfile.TemporaryDirectory() as folder:
            key_dir = Path(folder) / ".dartbrew-link"
            key_dir.mkdir(mode=0o700)
            key = key_dir / f"{HOST}.key"
            key.write_bytes(b"k" * 32)
            os.chmod(key, 0o600)

            fake_ftp = mock.MagicMock()
            fake_ftp.__enter__.return_value = fake_ftp
            fake_ftp.sendcmd.return_value = "200 12345"
            out = io.StringIO()
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch("sys.stdout", out), \
                 mock.patch("sys.argv", ["client.py", HOST, "status"]):
                client.main()
            self.assertEqual(out.getvalue().strip(), "12345 bytes free")

            # TTY log splits a multi-byte UTF-8 character across chunks and sanitizes ANSI.
            cat_bytes = "猫".encode("utf-8")

            def fake_download(_ftp, _host, cmd, sink, **_kwargs):
                self.assertEqual(cmd, "RETR ctr-runtime.log")
                sink(b"hi " + cat_bytes[:2])
                sink(cat_bytes[2:] + b" \x1b[31mok\n")

            class FakeTtyOut(io.StringIO):
                def isatty(self):
                    return True

            tty_out = FakeTtyOut()
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch.object(client, "_download", side_effect=fake_download), \
                 mock.patch("sys.stdout", tty_out), \
                 mock.patch("sys.argv", ["client.py", HOST, "log"]):
                client.main()
            self.assertEqual(tty_out.getvalue(), "hi 猫 ?[31mok\n")

            # Non-TTY log streams raw bytes unchanged.
            raw_buf = io.BytesIO()

            class FakeRawOut:
                buffer = raw_buf

                def isatty(self):
                    return False

            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch.object(client, "_download", side_effect=fake_download), \
                 mock.patch("sys.stdout", FakeRawOut()), \
                 mock.patch("sys.argv", ["client.py", HOST, "log"]):
                client.main()
            self.assertEqual(raw_buf.getvalue(), b"hi " + cat_bytes + b" \x1b[31mok\n")

            # Non-TTY missing key refuses without prompting; --manual uses getpass.
            empty_dir = Path(folder) / "empty-keys"
            empty_dir.mkdir(mode=0o700)

            class NonTtyIn:
                def isatty(self):
                    return False

            with mock.patch.object(client, "_default_keys_dir", return_value=empty_dir), \
                 mock.patch("sys.stdin", NonTtyIn()), \
                 mock.patch("sys.argv", ["client.py", HOST, "status"]):
                with self.assertRaises(SystemExit) as ctx:
                    client.main()
            self.assertNotEqual(ctx.exception.code, 0)

            out = io.StringIO()
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch("getpass.getpass", return_value=CODE) as gp_mock, \
                 mock.patch.object(client, "connect", return_value=fake_ftp) as conn_mock, \
                 mock.patch("sys.stdout", out), \
                 mock.patch("sys.argv", ["client.py", HOST, "--manual", "status"]):
                client.main()
            gp_mock.assert_called_once()
            self.assertEqual(conn_mock.call_args.args, (HOST, CODE))

            # Invalid IPv4 rejected cleanly.
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch("sys.argv", ["client.py", "not-an-ip", "status"]):
                with self.assertRaises(ipaddress.AddressValueError):
                    client.main()


class LinkTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app, cls.hash = _load_app()

    def _start_server(self, *args):
        env = {**os.environ, "DARTBREW_LINK_ROOT": str(self.sd)}
        self.server = subprocess.Popen(
            [OUT / "host", *args],
            cwd=self.folder,
            env=env,
            stdout=subprocess.PIPE,
            text=True,
        )
        return self.server.stdout.readline().strip()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.sd = self.folder / "sd"
        self.inbox = self.sd / "3ds/dartbrew-link/files"
        self.inbox.mkdir(parents=True)
        self.addCleanup(self.stop)
        self.assertEqual(self._start_server(), "Listening")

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
            self.assertEqual((self.sd / "straytest").read_bytes(), b"ok")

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
            display = self._start_server(flag, value)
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
                        self.assertIn(b"probe\r\n", received)
                    data.sendall(b"unexpected")
                with self.assertRaisesRegex(ftplib.error_temp, "426"):
                    ftp.voidresp()
                ftp.voidcmd("NOOP")

    def test_login_and_inbox(self):
        with self.assertRaisesRegex(ftplib.error_perm, "530"):
            client.connect(HOST, "wrong")
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd("SITE FREE"), "200 16777216")
            self.assertEqual(ftp.pwd(), "/")
            for name in ("../outside", "sdmc:escape", "bad\\name"):
                with self.assertRaisesRegex(ftplib.error_perm, "550"):
                    ftp.storbinary("STOR " + name, io.BytesIO(b"test"))
            ftp.storbinary("STOR sample", io.BytesIO(b"test"))
            ftp.storbinary("STOR sample", io.BytesIO(b"updated"))
            self.assertIn("sample", ftp.nlst())
            output = io.BytesIO()
            ftp.retrbinary("RETR sample", output.write)
            self.assertEqual(output.getvalue(), b"updated")
            ftp.delete("sample")
            self.assertNotIn("sample", ftp.nlst())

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
            self.assertEqual((self.inbox / (self.hash + ".3dsx")).read_bytes(), self.app)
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
        partial_path = self.inbox / f"{self.hash}.part"
        partial_path.write_bytes(self.app[:70000])
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd(f"SITE PUT {self.hash} {len(self.app)}"), "200 70000")
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app), compress=False)
            self.assertEqual((self.inbox / f"{self.hash}.3dsx").read_bytes(), self.app)
            (self.inbox / f"{self.hash}.3dsx").unlink()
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
                self.assertFalse((self.inbox / (digest + ".part")).exists())
                (self.inbox / (digest + ".3dsx")).write_bytes(data)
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
                self.assertEqual(ftp.nlst("/3ds/dartbrew-link/files"), [])
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            (self.inbox / (self.hash + ".3dsx")).write_bytes(bytes(len(self.app)))
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
            # Same-session DELE must invalidate the cached verified digest even
            # if a replacement with a valid 3DSX header and same size appears.
            tampered = self.app[:-1] + bytes([self.app[-1] ^ 1])
            (self.inbox / (self.hash + ".3dsx")).write_bytes(self.app)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            ftp.delete("/3ds/dartbrew-link/files/" + self.hash + ".3dsx")
            (self.inbox / (self.hash + ".3dsx")).write_bytes(tampered)
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
            # Same-session non-upload STOR must also invalidate verifiedDigest.
            (self.inbox / (self.hash + ".3dsx")).write_bytes(self.app)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            ftp.storbinary("STOR sidecar", io.BytesIO(b"ok"))
            (self.inbox / (self.hash + ".3dsx")).write_bytes(tampered)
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
                    self.assertFalse((self.inbox / f"{digest}.part").exists())
                    self.assertFalse((self.inbox / f"{digest}.3dsx").exists())
                    self.assertEqual(ftp.voidcmd("NOOP"), "200 OK")

            # Valid compressed upload cleans up stale .part and launches in one session.
            (self.inbox / f"{self.hash}.part").write_bytes(b"stale")
            (self.folder / ".approve").touch()
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            self.assertEqual((self.inbox / f"{self.hash}.3dsx").read_bytes(), self.app)
            self.assertFalse((self.inbox / f"{self.hash}.part").exists())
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
            self.assertFalse((self.inbox / f"{bad_hash}.dill.part").exists())
            self.assertFalse((self.inbox / f"{bad_hash}.dill").exists())
            # Stage valid kernel via PUTZ and refuse SITE RUN on its digest.
            client.upload(ftp, HOST, io.BytesIO(valid_dill), valid_hash, len(valid_dill), kind="dill")
            self.assertEqual((self.inbox / f"{valid_hash}.dill").read_bytes(), valid_dill)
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
            self.assertEqual((self.inbox / f"{second_hash}.dill").read_bytes(), second_dill)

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
        self.assertEqual(self._start_server(receipt), "Listening")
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
        self.assertEqual(self._start_server(), "Listening")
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
                self.assertEqual(self._start_server(), "Listening")

    def test_full_sd_navigation_and_mutations(self):
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.pwd(), "/")
            ftp.voidcmd("CDUP")
            self.assertEqual(ftp.pwd(), "/")
            self.assertEqual(ftp.mkd("/games"), "/games")
            ftp.cwd("/games")
            self.assertEqual(ftp.pwd(), "/games")
            ftp.mkd("nested")
            ftp.cwd("nested")
            self.assertEqual(ftp.pwd(), "/games/nested")

            # Upload new file, overwrite existing file, SIZE, and RETR with REST.
            ftp.storbinary("STOR save.bin", io.BytesIO(b"0123456789abcdef"))
            self.assertEqual(ftp.size("save.bin"), 16)
            ftp.storbinary("STOR save.bin", io.BytesIO(b"ABCDEFGHIJKLMNOPQRST"))
            self.assertEqual(ftp.size("save.bin"), 20)
            out = io.BytesIO()
            ftp.retrbinary("RETR save.bin", out.write, rest=10)
            self.assertEqual(out.getvalue(), b"KLMNOPQRST")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.retrbinary("RETR save.bin", lambda _: None, rest=21)

            # Resumed STOR truncates at offset before appending new bytes.
            with client._open_passive(ftp, HOST) as data:
                client._verify_reply(ftp.sendcmd("REST 6"), 350)
                client._verify_reply(ftp.sendcmd("STOR save.bin"), 150)
                data.sendall(b"XYZ")
            client._verify_reply(ftp.voidresp(), 226)
            out = io.BytesIO()
            ftp.retrbinary("RETR save.bin", out.write)
            self.assertEqual(out.getvalue(), b"ABCDEFXYZ")

            # RNFR/RNTO file rename, overwrite existing file, stale RNFR clearing, and 503.
            with self.assertRaisesRegex(ftplib.error_perm, "503"):
                ftp.sendcmd("RNTO orphan.bin")
            ftp.sendcmd("RNFR save.bin")
            ftp.voidcmd("NOOP")
            with self.assertRaisesRegex(ftplib.error_perm, "503"):
                ftp.sendcmd("RNTO moved.bin")
            ftp.rename("save.bin", "moved.bin")
            ftp.storbinary("STOR other.bin", io.BytesIO(b"other"))
            ftp.rename("other.bin", "moved.bin")
            out = io.BytesIO()
            ftp.retrbinary("RETR moved.bin", out.write)
            self.assertEqual(out.getvalue(), b"other")

            # Directory rename updates cwd; moving dir into itself / type mismatch rejected.
            ftp.rename("/games/nested", "/games/renamed")
            self.assertEqual(ftp.pwd(), "/games/renamed")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rename("/games", "/games/renamed/inside")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rename("/games/renamed", "/games/renamed/moved.bin")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rename("/games/renamed/moved.bin", "/games/renamed")

            # RMD of active cwd resets cwd to parent.
            ftp.delete("moved.bin")
            ftp.rmd("/games/renamed")
            self.assertEqual(ftp.pwd(), "/games")
            ftp.cwd("..")
            self.assertEqual(ftp.pwd(), "/")
            ftp.rmd("/games")

    def test_list_nlst_flags_paths_and_spaces(self):
        with client.connect(HOST, CODE) as ftp:
            ftp.mkd("/my folder")
            ftp.storbinary("STOR /my folder/a file.txt", io.BytesIO(b"hello"))
            for cmd in ("LIST -a /my folder", "LIST -la /my folder", "LIST /my folder"):
                lines = []
                ftp.retrlines(cmd, lines.append)
                self.assertEqual(len(lines), 1)
                self.assertTrue(lines[0].startswith("-rw-r--r--"))
                self.assertTrue(lines[0].endswith(" a file.txt"))
            root_lines = []
            ftp.retrlines("LIST -l /", root_lines.append)
            dir_lines = [line for line in root_lines if line.endswith(" my folder")]
            self.assertEqual(len(dir_lines), 1)
            self.assertTrue(dir_lines[0].startswith("d"))
            single = []
            ftp.retrlines("LIST /my folder/a file.txt", single.append)
            self.assertEqual(len(single), 1)
            self.assertTrue(single[0].startswith("-rw-r--r-- 1 link link 5 "))
            self.assertTrue(single[0].endswith(" a file.txt"))
            self.assertEqual(ftp.nlst("-a", "/my folder"), ["a file.txt"])
            self.assertEqual(ftp.nlst("/my folder/a file.txt"), ["a file.txt"])

    def test_epsv_feat_opts_and_lowercase_verbs(self):
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd("pwd"), '257 "/" is current directory')
            self.assertEqual(ftp.sendcmd("opts utf8 on"), "200 UTF8 set to on")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd("OPTS BOGUS ON")
            self.assertEqual(ftp.sendcmd("MODE S"), "200 OK")
            with self.assertRaisesRegex(ftplib.error_perm, "504"):
                ftp.sendcmd("MODE B")
            self.assertEqual(ftp.sendcmd("STRU F"), "200 OK")
            with self.assertRaisesRegex(ftplib.error_perm, "504"):
                ftp.sendcmd("STRU R")
            with self.assertRaisesRegex(ftplib.error_perm, "522"):
                ftp.sendcmd("EPSV 2")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd("EPSV bogus")
            for cmd in ("EPSV", "EPSV 1"):
                reply = ftp.sendcmd(cmd)
                self.assertTrue(reply.startswith("229 Entering Extended Passive Mode (|||"))
                port = int(reply.split("|||")[1].split("|")[0])
                with socket.create_connection((HOST, port), timeout=3) as data:
                    client._verify_reply(ftp.sendcmd("NLST /"), 150)
                    payload = b""
                    while chunk := data.recv(4096):
                        payload += chunk
                client._verify_reply(ftp.voidresp(), 226)
                self.assertIn(b"3ds\r\n", payload)
            self.assertEqual(ftp.sendcmd("site free"), "200 16777216")

        # Verify RFC 2389 multi-line FEAT reply directly over raw socket.
        with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
            sock.recv(256)
            sock.sendall(b"USER link\r\n")
            sock.recv(256)
            sock.sendall(f"PASS {CODE}\r\n".encode())
            sock.recv(256)
            sock.sendall(b"FEAT\r\n")
            feat = b""
            while b"211 End\r\n" not in feat:
                chunk = sock.recv(512)
                if not chunk:
                    break
                feat += chunk
            self.assertTrue(feat.startswith(b"211-Features:\r\n"))
            for token in (b"EPSV\r\n", b"PASV\r\n", b"REST STREAM\r\n", b"SIZE\r\n", b"UTF8\r\n"):
                self.assertIn(token, feat)
            self.assertTrue(feat.endswith(b"211 End\r\n"))

    def test_large_rest_and_putz_limits(self):
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd("REST 200000000"), "350 Offset set")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd("REST 2147483648")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE PUTZ {self.hash} {128 * 1024 * 1024 + 1}")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd(f"SITE PUTZ {self.hash} {16 * 1024 * 1024 + 1} dill")
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 0")
            with self.assertRaisesRegex(ftplib.error_perm, "501"):
                ftp.sendcmd("REST 1")

    def test_invalid_rest_resets_offset(self):
        for bad_rest in ("REST 2147483648", "REST abc"):
            with self.subTest(bad_rest=bad_rest):
                with client.connect(HOST, CODE) as ftp:
                    ftp.storbinary("STOR /rest_reset.bin", io.BytesIO(b"0123456789"))
                    self.assertEqual(ftp.sendcmd("REST 6"), "350 Offset set")
                    with self.assertRaisesRegex(ftplib.error_perm, "501"):
                        ftp.sendcmd(bad_rest)
                    ftp.storbinary("STOR /rest_reset.bin", io.BytesIO(b"NEW"))
                    out = io.BytesIO()
                    ftp.retrbinary("RETR /rest_reset.bin", out.write)
                    self.assertEqual(out.getvalue(), b"NEW")
                    ftp.delete("/rest_reset.bin")

    def test_path_validation_and_traversal_rejected(self):
        with client.connect(HOST, CODE) as ftp:
            bad_paths = (
                "../outside",
                "/../../etc/passwd",
                "sdmc:escape",
                "romfs:/boot.firm",
                "a\\b",
                "a\x01b",
                "a*b",
                "a?b",
                'a"b',
                "a<b",
                "a>b",
                "a|b",
                "pair.key.",
                "pair.key ",
            )
            for bad in bad_paths:
                with self.subTest(path=bad):
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.storbinary("STOR " + bad, io.BytesIO(b"x"))
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.sendcmd("SIZE " + bad)
            ftp.cwd("/3ds")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.retrbinary("RETR ../../outside", lambda _: None)

    def test_pair_key_and_protected_dirs_enforced(self):
        key_file = self.sd / "3ds/dartbrew-link/pair.key"
        key_file.write_bytes(b"s" * 32)
        with client.connect(HOST, CODE) as ftp:
            self.assertNotIn("pair.key", ftp.nlst("/3ds/dartbrew-link"))
            lines = []
            ftp.retrlines("LIST /3ds/dartbrew-link", lines.append)
            self.assertFalse(any("pair.key" in line.lower() for line in lines))

            forbidden = (
                "/3ds/dartbrew-link/pair.key",
                "/3DS/DartBrew-Link/PAIR.KEY",
                "/3ds/dartbrew-link/pair.key.",
                "/3ds/dartbrew-link/pair.key ",
                "/3ds/DARTBR~1/pair.key",
                "/3ds/dartbrew-link/PAIR~1.KEY",
            )
            for path in forbidden:
                with self.subTest(forbidden=path):
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.retrbinary("RETR " + path, lambda _: None)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.storbinary("STOR " + path, io.BytesIO(b"pwn"))
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.delete(path)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.sendcmd("SIZE " + path)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.sendcmd("RNFR " + path)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.retrlines("LIST " + path, lambda _: None)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.nlst(path)

            ftp.storbinary("STOR /decoy", io.BytesIO(b"x"))
            for path in ("/3ds/dartbrew-link/pair.key", "/3DS/DartBrew-Link/PAIR.KEY"):
                ftp.sendcmd("RNFR /decoy")
                with self.assertRaisesRegex(ftplib.error_perm, "550"):
                    ftp.sendcmd("RNTO " + path)
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd("RNFR /3ds/DARTBR~1")

            protected_dirs = (
                "/",
                "/3ds",
                "/3DS",
                "/3ds/dartbrew-link",
                "/3ds/DartBrew-Link",
                "/3ds/dartbrew-link/files",
                "/3ds/dartbrew-link/FILES",
            )
            for d in protected_dirs:
                with self.subTest(protected=d):
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.rmd(d)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.sendcmd("RNFR " + d)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.delete(d)
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.storbinary("STOR " + d, io.BytesIO(b"x"))
                    ftp.sendcmd("RNFR /decoy")
                    with self.assertRaisesRegex(ftplib.error_perm, "550"):
                        ftp.sendcmd("RNTO " + d)
            self.assertEqual(key_file.read_bytes(), b"s" * 32)

    def test_host_symlinks_blocked(self):
        if not hasattr(os, "symlink"):
            self.skipTest("symlinks unavailable")
        secret = self.folder / "outside_secret.txt"
        secret.write_bytes(b"top-secret")
        file_link = self.sd / "leak.txt"
        dir_link = self.sd / "escape_dir"
        try:
            os.symlink(secret, file_link)
            os.symlink(self.folder, dir_link)
        except OSError:
            self.skipTest("symlinks unavailable")
        with client.connect(HOST, CODE) as ftp:
            names = ftp.nlst("/")
            self.assertNotIn("leak.txt", names)
            self.assertNotIn("escape_dir", names)
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.retrbinary("RETR /leak.txt", lambda _: None)
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.storbinary("STOR /leak.txt", io.BytesIO(b"x"))
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.delete("/leak.txt")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd("SIZE /leak.txt")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd("RNFR /leak.txt")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.cwd("/escape_dir")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rmd("/escape_dir")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.retrbinary("RETR /escape_dir/outside_secret.txt", lambda _: None)
            ftp.storbinary("STOR /ok.txt", io.BytesIO(b"ok"))
            ftp.sendcmd("RNFR /ok.txt")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd("RNTO /leak.txt")
        self.assertEqual(secret.read_bytes(), b"top-secret")

    def test_inbox_pinned_across_cwd_and_cache_invalidation(self):
        tampered = self.app[:-1] + bytes([self.app[-1] ^ 1])
        with client.connect(HOST, CODE) as ftp:
            ftp.mkd("/subdir")
            ftp.cwd("/subdir")
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            self.assertEqual((self.inbox / f"{self.hash}.3dsx").read_bytes(), self.app)
            self.assertFalse((self.sd / "subdir" / f"{self.hash}.3dsx").exists())

            # Full-SD STOR overwriting inbox target invalidates verifiedDigest.
            ftp.storbinary(f"STOR /3ds/dartbrew-link/files/{self.hash}.3dsx", io.BytesIO(tampered))
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")

            # Full-SD RNFR/RNTO into inbox target invalidates verifiedDigest.
            (self.inbox / f"{self.hash}.3dsx").write_bytes(self.app)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            ftp.storbinary("STOR /tampered.3dsx", io.BytesIO(tampered))
            ftp.rename("/tampered.3dsx", f"/3ds/dartbrew-link/files/{self.hash}.3dsx")
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")

            # SITE RUN still resolves inbox regardless of cwd.
            (self.inbox / f"{self.hash}.3dsx").write_bytes(self.app)
            (self.folder / ".approve").touch()
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}"), "200 ready")
            self.assertEqual(ftp.sendcmd(f"SITE RUN {self.hash}"), "200 Launch scheduled")
        self.assertEqual(self.server.wait(timeout=3), 0)

    def test_client_list_default_and_control_char_rejection(self):
        with tempfile.TemporaryDirectory() as folder:
            key_dir = Path(folder) / ".dartbrew-link"
            key_dir.mkdir(mode=0o700)
            key = key_dir / f"{HOST}.key"
            key.write_bytes(b"k" * 32)
            os.chmod(key, 0o600)
            fake_ftp = mock.MagicMock()
            fake_ftp.__enter__.return_value = fake_ftp
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch.object(client, "_download") as download_mock, \
                 mock.patch("sys.argv", ["client.py", HOST, "list"]):
                client.main()
            self.assertEqual(download_mock.call_args.args[2], "LIST /")
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch.object(client, "_download") as download_mock, \
                 mock.patch("sys.argv", ["client.py", HOST, "list", "/3ds/dartbrew-link/files"]):
                client.main()
            self.assertEqual(download_mock.call_args.args[2], "LIST /3ds/dartbrew-link/files")
            with mock.patch.object(client, "_default_keys_dir", return_value=key_dir), \
                 mock.patch.object(client, "connect", return_value=fake_ftp), \
                 mock.patch("sys.argv", ["client.py", HOST, "list", "/bad\r\nQUIT"]):
                with self.assertRaisesRegex(ValueError, "control characters"):
                    client.main()

    def test_retr_runtime_log_reads_sd_root(self):
        (self.sd / "ctr-runtime.log").write_bytes(b"log-line\n")
        with client.connect(HOST, CODE) as ftp:
            out = io.BytesIO()
            ftp.retrbinary("RETR ctr-runtime.log", out.write)
            self.assertEqual(out.getvalue(), b"log-line\n")

    def test_rnto_cannot_bypass_commit_verification(self):
        tampered_app = self.app[:-1] + bytes([self.app[-1] ^ 1])
        valid_dill = b"\x90\xab\xcd\xef" + (b"dart-kernel" * 64)
        valid_dill_hash = hashlib.sha256(valid_dill).hexdigest()
        tampered_dill = b"\x90\xab\xcd\xef" + (b"evil-kernel" * 64)
        self.assertEqual(len(valid_dill), len(tampered_dill))
        with client.connect(HOST, CODE) as ftp:
            for kind, payload, digest, tampered, partial_name in (
                ("3dsx", self.app, self.hash, tampered_app, f"{self.hash}.part"),
                ("dill", valid_dill, valid_dill_hash, tampered_dill, f"{valid_dill_hash}.dill.part"),
            ):
                with self.subTest(kind=kind):
                    ftp.storbinary(f"STOR /evil.{kind}", io.BytesIO(tampered))
                    suffix = "" if kind == "3dsx" else f" {kind}"
                    self.assertEqual(ftp.sendcmd(f"SITE PUTZ {digest} {len(payload)}{suffix}"), "200 0")
                    with client._open_passive(ftp, HOST) as data:
                        client._verify_reply(ftp.sendcmd(f"STOR {partial_name}"), 150)
                        data.sendall(zlib.compress(payload, level=1))
                    client._verify_reply(ftp.voidresp(), 226)
                    # RNTO swaps the staged partial and must invalidate upload state.
                    ftp.rename(f"/evil.{kind}", f"/3ds/dartbrew-link/files/{partial_name}")
                    with self.assertRaisesRegex(ftplib.error_perm, "Incomplete"):
                        ftp.sendcmd("SITE COMMIT")
                    # Re-opening with SITE PUT must re-hash from disk and reject the tampered file.
                    self.assertEqual(
                        ftp.sendcmd(f"SITE PUT {digest} {len(payload)}{suffix}"),
                        f"200 {len(payload)}",
                    )
                    with self.assertRaisesRegex(ftplib.error_perm, "Invalid header or digest"):
                        ftp.sendcmd("SITE COMMIT")
                    self.assertFalse((self.inbox / partial_name).exists())

    def test_upload_rest_exceeding_size_rejected(self):
        oversized = b"X" * 200
        (self.inbox / f"{self.hash}.part").write_bytes(oversized)
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "Partial too large"):
                ftp.sendcmd(f"SITE PUT {self.hash} 100")
        (self.inbox / f"{self.hash}.part").unlink()
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(ftp.sendcmd(f"SITE PUT {self.hash} 100"), "200 0")
            # Swap in an oversized partial directly on disk and attempt REST 200.
            (self.inbox / f"{self.hash}.part").write_bytes(oversized)
            with client._open_passive(ftp, HOST):
                client._verify_reply(ftp.sendcmd("REST 200"), 350)
                with self.assertRaisesRegex(ftplib.error_perm, "Invalid upload target"):
                    ftp.sendcmd(f"STOR {self.hash}.part")

    def test_site_inbox_rejects_host_symlinks(self):
        if not hasattr(os, "symlink"):
            self.skipTest("symlinks unavailable")
        outside_part = self.folder / "outside_part.bin"
        outside_part.write_bytes(b"original")
        outside_app = self.folder / "outside_app.3dsx"
        outside_app.write_bytes(self.app)
        part_link = self.inbox / f"{self.hash}.part"
        app_link = self.inbox / f"{self.hash}.3dsx"
        try:
            os.symlink(outside_part, part_link)
            os.symlink(outside_app, app_link)
        except OSError:
            self.skipTest("symlinks unavailable")
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd(f"SITE PUT {self.hash} {len(self.app)}")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd(f"SITE PUTZ {self.hash} {len(self.app)}")
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
        self.assertEqual(outside_part.read_bytes(), b"original")
        app_link.unlink()
        other_hash = hashlib.sha256(b"3DSX" + b"\x00" * 28).hexdigest()
        other_link = self.inbox / f"{other_hash}.part"
        os.symlink(outside_part, other_link)
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd(f"SITE PUT {other_hash} 32")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.sendcmd(f"SITE PUTZ {other_hash} 32")
        self.assertEqual(outside_part.read_bytes(), b"original")

    def test_stor_missing_parent_invalid_offset_and_temp_safety(self):
        with client.connect(HOST, CODE) as ftp:
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.storbinary("STOR /missing_dir/file.txt", io.BytesIO(b"nope"))
            with client._open_passive(ftp, HOST):
                client._verify_reply(ftp.sendcmd("REST 5"), 350)
                with self.assertRaisesRegex(ftplib.error_perm, "Invalid offset"):
                    ftp.sendcmd("STOR /does_not_exist.txt")
            ftp.storbinary("STOR /orig.txt", io.BytesIO(b"keep-me"))
            with client._open_passive(ftp, HOST):
                client._verify_reply(ftp.sendcmd("REST 99"), 350)
                with self.assertRaisesRegex(ftplib.error_perm, "Invalid offset"):
                    ftp.sendcmd("STOR /orig.txt")
            # Oversized overwrite exceeding free-space reserve leaves original intact and no temp file.
            with client._open_passive(ftp, HOST) as data:
                client._verify_reply(ftp.sendcmd("STOR /orig.txt"), 150)
                chunk = b"Z" * 65536
                try:
                    for _ in range(241):
                        data.sendall(chunk)
                except OSError:
                    pass
            with self.assertRaisesRegex(ftplib.error_temp, "426"):
                ftp.voidresp()
            self.assertEqual((self.sd / "orig.txt").read_bytes(), b"keep-me")
            self.assertEqual(list(self.sd.glob(".dartbrew-tmp.*")), [])
            # Uploading a file named .dartbrew-tmp.1 must not collide with staging temp file.
            ftp.storbinary("STOR /.dartbrew-tmp.1", io.BytesIO(b"literal-name"))
            out = io.BytesIO()
            ftp.retrbinary("RETR /.dartbrew-tmp.1", out.write)
            self.assertEqual(out.getvalue(), b"literal-name")

    def test_cdup_rmd_nonempty_and_case_sensitive_rnto(self):
        with client.connect(HOST, CODE) as ftp:
            ftp.mkd("/parent")
            ftp.mkd("/parent/child")
            ftp.cwd("/parent/child")
            ftp.voidcmd("CDUP")
            self.assertEqual(ftp.pwd(), "/parent")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rmd("/parent")
            if os.name == "posix":
                ftp.mkd("/case_dir")
                ftp.storbinary("STOR /case_dir/keep.txt", io.BytesIO(b"ok"))
                ftp.mkd("/CASE_DIR")
                with self.assertRaisesRegex(ftplib.error_perm, "550"):
                    ftp.rename("/case_dir", "/CASE_DIR")
                self.assertEqual((self.sd / "case_dir/keep.txt").read_bytes(), b"ok")
                self.assertTrue((self.sd / "CASE_DIR").is_dir())

    def test_split_jit_preserves_verified_digest_and_dill_resume(self):
        dill = b"\x90\xab\xcd\xef" + (b"jit-kernel" * 32)
        dill_hash = hashlib.sha256(dill).hexdigest()
        (self.folder / ".approve").touch()
        with client.connect(HOST, CODE) as ftp:
            # Reject PUTZ exceeding free space and dill < 4 bytes.
            with self.assertRaisesRegex(ftplib.error_temp, "452"):
                ftp.sendcmd(f"SITE PUTZ {self.hash} 16777216")
            for tiny_sz in (0, 1, 3):
                with self.assertRaisesRegex(ftplib.error_perm, "501"):
                    ftp.sendcmd(f"SITE PUT {dill_hash} {tiny_sz} dill")
            # Upload .3dsx, then stage .dill in same session -> verifiedDigest stays valid.
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            client.upload(ftp, HOST, io.BytesIO(dill), dill_hash, len(dill), kind="dill")
            self.assertEqual(ftp.sendcmd(f"SITE RUN {self.hash}"), "200 Launch scheduled")
        self.assertEqual(self.server.wait(timeout=3), 0)
        self.server.stdout.close()
        (self.folder / ".launch").unlink()
        self.assertEqual(self._start_server(), "Listening")

        # Uncompressed .dill resume via .dill.part.
        dill2 = b"\x90\xab\xcd\xef" + (b"resumed-kernel" * 40)
        dill2_hash = hashlib.sha256(dill2).hexdigest()
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(
                ftp.sendcmd(f"SITE PUT {dill2_hash} {len(dill2)} dill"),
                "200 0",
            )
            with self.assertRaises(ftplib.error_temp):
                ftp.storbinary(f"STOR {dill2_hash}.dill.part", io.BytesIO(dill2[:40]))
        with client.connect(HOST, CODE) as ftp:
            self.assertEqual(
                ftp.sendcmd(f"SITE PUT {dill2_hash} {len(dill2)} dill"),
                "200 40",
            )
            client.upload(ftp, HOST, io.BytesIO(dill2), dill2_hash, len(dill2),
                          kind="dill", compress=False)
            self.assertEqual((self.inbox / f"{dill2_hash}.dill").read_bytes(), dill2)

    def test_pre_auth_wrong_user_bad_nonce_and_invalid_control_lines(self):
        # Pre-auth commands rejected with 530.
        for cmd in ("PWD", "NOOP", "LIST /", "SITE FREE"):
            with self.subTest(cmd=cmd):
                with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
                    self.assertTrue(sock.recv(256).startswith(b"220 "))
                    sock.sendall(f"{cmd}\r\n".encode())
                    self.assertTrue(sock.recv(256).startswith(b"530 "))

        # Wrong USER root + valid PASS rejected with 530.
        with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
            sock.recv(256)
            sock.sendall(b"USER root\r\n")
            self.assertTrue(sock.recv(256).startswith(b"331 "))
            sock.sendall(f"PASS {CODE}\r\n".encode())
            self.assertTrue(sock.recv(256).startswith(b"530 "))

        # Invalid USER auto nonce rejected with 530.
        with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
            sock.recv(256)
            sock.sendall(b"USER auto not-a-nonce\r\n")
            self.assertTrue(sock.recv(256).startswith(b"530 "))

        # NUL byte and >= 2200-byte control lines rejected with 500 Invalid line.
        for payload in (b"NOOP\x00evil\r\n", b"A" * 2201 + b"\r\n"):
            with self.subTest(len=len(payload)):
                with socket.create_connection((HOST, client.PORT), timeout=3) as sock:
                    sock.recv(256)
                    sock.sendall(payload)
                    self.assertIn(b"500 Invalid line", sock.recv(256))

    def test_unpaired_run_keeps_peer_literal_and_rejects_bad_hex_args(self):
        (self.folder / ".approve").touch()
        with client.connect(HOST, CODE) as ftp:
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            for bad_hex in ("61", "zz00", "6162"):  # odd, non-hex, non-NUL-terminated
                with self.subTest(bad_hex=bad_hex):
                    with self.assertRaisesRegex(ftplib.error_perm, "501"):
                        ftp.sendcmd(f"SITE RUN {self.hash} {bad_hex}")
            peer_hex = (client.LINK_HOST_PEER_ARG.encode() + b"\x00").hex()
            self.assertEqual(
                ftp.sendcmd(f"SITE RUN {self.hash} {peer_hex}"),
                "200 Launch scheduled",
            )
        self.assertEqual(self.server.wait(timeout=3), 0)
        block = (self.folder / ".launch").read_bytes()
        self.assertEqual(block[4:].split(b"\0")[1], client.LINK_HOST_PEER_ARG.encode())

    def test_chunked_zlib_stream_and_delayed_trailing_bytes(self):
        import time

        # Minimal valid 3DSX: 32-byte header + 3*8 reloc counts + 4-byte code.
        header = struct.pack("<4sHHIIIIII", b"3DSX", 32, 8, 0, 0, 4, 0, 0, 0)
        mini = header + (b"\x00" * 24) + b"\x1e\xff\x2f\xe1"
        mini_hash = hashlib.sha256(mini).hexdigest()
        wire = zlib.compress(mini, level=6)

        with client.connect(HOST, CODE) as ftp:
            # 1-byte chunks across zlib header, payload, and Adler-32 trailer.
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {mini_hash} {len(mini)}"), "200 0")
            with client._open_passive(ftp, HOST) as data:
                data.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                client._verify_reply(ftp.sendcmd(f"STOR {mini_hash}.part"), 150)
                for byte in wire:
                    data.sendall(bytes([byte]))
            client._verify_reply(ftp.voidresp(), 226)
            self.assertEqual(ftp.sendcmd("SITE COMMIT"), "200 ready")
            self.assertEqual((self.inbox / f"{mini_hash}.3dsx").read_bytes(), mini)

            # Trailing bytes sent in a separate recv() after Z_STREAM_END must fail with 426.
            mini2 = header + (b"\x00" * 24) + b"\x00\x00\xa0\xe1"
            mini2_hash = hashlib.sha256(mini2).hexdigest()
            wire2 = zlib.compress(mini2, level=6)
            self.assertEqual(ftp.sendcmd(f"SITE PUTZ {mini2_hash} {len(mini2)}"), "200 0")
            with client._open_passive(ftp, HOST) as data:
                data.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                client._verify_reply(ftp.sendcmd(f"STOR {mini2_hash}.part"), 150)
                data.sendall(wire2)
                time.sleep(0.05)
                data.sendall(b"\x00")
            with self.assertRaisesRegex(ftplib.error_temp, "426"):
                ftp.voidresp()
            self.assertFalse((self.inbox / f"{mini2_hash}.part").exists())
            self.assertFalse((self.inbox / f"{mini2_hash}.3dsx").exists())

    def test_list_flags_relative_protected_rename_ancestor_self_and_rmd_invalidates(self):
        key_file = self.sd / "3ds/dartbrew-link/pair.key"
        key_file.write_bytes(b"s" * 32)
        tampered = self.app[:-1] + bytes([self.app[-1] ^ 1])
        with client.connect(HOST, CODE) as ftp:
            # LIST -la with omitted path uses cwd; LIST -- -dashname works.
            ftp.mkd("/work")
            ftp.cwd("/work")
            ftp.storbinary("STOR -dashname", io.BytesIO(b"hi"))
            lines = []
            ftp.retrlines("LIST -la", lines.append)
            self.assertTrue(any(line.endswith(" -dashname") for line in lines))
            dash_lines = []
            ftp.retrlines("LIST -- -dashname", dash_lines.append)
            self.assertEqual(len(dash_lines), 1)
            self.assertTrue(dash_lines[0].endswith(" -dashname"))

            # Relative pair.key and protected-dir access while cwd is /3ds/dartbrew-link.
            ftp.cwd("/3ds/dartbrew-link")
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.retrbinary("RETR pair.key", lambda _: None)
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.storbinary("STOR pair.key", io.BytesIO(b"x"))
            with self.assertRaisesRegex(ftplib.error_perm, "550"):
                ftp.rmd("files")

            # Rename ancestor of cwd updates cwd; self-rename succeeds cleanly.
            ftp.mkd("/anc")
            ftp.mkd("/anc/sub")
            ftp.cwd("/anc/sub")
            ftp.storbinary("STOR item.txt", io.BytesIO(b"keep"))
            ftp.rename("item.txt", "item.txt")
            out = io.BytesIO()
            ftp.retrbinary("RETR item.txt", out.write)
            self.assertEqual(out.getvalue(), b"keep")
            ftp.rename("/anc", "/anc_moved")
            self.assertEqual(ftp.pwd(), "/anc_moved/sub")

            # RMD invalidates verifiedDigest even when tampered replacement keeps exact mtime.
            ftp.mkd("/scratch_dir")
            client.upload(ftp, HOST, io.BytesIO(self.app), self.hash, len(self.app))
            app_path = self.inbox / f"{self.hash}.3dsx"
            orig_stat = app_path.stat()
            ftp.rmd("/scratch_dir")
            app_path.write_bytes(tampered)
            os.utime(app_path, (orig_stat.st_atime, orig_stat.st_mtime))
            with self.assertRaisesRegex(ftplib.error_perm, "Unverified"):
                ftp.sendcmd(f"SITE RUN {self.hash}")
