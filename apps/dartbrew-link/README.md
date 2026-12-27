# dartbrew-link

An experimental native CTR app for transferring files and starting homebrew
from a PC. It uses passive FTP with custom SITE commands. Use the included
Python client for launch and resume. Stock 3dslink uses a different protocol.

## Unattended hardware check

1. In the repository's running Compose toolchain, run `make test-link` at
   the repository root. From Windows you can use
   `docker exec ctr-dart-toolchain make test-link`.
2. Use ftpd or an SD reader to copy `out/dartbrew-link/dartbrew-link.3dsx`
   to `/3ds/dartbrew-link/dartbrew-link.3dsx` on the SD card. Keep this
   exact path so the return probe can find the app.
3. With the SD card mounted, run
   `python apps/dartbrew-link/client.py HOST pair SD_ROOT`. Replace HOST with
   the console IPv4 address and SD_ROOT with the drive root. The command
   provisions `~/.dartbrew-link/HOST.key` and `/3ds/dartbrew-link/pair.key`.
   Keep both private. Remove the SD key and restart link to revoke access.
4. Start dartbrew-link under Rosalina. Check for "Paired launches are automatic".
   Run these commands from the repository root with Python 3.11 or newer.

   ```sh
   python apps/dartbrew-link/client.py HOST status
   python apps/dartbrew-link/client.py HOST probe --interrupt
   python apps/dartbrew-link/client.py HOST probe
   ```

The first probe deliberately exits early. It checks that the loader comes
back with `interrupted:<run_id>` and can accept another launch. The second
probe checks argument delivery, requests a return and passes a unique
receipt to the new link process. The client reconnects and checks `SITE LAST`
for that receipt. It never repeats an ambiguous launch. Use
`run [--no-return] FILE [args...]` to launch another app automatically. On
paired launches, `client.py` appends `--dartbrew-link=peer` by default (which
`dartbrew-link` expands to `--dartbrew-link=<peer_ip>`) so Dart apps built with
this launcher return to `dartbrew-link` on exit. Place `--no-return` before
`FILE` to opt out (for example, when launching a non-Dart homebrew app that
rejects extra `argv` entries). In `--manual` mode, launch arguments are passed
unchanged and shown on screen for approval, with no automatic return marker.

Paired sessions use `USER auto <client_nonce>` and mutual HMAC-SHA256 over
fresh nonces for login, `SITE LAST` return receipts, and launches. Launch
signatures cover the digest and encoded arguments. Any holder of the key can
launch code without a button press. Keep backups private and only run trusted
homebrew. For interactive use, run
`python apps/dartbrew-link/client.py HOST --manual run FILE`, enter the
displayed code, compare the digest and launch arguments, and press A to approve
or B to decline. START exits normally.

## Recovery

For paired runs, the Dart launcher sets a one-use return to dartbrew-link
before starting the VM. When launched with valid hardware `--ctr-run=` argv
identity, it arms an interruption marker and replaces it with the run ID
after normal teardown; the CLI requires a separate terminal result and a
matching return receipt, so an interrupted run cannot count as a pass. Any
other paired launch (including missing or invalid `--ctr-run=` arguments, or
a `ctr-runtime-run.cfg` fallback) arms a plain return to `dartbrew-link` with
no receipt—receipts are never armed from `ctr-runtime-run.cfg`. Older SDK
binaries built before this launcher change only auto-return when launched with
valid hardware `--ctr-run=` argv identity.

The app also retries network startup while Wi-Fi reconnects. It reopens
the listener after a network address change. Use X to reconnect immediately
and START to exit. Check the address on the console if DHCP changed it.

Rosalina starts one homebrew application at a time. Recovery depends on
the application exiting and the system loading the next target. A system
exception, a frozen app, a power cut or a failure before the return target
is set can still require a manual restart. Launch dartbrew-link again from
Homebrew and check the journal with `client.py HOST log` before rerunning
an interrupted command.

## Dart SDK

Use a CLI and native SDK built from this checkout. Earlier SDKs lack the return
path. Allow the console to reach the PC on TCP 17491 for live program output
and stdin. Select another listener with `--host-port` if needed.

```sh
dartbrew devices --link
dartbrew run --link -d HOST --mode aot test/programs/sockets.dart
dartbrew test --link -d HOST --mode jit
```

Without `-d`, the CLI checks the addresses in the pairing directory and selects
a single responding console. The CLI verifies the returned run ID. Omit
`--link` for Homebrew Launcher. A crash or forced exit can prevent return.

## Transfers

Use `push FILE` to upload without launching, `list [PATH]` to inspect SD
directories (defaults to `/`), or `log` to stream the SDK journal from
`sdmc:/ctr-runtime.log`. The client retries interrupted uploads twice. Rerun
the command after a longer outage. Launch requests are sent once. X restarts
networking and changes the code.

Use a trusted private LAN. FTP sends the code and data in clear text. One
client can connect at a time as `link` on TCP 17501, with passive data ports
17502–17517 (`PASV` and `EPSV`). In FileZilla or WinSCP, set maximum
simultaneous connections to `1` and disconnect your FTP client before using the
Python client.

The FTP root `/` maps to the full SD card (`sdmc:/`), supporting `CWD`, `CDUP`,
`PWD`, `MKD`, `RMD`, `RNFR`/`RNTO`, `DELE`, `SIZE`, `REST` (up to `INT32_MAX`),
`RETR`, overwrite-safe `STOR` (same-directory temp file + rename for fresh
writes; resume seek/truncate for `REST > 0`), `LIST`/`NLST` (including `-a`,
`-l`, directory/file paths, and spaces), `EPSV`, `FEAT`, and `OPTS UTF8 ON`.
Full-SD FTP grants full write access across the SD card (such as `/3ds/` and
`/luma/`), except for two safety boundaries enforced case-insensitively:

- `/3ds/dartbrew-link/pair.key` (and FAT32 short-name `~` aliases under `/3ds/`
  or `/3ds/dartbrew-link/`) is hidden from listings and denied on all FTP
  operations.
- `/`, `/3ds`, `/3ds/dartbrew-link`, and `/3ds/dartbrew-link/files` cannot be
  removed or renamed.

Path separators `\`, newlib device prefixes (`:`), control characters,
FAT32-invalid characters, trailing dots/spaces, and escaping `..` segments are
rejected. Host loopback tests also reject symlinks with `lstat` / `O_NOFOLLOW`.
`SITE PUT`/`PUTZ`/`COMMIT`/`RUN` and active-upload `STOR <sha256>.part` stay
pinned to `/3ds/dartbrew-link/files/` regardless of the current FTP working
directory.

The app reserves 1 MiB of free space and caps each `SITE PUT[Z]` upload at
128 MiB (16 MiB for staged `.dill` kernels). `SITE PUTZ <sha256> <bytes>
[3dsx|dill]` starts a fresh level-1 zlib-compressed upload (`200 0` or
`200 ready`), bounding compressed wire bytes slightly above `<bytes>` and
rejecting `REST != 0`, inflate errors, decompression past `<bytes>`, truncated
streams, and trailing bytes. Older servers that answer `502` fall back
transparently to uncompressed resumable `SITE PUT <sha256> <bytes>
[3dsx|dill]`. Uploads stream SHA-256 inline while writing `<sha256>.part` (or
`<sha256>.dill.part`) with 64 KiB buffered SD I/O. `SITE COMMIT` validates the
streamed digest and payload header (`3DSX` layout or big-endian `0x90ABCDEF`
kernel magic) before renaming into place. Clients issue `SITE RUN <sha256>
[hex]` in the same authenticated session right after `SITE PUT[Z]`/`SITE
COMMIT`; `SITE RUN` only ever executes `.3dsx` images, caches the just-verified
app digest for immediate same-session launch (cleared on `DELE`, `RMD`, `RNFR`,
`RNTO`, non-upload `STOR`, or another `.3dsx` `SITE PUT[Z]`), and performs a
full SD SHA-256 check on cold launches.
Arguments are hex-encoded NUL-terminated UTF-8 strings. The 1024-byte loader
block includes argc and the executable path. A matching digest verifies
transfer integrity only. Approve only builds you trust.

The Linux loopback tests use the built probe as input, simulate SD space
and record the loader block. They do not exercise console Wi-Fi, SD writes,
Rosalina or the return path. The app runs separately from the SDK CLI.
