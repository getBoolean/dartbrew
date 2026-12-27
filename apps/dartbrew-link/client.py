"""Transfer a homebrew application to dartbrew-link over passive FTP."""

import argparse
import codecs
from contextlib import closing
import errno
import ftplib
import getpass
import hashlib
import hmac
import ipaddress
import os
import re
import secrets
import socket
import stat
from pathlib import Path
import sys
import time
import zlib

PORT = 17501
PASSIVE_PORT_COUNT = 16
RETURN_TIMEOUT_SECONDS = 60
MAX_LIST_BYTES = 1024 * 1024
MAX_LOG_BYTES = 128 * 1024 * 1024
MAX_LINE_BYTES = 4096
CHUNK_BYTES = 65536
LINK_HOST_PEER_ARG = "--dartbrew-link=peer"
ROSALINA_ARG_BYTES = 1024
_MAX_IPV4_PEER_ARG = "--dartbrew-link=255.255.255.255"
_MAX_INBOX_PATH = "sdmc:/3ds/dartbrew-link/files/" + ("0" * 64) + ".3dsx"
_PASV_PORT_RE = re.compile(r",(\d{1,3}),(\d{1,3})\)$")
_NONCE_RE = re.compile(r"^[0-9a-f]{32}$")
_TAG_RE = re.compile(r"^[0-9a-f]{64}$")
_REPARSE_POINT = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)
_HARDLINK_UNSUPPORTED = {
    code
    for code in (
        getattr(errno, name, None)
        for name in ("EPERM", "ENOTSUP", "EOPNOTSUPP", "EINVAL", "EXDEV")
    )
    if code is not None
}


def sign(key, nonce, message):
    return hmac.digest(key, f"{nonce} {message}".encode(), "sha256").hex()


def _sanitize(text):
    return "".join(ch if 0x20 <= ord(ch) <= 0x7E else "?" for ch in text)


def _sanitize_list_bytes(chunk):
    return bytes(b if b in (0x0A, 0x0D) or 0x20 <= b <= 0x7E else 0x3F for b in chunk)


def _sanitize_tty_text(text):
    return "".join(
        ch
        if ch in ("\r", "\n", "\t")
        or (0x20 <= ord(ch) != 0x7F and not (0x80 <= ord(ch) <= 0x9F))
        else "?"
        for ch in text
    )


def _is_link_or_reparse(info):
    return stat.S_ISLNK(info.st_mode) or bool(
        getattr(info, "st_file_attributes", 0) & _REPARSE_POINT
    )


def _path_is_link(path):
    try:
        return _is_link_or_reparse(os.lstat(path))
    except OSError:
        return False


def _default_keys_dir():
    variable = "USERPROFILE" if os.name == "nt" else "HOME"
    home = os.environ.get(variable)
    if not home and os.name == "nt":
        home = os.environ.get("HOME")
    if not home or not Path(home).is_absolute() or ".." in Path(home).parts:
        raise ValueError(
            f"Could not resolve pairing key directory: {variable} must be an absolute path."
        )
    return Path(home) / ".dartbrew-link"


def _check_no_symlinks(path, *, is_dir=False):
    current = Path(path.anchor) if path.is_absolute() else Path(".")
    parts = path.parts[1:] if path.is_absolute() else path.parts
    if ".." in parts:
        raise ValueError(f"Refusing parent traversal ('..') in path: {path}")
    for index, part in enumerate(parts):
        current = current / part
        info = os.lstat(current)
        if _is_link_or_reparse(info):
            raise ValueError(f"Refusing symbolic link or reparse point: {current}")
        if index < len(parts) - 1 or is_dir:
            if not stat.S_ISDIR(info.st_mode):
                raise ValueError(f"Expected directory: {current}")
        elif not stat.S_ISREG(info.st_mode):
            raise ValueError(f"Expected regular file: {current}")


def _read_key(path, *, check_mode=True):
    info = os.lstat(path)
    if _is_link_or_reparse(info) or not stat.S_ISREG(info.st_mode):
        raise ValueError(f"Pairing key must be a regular file: {path}")
    if check_mode and os.name == "posix" and (info.st_mode & 0o077):
        raise ValueError(f"Pairing key permissions are too open: {path}")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    with os.fdopen(os.open(path, flags), "rb") as file:
        data = file.read(33)
    if len(data) != 32:
        raise ValueError("Invalid pairing key length (expected 32 bytes).")
    return data


def _write_key_exclusive(path, data):
    temp = path.with_name(f".{path.name}.{secrets.token_hex(8)}.tmp")
    flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    try:
        with os.fdopen(os.open(temp, flags, 0o600), "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        if _read_key(temp, check_mode=False) != data:
            raise OSError("Pairing key verification failed.")
        try:
            os.link(temp, path)
        except FileExistsError:
            raise ValueError(f"Pairing key already exists: {path}") from None
        except OSError as exc:
            if exc.errno not in _HARDLINK_UNSUPPORTED:
                raise
            if path.exists() or _path_is_link(path):
                raise ValueError(f"Pairing key already exists: {path}") from None
            os.replace(temp, path)
        else:
            temp.unlink(missing_ok=True)
    except Exception:
        try:
            temp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


class _LinkFTP(ftplib.FTP):
    def __init__(self, timeout=90):
        super().__init__(timeout=timeout)
        self._buf = bytearray()
        self.deadline = None

    def _remaining_timeout(self, deadline=None):
        active = self.deadline if deadline is None else deadline
        if active is None:
            return self.timeout
        left = active - time.monotonic()
        if left <= 0:
            raise TimeoutError("dartbrew-link timed out.")
        return left

    def putline(self, line):
        if self.sock is not None:
            self.sock.settimeout(self._remaining_timeout())
        return super().putline(line)

    def getline(self):
        line_deadline = (
            self.deadline if self.deadline is not None else time.monotonic() + self.timeout
        )
        while True:
            newline = self._buf.find(b"\n")
            if newline != -1:
                raw = bytes(self._buf[:newline])
                del self._buf[: newline + 1]
                break
            if len(self._buf) > MAX_LINE_BYTES:
                raise ValueError("Response line from dartbrew-link exceeded maximum length.")
            self.sock.settimeout(self._remaining_timeout(line_deadline))
            chunk = self.sock.recv(MAX_LINE_BYTES + 1 - len(self._buf))
            if not chunk:
                raise EOFError("dartbrew-link disconnected.")
            self._buf.extend(chunk)
        if b"\x00" in raw:
            raise ValueError("Invalid NUL byte from dartbrew-link.")
        if raw.endswith(b"\r"):
            raw = raw[:-1]
        if len(raw) > MAX_LINE_BYTES:
            raise ValueError("Response line from dartbrew-link exceeded maximum length.")
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValueError("Invalid UTF-8 from dartbrew-link.") from exc

    def getmultiline(self):
        line = self.getline()
        if len(line) < 4 or not line[:3].isdigit() or line[3] != " ":
            raise ValueError(
                f"Unsupported or malformed reply from dartbrew-link: {_sanitize(line)}"
            )
        return line

    def getresp(self):
        resp = self.getmultiline()
        self.lastresp = resp[:3]
        code = resp[:1]
        if code in ("1", "2", "3"):
            return resp
        safe = _sanitize(resp)
        if code == "4":
            raise ftplib.error_temp(safe)
        if code == "5":
            raise ftplib.error_perm(safe)
        raise ftplib.error_proto(safe)


def _verify_reply(reply, code):
    prefix = f"{code} "
    if not reply.startswith(prefix):
        raise ValueError(f"Unexpected reply from dartbrew-link: {_sanitize(reply)}")
    return reply[4:]


def _open_passive(ftp, host, timeout=90):
    body = _verify_reply(ftp.sendcmd("PASV"), 227)
    match = _PASV_PORT_RE.search(body)
    if not match:
        raise ValueError("Invalid passive address.")
    p1, p2 = int(match.group(1)), int(match.group(2))
    if p1 > 255 or p2 > 255:
        raise ValueError("Invalid passive port octets.")
    port = p1 * 256 + p2
    if not (PORT + 1 <= port <= PORT + PASSIVE_PORT_COUNT):
        raise ValueError("Unexpected passive port.")
    return socket.create_connection((host, port), timeout=timeout)


def _download(ftp, host, command, sink, *, max_bytes, timeout=90):
    deadline = time.monotonic() + timeout

    def remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("dartbrew-link timed out.")
        return left

    with _open_passive(ftp, host, timeout=remaining()) as data:
        _verify_reply(ftp.sendcmd(command), 150)
        total = 0
        while True:
            data.settimeout(remaining())
            chunk = data.recv(CHUNK_BYTES)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise ValueError(f"Download exceeded {max_bytes} bytes.")
            sink(chunk)
    _verify_reply(ftp.voidresp(), 226)


def connect(host, code, timeout=90, *, keep_deadline=False):
    ftp = _LinkFTP(timeout=timeout)
    ftp.deadline = time.monotonic() + timeout
    try:
        ftp.connect(host, PORT, timeout=ftp._remaining_timeout())
        if isinstance(code, bytes):
            if len(code) != 32:
                raise ValueError("Pairing unavailable. Check the console and key.")
            client_nonce = secrets.token_hex(16)
            body = _verify_reply(ftp.sendcmd(f"USER auto {client_nonce}"), 331)
            parts = body.split(" ")
            if len(parts) != 2 or not _NONCE_RE.match(parts[0]) or not _TAG_RE.match(parts[1]):
                raise ValueError("Pairing unavailable. Check the console and key.")
            server_nonce, server_tag = parts
            expected = sign(code, client_nonce, f"{server_nonce} SERVER")
            if not hmac.compare_digest(server_tag, expected):
                raise ValueError("Server authentication failed.")
            ftp.nonce = server_nonce
            ftp.voidcmd("PASS " + sign(code, ftp.nonce, "LOGIN"))
        else:
            ftp.login("link", code)
        if not keep_deadline:
            ftp.deadline = None
            ftp.sock.settimeout(timeout)
        return ftp
    except Exception:
        ftp.close()
        raise


def _check_last(ftp, key):
    body = _verify_reply(ftp.sendcmd("SITE LAST"), 200)
    parts = body.split(" ")
    if len(parts) == 1:
        tag, receipt = parts[0], ""
    elif len(parts) == 2:
        tag, receipt = parts
    else:
        raise ValueError("Invalid SITE LAST response.")
    if not _TAG_RE.match(tag):
        raise ValueError("Unauthenticated SITE LAST response.")
    expected = sign(key, ftp.nonce, f"LAST {receipt}")
    if not hmac.compare_digest(tag, expected):
        raise ValueError("SITE LAST authentication failed.")
    return receipt


def upload(ftp, host, file, digest, size, *, kind="3dsx", compress=True):
    if kind not in ("3dsx", "dill"):
        raise ValueError(f"Unsupported payload kind: {kind!r}")
    suffix = "" if kind == "3dsx" else f" {kind}"
    part_name = f"{digest}.part" if kind == "3dsx" else f"{digest}.{kind}.part"
    used_compress = False
    if compress:
        try:
            state = _verify_reply(ftp.sendcmd(f"SITE PUTZ {digest} {size}{suffix}"), 200)
            used_compress = True
        except ftplib.error_perm as exc:
            if not str(exc).startswith("502 "):
                raise
            state = _verify_reply(ftp.sendcmd(f"SITE PUT {digest} {size}{suffix}"), 200)
    else:
        state = _verify_reply(ftp.sendcmd(f"SITE PUT {digest} {size}{suffix}"), 200)
    if state == "ready":
        return
    offset = int(state)
    if not 0 <= offset <= size:
        raise ValueError("Invalid resume offset")
    if used_compress and offset != 0:
        raise ValueError("Invalid compressed resume offset")
    if offset < size:
        mode = " (zlib)" if used_compress else ""
        print(f"Uploading from byte {offset} of {size}{mode}", flush=True)
        with _open_passive(ftp, host, timeout=90) as data:
            if not used_compress:
                _verify_reply(ftp.sendcmd(f"REST {offset}"), 350)
            _verify_reply(ftp.sendcmd(f"STOR {part_name}"), 150)
            file.seek(offset)
            if used_compress:
                compressor = zlib.compressobj(level=1)
                pending = bytearray()
                while chunk := file.read(CHUNK_BYTES):
                    compressed_chunk = compressor.compress(chunk)
                    if compressed_chunk:
                        pending.extend(compressed_chunk)
                    if len(pending) >= CHUNK_BYTES:
                        data.sendall(pending)
                        pending.clear()
                tail = compressor.flush(zlib.Z_FINISH)
                if tail:
                    pending.extend(tail)
                if pending:
                    data.sendall(pending)
            else:
                while chunk := file.read(CHUNK_BYTES):
                    data.sendall(chunk)
        _verify_reply(ftp.voidresp(), 226)
    _verify_reply(ftp.sendcmd("SITE COMMIT"), 200)


def _prepare_launch_args(args, *, paired, return_to_link):
    """Copy, optionally append the peer marker, and validate Rosalina argv limits."""
    launch_args = list(args)
    if paired and return_to_link and (
        not launch_args or launch_args[-1] != LINK_HOST_PEER_ARG
    ):
        launch_args.append(LINK_HOST_PEER_ARG)
    used = 4 + len(_MAX_INBOX_PATH.encode("utf-8")) + 1
    for index, arg in enumerate(launch_args):
        if "\x00" in arg:
            raise ValueError("Launch arguments must not contain NUL bytes.")
        effective = (
            _MAX_IPV4_PEER_ARG
            if paired and index == len(launch_args) - 1 and arg == LINK_HOST_PEER_ARG
            else arg
        )
        used += len(effective.encode("utf-8")) + 1
    if used > ROSALINA_ARG_BYTES:
        raise ValueError(
            f"Launch arguments take {used} bytes in the Rosalina loader block; "
            f"the maximum is {ROSALINA_ARG_BYTES} bytes."
        )
    return launch_args


def deploy(host, code, path, args=None, *, return_to_link=True):
    launch_args = (
        None
        if args is None
        else _prepare_launch_args(
            args,
            paired=isinstance(code, bytes),
            return_to_link=return_to_link,
        )
    )
    with path.open("rb") as file:
        sha = hashlib.sha256()
        for chunk in iter(lambda: file.read(CHUNK_BYTES), b""):
            sha.update(chunk)
        size = file.tell()
        digest = sha.hexdigest()
        print(f"SHA-256 {digest}", flush=True)
        for attempt in range(3):
            uploaded = False
            try:
                with closing(connect(host, code)) as ftp:
                    upload(ftp, host, file, digest, size)
                    uploaded = True
                    # Never replay a launch after an ambiguous disconnect.
                    if launch_args is not None:
                        encoded = "".join((arg.encode() + b"\0").hex() for arg in launch_args)
                        payload = f"{digest} {encoded}".rstrip()
                        if isinstance(code, bytes):
                            payload = sign(code, ftp.nonce, "RUN " + payload) + " " + payload
                        else:
                            print("Check the digest on the console and press A to launch.", flush=True)
                        try:
                            print(_sanitize(ftp.sendcmd("SITE RUN " + payload)))
                        except (EOFError, OSError) as exc:
                            raise ConnectionError(
                                "Launch unconfirmed. Check the console before retrying."
                            ) from exc
                break
            except (EOFError, OSError, ftplib.error_temp) as exc:
                if uploaded or attempt == 2 or str(exc).startswith("452"):
                    raise
                print(f"Transfer interrupted ({_sanitize(str(exc))}). Reconnecting.", flush=True)
                time.sleep(1)


def wait_return(host, key, receipt, timeout=RETURN_TIMEOUT_SECONDS, *, interrupted=False):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        remaining = max(0.2, min(3.0, deadline - time.monotonic()))
        try:
            with closing(connect(host, key, timeout=remaining, keep_deadline=True)) as ftp:
                last = _check_last(ftp, key)
                if last == "interrupted:" + receipt:
                    if not interrupted:
                        raise ValueError("Application interrupted. dartbrew-link is ready.")
                    print("Interrupted probe returned without a completion receipt.")
                    return
                if last == receipt:
                    if interrupted:
                        raise ValueError("Interrupted probe reported normal completion.")
                    print("Probe returned and pairing verified.")
                    return
        except (OSError, EOFError, ftplib.error_temp):
            pass
        time.sleep(1)
    raise TimeoutError("No matching return receipt. Launch was not repeated.")


def probe(host, key, path, *, interrupt=False):
    receipt = secrets.token_hex(16)
    args = ["--interrupt", receipt] if interrupt else ["--auto", receipt, "two words"]
    try:
        deploy(host, key, path, args, return_to_link=False)
    except ConnectionError as exc:
        print(exc)
    wait_return(host, key, receipt, interrupted=interrupt)


def pair(key, root):
    """Provision a mounted SD card without replacing an existing pairing."""
    if ".." in key.parts or ".." in root.parts:
        raise ValueError("Refusing parent traversal ('..') in pairing path.")
    three_ds = root / "3ds"
    home = three_ds / "dartbrew-link"
    if not three_ds.exists() or not home.exists():
        raise ValueError("Install dartbrew-link on the SD card first.")
    _check_no_symlinks(three_ds, is_dir=True)
    _check_no_symlinks(home, is_dir=True)
    if not (home / "dartbrew-link.3dsx").is_file():
        raise ValueError("Install dartbrew-link on the SD card first.")
    card = home / "pair.key"
    if card.exists() or _path_is_link(card):
        raise ValueError("SD card already paired. Remove pair.key to revoke it first.")
    if not (key.parent.exists() or _path_is_link(key.parent)):
        ancestor = key.parent
        while not (ancestor.exists() or _path_is_link(ancestor)):
            if ancestor.parent == ancestor:
                break
            ancestor = ancestor.parent
        _check_no_symlinks(ancestor, is_dir=True)
        key.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    _check_no_symlinks(key.parent, is_dir=True)
    if os.name == "posix" and (os.lstat(key.parent).st_mode & 0o077):
        raise ValueError(f"Key directory permissions are too open: {key.parent}")
    if key.exists() or _path_is_link(key):
        data = _read_key(key, check_mode=True)
    else:
        data = secrets.token_bytes(32)
        _write_key_exclusive(key, data)
    _write_key_exclusive(card, data)
    print("Pairing verified. Eject the card and start dartbrew-link.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host")
    parser.add_argument("--manual", action="store_true", help="Prompt for the FTP code")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status")
    list_parser = commands.add_parser("list")
    list_parser.add_argument("path", nargs="?", default="/")
    commands.add_parser("log")
    commands.add_parser("probe").add_argument(
        "--interrupt", action="store_true", help="Test recovery before normal teardown"
    )
    commands.add_parser("pair").add_argument("sd_root", type=Path)
    commands.add_parser("push").add_argument("file", type=Path)
    run = commands.add_parser("run")
    run.add_argument(
        "--no-return",
        action="store_true",
        help="Do not ask the launched app to return to dartbrew-link on exit (place before FILE)",
    )
    run.add_argument("file", type=Path)
    run.add_argument("args", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    keys = _default_keys_dir()
    key = keys / (str(ipaddress.IPv4Address(options.host)) + ".key")
    if options.command == "pair":
        pair(key, options.sd_root)
        return
    if options.manual or not (key.exists() or _path_is_link(key)):
        if options.command == "probe" or (not options.manual and not sys.stdin.isatty()):
            parser.error("Pair this PC first or use --manual for interactive commands")
        code = getpass.getpass("Console code: ").strip()
    else:
        _check_no_symlinks(keys, is_dir=True)
        if os.name == "posix" and (os.lstat(keys).st_mode & 0o077):
            raise ValueError(f"Key directory permissions are too open: {keys}")
        code = _read_key(key, check_mode=True)
    if options.command == "probe":
        probe(options.host, code, Path(__file__).resolve().parents[2] /
              "out/dartbrew-link/return-probe.3dsx", interrupt=options.interrupt)
        return
    if options.command == "push":
        deploy(options.host, code, options.file)
        return
    if options.command == "run":
        args = options.args
        if args and args[0] == "--":
            args = args[1:]
        deploy(
            options.host,
            code,
            options.file,
            args,
            return_to_link=not options.no_return,
        )
        return
    with closing(connect(options.host, code)) as ftp:
        if options.command == "status":
            print(_sanitize(_verify_reply(ftp.sendcmd("SITE FREE"), 200)), "bytes free")
        elif options.command == "list":
            if any(ch in options.path for ch in ("\r", "\n", "\x00")):
                raise ValueError("List path must not contain control characters.")
            _download(
                ftp,
                options.host,
                f"LIST {options.path}",
                lambda chunk: sys.stdout.buffer.write(_sanitize_list_bytes(chunk)),
                max_bytes=MAX_LIST_BYTES,
            )
        elif sys.stdout.isatty():
            decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
            _download(
                ftp,
                options.host,
                "RETR ctr-runtime.log",
                lambda chunk: sys.stdout.write(
                    _sanitize_tty_text(decoder.decode(chunk, final=False))
                ),
                max_bytes=MAX_LOG_BYTES,
            )
            tail = decoder.decode(b"", final=True)
            if tail:
                sys.stdout.write(_sanitize_tty_text(tail))
        else:
            _download(
                ftp,
                options.host,
                "RETR ctr-runtime.log",
                sys.stdout.buffer.write,
                max_bytes=MAX_LOG_BYTES,
            )


if __name__ == "__main__":
    try:
        main()
    except (*ftplib.all_errors, ValueError) as error:
        message = _sanitize(str(error)) if str(error) else ""
        sys.exit(message or "Connection closed. Check the console before retrying.")
