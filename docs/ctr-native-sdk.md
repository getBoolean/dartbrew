# Native CTR SDK

The preview.5 SDK supplies the host Dart SDK, the CTR kernel compiler and
`gen_snapshot`, the `dartbrew` executable and the patched runtime sources.
Each host archive includes the same target compile plan and platform kernel.
`sdk.json` identifies the host, compatible runtime modes, ordered link inputs,
qualified devkitPro package versions and SHA-256 hashes of the sealed files.
`dartbrew doctor` verifies the files and reports the toolchain versions.

## Building an application

1. The bundled Dart resolves application packages. The CTR kernel compiler uses
   the bundled platform kernel. For AOT, `gen_snapshot` emits ARM assembly.
   For JIT, the application carries the program kernel.
2. dartbrew compiles the VM, I/O layer and launcher with the installed
   devkitARM tools and libctru headers for the requested mode. It builds the
   soft-math component from local libm and caches the native outputs. A change
   to the SDK manifest, toolchain versions or mode selects a new cache entry.
3. The local linker combines the program and native objects with startup files,
   system libraries and the linker script from devkitPro. dartbrew encodes the
   ELF as a 3DSX and can stage it for manual installation or send it to a device.

On a 16-logical-processor Windows PC the AOT spike compiled 645 translation
units and archived the VM and I/O layer in 186.234 seconds, with devkitARM r68-1
and libctru 2.7.1-1. This measurement excludes soft-math, offset validation,
linking and emulator startup. All 483 checked AOT offsets matched, and the
resulting hello app printed `hello:42` in Azahar 2126.2 and finished with a
passing cleanup assertion and terminal record. The release checklist requires
separate results for each candidate.

For SDK installation and device commands, see the [user guide](user-guide.md).
For build hosts and release evidence, see [releasing](releasing.md) and the
[qualification records](qualification/README.md).

## Launcher contract (schema 2)

The launcher takes its run identity from netloader argv when any argv entry
starts with `--ctr-`; otherwise it reads `sdmc:/ctr-runtime-run.cfg`. Malformed
argv identity never falls back to the cfg file: the launcher writes no records
and exits 1.

**Cfg file.** Eight `key=value` lines in this order, each ending in a newline:
`schema`, `run_id`, `fixture`, `mode`, `compatibility`, `artifact_sha256`,
`build_id`, `environment`. Schema `1` allows nothing after them. Schema `2`
allows up to two optional lines in order: `host=<a>.<b>.<c>.<d>:<port>`
(dotted-decimal IPv4 with octets 0-255, port 1-65535, no spaces,
newline-terminated) and `args=<base64url>` (an unpadded base64url-encoded
UTF-8 JSON array of strings, at most 2048 encoded bytes, forwarded to Dart
`main(List<String>)`). Any other, duplicate, out-of-order, or malformed line
is rejected.

**Argv tokens.** Each is one argv entry; order is free and each may appear once.

| Token | Required | Value |
| --- | --- | --- |
| `--ctr-run=schema=2` | yes | always `2` |
| `--ctr-run=run_id=<32 hex>` | yes | lowercase hex |
| `--ctr-run=artifact_sha256=<64 hex>` | yes | lowercase hex |
| `--ctr-run=environment=<hardware\|azahar\|host>` | yes | |
| `--ctr-run=fixture=<name>` | no | must equal the linked value |
| `--ctr-run=mode=<aot\|jit>` | no | must equal the linked value |
| `--ctr-run=compatibility=<64 hex>` | no | must equal the linked value |
| `--ctr-run=build_id=<64 hex>` | no | must equal the linked value |
| `--ctr-host-port=<1-65535>` | no | host listener port |
| `--ctr-args=<base64url>` | no | unpadded base64url UTF-8 JSON array of app args (<= 2048 bytes) |

Omitted optional keys take the values linked into the application. Unknown
`--ctr-` tokens and repeated keys are rejected; entries without the `--ctr-`
prefix are ignored. The netloader appends `<8 hex>_3DSLINK_` after these
tokens; libctru's default argv setup removes it and stores the address in
`__3dslink_host`. The host is that address plus `--ctr-host-port`; without
either, the run has no socket.

**Socket output.** With a host, the launcher allocates a 1 MiB, 0x1000-aligned
buffer, calls `socInit` and connects over TCP before `begin`. Every
`CTR_RUNTIME` line then goes to the socket as well as the screen and journal,
and a bare `\n` keepalive goes to the socket only, every 2 seconds while the
program runs. After the terminal record the launcher shuts the socket down,
closes it, calls `socExit` and frees the buffer. If the connection fails, the
run continues without the socket and the failure text is the first `output`
record after `begin`. A failed socket write drops the socket for the rest of
the run without failing it. Without a host the launcher behaves as with schema
1. The `begin` record carries the schema that was read (`1` or `2`), and
the host verdict parser accepts those two schema versions.

## Runtime and result handling

The launcher initializes the SDK's CTR I/O layer before running Dart.
It starts the event handler and mounts app storage (and RomFS when bit 0 of
`ctr::Program::flags` is set). When bit 1 of `ctr::Program::flags` is set, the
launcher passes `--enable_asserts` to `Dart_SetVMFlags` in both JIT and AOT
builds. With a host link, stdin flows from the host to the running program and
stdout and stderr flow back. Output records from fd 2 include
`"stream":"stderr"` (omitted for stdout/print), and invalid UTF-8 byte sequences
are replaced with U+FFFD (`\xEF\xBF\xBD`) before JSON encoding so every
`CTR_RUNTIME` line stays valid UTF-8. Long output lines travel in continuation
records with matching stream identity.
The host reassembles each line and validates the begin, cleanup and terminal
records against the run identity. `dartbrew run --verdict` writes run metadata
for the built artifact; a missing terminal record yields an incomplete run.
A program can return a nonzero exit code with `exit(n)`. The launcher's
terminal record includes `exit_code` for an explicit exit, and dartbrew returns
that code to its caller.

The launcher registers `initialize_isolate`, `cleanup_isolate`, and
`create_group` callbacks on `Dart_InitializeParams` backed by a shared
`ctr::IsolateGroupContext` that outlives `Dart_Cleanup()`. Same-group isolates
(`Isolate.spawn`, `Isolate.run`, `Isolate.exit`) share the embedder's `Report`
sink and are capped at 32 concurrent live children (`ctr::kMaxLiveChildIsolates`
in `runtime/ctr/source/resource_limits.h`); `Isolate.spawnUri` returns a
catchable `IsolateSpawnException`. Before `Dart_Initialize`, the launcher also
computes `--old_gen_heap_size` and `--new_gen_semi_max_size` from the available
newlib C heap (`fake_heap_end - fake_heap_start - mallinfo().uordblks`,
accounting for CTR's 2× `VirtualMemory::AllocateAligned` backing overhead and
native headroom) so Dart heap exhaustion throws a catchable `OutOfMemoryError`
instead of exhausting C heap. During shutdown, the launcher marks the isolate
group shutting down, calls `Dart_Cleanup()` to terminate and join child
isolates, stops and joins the keepalive thread, unloads dynamic libraries
(`DynamicLibraryLoader::UnloadAll`), and shuts down the `dart:io` event handler.

Native interop is wired through `0034-ctr-ffi-dynamic-library.patch`,
`runtime/ctr/source/loader.{h,cc}`, and `Dart_InitializeNativeAssetsResolver`
in `embedder.cc`: statically linked C/C++ and `package:hooks` code assets
resolve against the per-app sorted `exports.S` table, while loadable ARMv6K
hard-float `.so` libraries resolve via `DynamicLibraryLoader` on Luma3DS
hardware (and fail catchably on Azahar).

Upstream Dart SDK conformance suites can be executed via
`packages/release_tools/bin/run_conformance.dart` against
`test/conformance/ctr.status`. The runner batches tests into a single `.3dsx`
using one child isolate per test, emits `CTR_CONFORMANCE` JSON events, isolates
compile errors via binary bisection, and continues in O(1) after mid-batch
crashes. The pinned public SDK library inventory lives in
`test/conformance/public_api_inventory.json` and is checked against
`toolchain/versions.json` by `release_tools` tests and `check_release`.

See the [supported features](ctr-supported-features.md) for the current extent
of file I/O, timers and other platform services.
