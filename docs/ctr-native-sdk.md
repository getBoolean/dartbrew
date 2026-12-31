# Native CTR SDK

The preview.7 SDK supplies the host Dart SDK, the CTR kernel compiler and
`gen_snapshot`, the `dartbrew` executable, the `ctr-sdk-lib/` analyzer
overlay (filtered `libraries.dart` retaining the 16 CTR libraries, `version`,
and `.dart`/`.json`/`.yaml` library sources), and the patched runtime sources.
Each host archive includes the same target compile plan and platform kernel.
`sdk.json` identifies the host, compatible runtime modes, ordered link inputs,
qualified devkitPro package versions and SHA-256 hashes of the sealed files
(including `ctr-sdk-lib/` in `runtime.tar.gz` / `sdk.json`).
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
allows up to three optional lines in order: `host=<a>.<b>.<c>.<d>:<port>`
(dotted-decimal IPv4 with octets 0-255, port 1-65535, no spaces,
newline-terminated), `host_tls=<64 hex>` (lowercase 64-hex SHA-256 certificate
fingerprint, allowed only after `host=`), and `args=<base64url>` (an unpadded
base64url-encoded UTF-8 JSON array of strings, at most 2048 encoded bytes,
forwarded to Dart `main(List<String>)`). Any other, duplicate, out-of-order, or
malformed line (including VM Service options, which are argv-only) is rejected.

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
| `--ctr-host-tls=<64 hex>` | no | lowercase 64-hex SHA-256 pin for the host link's TLS 1.2+ certificate; requires a host link and automatically enables VM Service TLS when `--ctr-vm-service` is set |
| `--ctr-args=<base64url>` | no | unpadded base64url UTF-8 JSON array of app args (<= 2048 bytes) |
| `--ctr-vm-service=<0-65535>` | no | argv-only; enables authenticated JIT VM Service over TCP (`0` picks an ephemeral port; uses TLS automatically when `--ctr-host-tls` is set) |
| `--ctr-stay-resident` | no | argv-only; holds the JIT launcher resident after a clean `main()` exit for hot restart (requires `--ctr-vm-service`) |

`--ctr-vm-service` is argv-only (never accepted in `ctr-runtime-run.cfg`),
rejected in AOT mode or without a host link, and fails closed if
`link.Open(...)` fails. `--ctr-stay-resident` is argv-only and rejected unless
`--ctr-vm-service` is also provided.

Omitted optional keys take the values linked into the application. Unknown
`--ctr-` tokens and repeated keys are rejected; entries without the `--ctr-`
prefix are ignored. The netloader appends `<8 hex>_3DSLINK_` after these
tokens; libctru's default argv setup removes it and stores the address in
`__3dslink_host`. The host is that address plus `--ctr-host-port`; without
either, the run has no socket.

**Socket output.** With a host, the launcher allocates a 1 MiB, 0x1000-aligned
buffer, calls `socInit` and connects over TCP before `begin`. When `host_tls=`
or `--ctr-host-tls=` is provided, `Link` wraps the non-blocking socket in a
BoringSSL custom `BIO_METHOD` (`ctr_link`) enforcing TLS 1.2+
(`TLS1_2_VERSION`). Because the console RTC may be skewed, standard chain
verification is replaced (`SSL_VERIFY_NONE`) by a mandatory constant-time
(`CRYPTO_memcmp`) SHA-256 check against the pinned peer certificate DER digest.
Every `CTR_RUNTIME` line then goes to the socket as well as the screen and
journal, and a bare `\n` keepalive goes to the socket only, every 2 seconds
while the program runs. After the terminal record the launcher shuts the socket
down, closes it, calls `socExit` and frees the buffer. If the connection or TLS
pin check fails, the run continues without the socket and the failure text is
the first `output` record after `begin`. A failed socket write drops the socket
for the rest of the run without failing it. Without a host the launcher behaves
as with schema 1. The `begin` record carries the schema that was read (`1` or
`2`), and the host verdict parser accepts those two schema versions.

## Runtime and result handling

The launcher initializes the SDK's CTR I/O layer before running Dart.
It starts the event handler and mounts app storage (and RomFS when bit 0 of
`ctr::Program::flags`, `kProgramHasRomfs`, is set). When bit 1
(`kProgramEnableAsserts`) is set, the launcher passes `--enable_asserts` to
`Dart_SetVMFlags` in both JIT and AOT builds. Bit 2 (`kProgramExternalKernel`)
marks a Split-JIT runner that embeds `platform.dill` alone and loads `app.dill`
externally. With a host link, stdin flows from the host to the running program
and stdout and stderr flow back. Output records from fd 2 include
`"stream":"stderr"` (omitted for stdout/print), and invalid UTF-8 byte sequences
are replaced with U+FFFD (`\xEF\xBF\xBD`) before JSON encoding so every
`CTR_RUNTIME` line stays valid UTF-8. Long output lines travel in continuation
records with matching stream identity.
The host reassembles each line and validates the begin, cleanup and terminal
records against the run identity. `dartbrew run --verdict` includes the run ID,
artifact SHA-256 and the SHA-256 of the SDK manifest used for the build.
A missing terminal record leaves a run incomplete.
All embedded JIT `.3dsx` builds concatenate `[platform.dill][app.dill]`
(preserving the 36-byte `ctr::Program` ABI) so user libraries stay isolated
from the `vm-service` isolate and hot restart reloads clean generations. By
contrast, `--link` Split-JIT runners embed `platform.dill` alone with
`kProgramExternalKernel` (bit 2) set and load `app.dill` externally, swapping
`active_kernel_` on hot restart. When `--ctr-vm-service` is enabled, the launcher binds the console's LAN IPv4
address from `gethostid()` (never `0.0.0.0`) with auth codes and origin checks
enabled and on-console DevTools disabled. When `--ctr-host-tls` is also set
(the default from `dartbrew run`), `vm_service.cc` generates an ephemeral
ECDSA P-256 (`NID_X9_62_prime256v1`) keypair and self-signed X.509 certificate
and serves the VM Service over `https://` / `wss://`
([`0071-ctr-vmservice-tls.patch`](../toolchain/patches/dart/0071-ctr-vmservice-tls.patch));
with `--no-tls`, it falls back to plaintext HTTP/WebSocket. `dartbrew run`
validates the announced URI against `device.acceptsPeer`, while
`dartbrew attach --uri` and `dartbrew devtools --uri` mirror `flutter attach`
and accept any valid user-supplied host (with `--tls-fingerprint=<64hex>` for
pinned `https://` / `wss://` URIs, and `DevToolsTlsProxy` terminating TLS on
`127.0.0.1` for desktop DevTools). The launcher emits sink-only `vm_service`
(containing the authenticated URI and, when TLS is enabled, the lowercase
64-hex `tls_sha256` field) and `isolate_state` (`running` / `crashed` / `idle`)
events solely over the live host socket and never persists auth tokens to the
SD journal or `sdmc:/ctr-runtime.log`. `ext.dartbrew.restart` and `ext.dartbrew.exit` are
registered via `Dart_RegisterRootServiceRequestCallback` so they remain
callable even when zero app isolates are alive. `ext.dartbrew.restart` confines
`kernelPath` strictly beneath `/dartbrew/tmp`, rejecting traversal,
backslashes, NUL bytes, symlinks or non-regular files (on POSIX hosts), invalid
kernel magic, and files outside `4..kMaxExternalKernelBytes` (16 MiB).
A program can return a nonzero exit code with `exit(n)`. The launcher's
terminal record includes `exit_code` for an explicit exit, and dartbrew returns
that code to its caller.

The launcher registers `initialize_isolate`, `cleanup_isolate`, and
`create_group` callbacks on `Dart_InitializeParams` backed by a shared
`ctr::IsolateGroupContext` that outlives `Dart_Cleanup()`. Same-group isolates
(`Isolate.spawn`, `Isolate.run`, `Isolate.exit`) share the embedder's `Report`
sink. The limit of 32 concurrent live children applies across isolate groups
(`ctr::kMaxLiveChildIsolates` in `runtime/ctr/source/resource_limits.h`).
In JIT, `Isolate.spawnUri` accepts self-contained local kernel files. The new
group owns the kernel bytes until its last isolate exits. Its descendants
share the original application's child budget. AOT rejects a new URI group. Before `Dart_Initialize`, the launcher also
computes `--old_gen_heap_size` and `--new_gen_semi_max_size` from the available
newlib C heap (`fake_heap_end - fake_heap_start - mallinfo().uordblks`,
reserving two semi-spaces and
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
hardware (and fail catchably on Azahar). `DynamicLibraryLoader` supports
`DT_NEEDED` chaining across staged CTR `.so` modules up to `16 MiB` per `.so`
(`kMaxSharedObjectBytes`), `24 MiB` total mapped bytes
(`kMaxTotalSharedObjectBytes`), load depth `16` (`kMaxLoadDepth`), and `64`
`DT_NEEDED` entries per module (`kMaxNeededCount`).

Dartbrew sets `-Ddartbrew.target=ctr` on the build hook process. The code
asset protocol describes the object format as Linux ARM, so a hook can use
`const String.fromEnvironment('dartbrew.target')` to distinguish a console
build from an ordinary Linux ARM build. The channel package uses this flag
to compile its native bridge only for CTR. Its codecs and messenger interface
also run on a host with Flutter.

For SQLite the runtime producer stages the verified amalgamation and its
notice in the SDK. The hook selects that local source and uses the project's
link mode. The [SQLite example](../test/programs/hooks_sqlite) exercises both
the package API and an explicit symbol lookup in the same loaded library.

## Target patches after preview.5

| Queue entry | Behavior | Regression coverage |
| --- | --- | --- |
| Dart 0035 | Reclaims page alignment padding. Adapts ephemeral binds, listen backlog, synchronous reads and buffered stream availability to soc:U. | `limits`, `sockets`, `net_http` |
| Dart 0036 | Schedules the final TCP half-close and descriptor release on the event loop so the peer can drain queued bytes. | `net_http`, `network_stack` |
| Dart 0037 | Reads process memory with `svcGetProcessInfo` type 0. Kernel overhead alone omits the regular application heap. | `resource_probe` |
| Dart 0038 | Converts local file URLs to kernel paths using the Dart URI decoder. Rejects authorities, queries, fragments and embedded NULs. | `kernel_uri` in JIT |
| Dart 0039 | Preserves the ARM checked-to-unchecked entry distance on ARMv6K and verifies it in release compilers. | `dispatch` and upstream ARM graph checks |
| Dart 0040 | Uses ICU root-locale string case conversion for Unicode expansions and contextual forms. Dart keeps its Latin-1 fast path. | `libraries` and `corelib/unicode_test` |
| Dart 0041 | Resolves public `Dart_*` functions in the process and executable from the VM's existing Dart API DL table. A lookup on a named library stays local to that library. | `ffi_interop` and `ffi/vmspecific_send_port_id_test` |
| Dart 0042 | Preserves subnormal Float32 values across typed-data reads, writes and SIMD lane operations. Comparisons handle unordered NaN lanes. | `subnormal` and `lib/typed_data/min_max_edge_cases_test` |
| Dart 0043 | Aligns significands and rounds binary32 and binary64 addition and subtraction once, including cancellation near powers of two. | `rounded_addition_test.cc`, `subnormal`, co19 `Rectangle.fromPoints` and `MutableRectangle.fromPoints` |
| Dart 0044 | Adds `ctr` to the SDK's Smith configuration parser so `package:expect` can identify the target system, VM mode and architecture. | `corelib/error_stack_trace1_test` |
| Dart 0045 | Selects the ELF intermediate in the SDK test runner's switch over target systems. The CTR runner uses dartbrew for the final application link. | Discovery with `--system=ctr` |
| Dart 0046 | Exposes the embedder's linked `Dart_Invoke` through both process and executable lookup. The versioned API DL table stays unchanged. | `ffi_interop` and the co19 `DynamicLibrary` lookup tests |
| Dart 0047 | A service thread requests VM interrupts every 10 ms. At a stack check a running Dart mutator yields to its peers on core 0, so a parent can kill a CPU-bound child. Native calls must return to Dart before this can work. | `isolates` and co19 `Isolate/kill_A01_t04` |
| Dart 0048 | Numeric address lookup parses IPv6 literals locally and honors the requested address family. Localhost resolves to a single IPv4 loopback address without a network query. The socket service still supports IPv4 only. | `sockets` and co19 `InternetAddress/lookup` |
| Dart 0049 | Reject offsets outside the newlib range before seeking or truncating. Compare ASCII SD filenames without regard to case, preserve RomFS case, and keep a recoverable copy of an existing destination during replacement. | `files`, `romfs` and the path host test |
| Dart 0050 | Preserve the full 64-bit file cursor on both synchronous and asynchronous returns. Reject seek and truncate requests above the FAT32 limit on the SD card and in emulation. | `files` (2 GiB + 1, 4 GiB − 1 and out-of-bounds offsets) |
| Dart 0051 | Check cached working directories after deletion, report an empty filename as missing and support local anonymous pipes with byte copies, EOF, pause and cancellation. | `files`, `arguments_test`, `file_pipe_test`, `file_stream_test`, `directory_chdir_test`, `file_error_test` |
| Dart 0052 | Wake sleeping isolates on process exit and before VM shutdown. Preserve positive durations and the zero-duration yield. | `exit_code`, `many_isolates_blocked_at_sleep_test`, `exit_works_with_blocked_isolate_test` |
| Dart 0053 | Keep the requested access mode with each open file and reject forbidden reads, writes and truncations before sending them to the device. | `files`, `file_error_test` |
| Dart 0054 | Check the sticky shutdown state after libctru wakes a sleeper. In Azahar a signaled five-second wait returned the timeout value after 270 ms while the event remained set. | `exit_code` rejects output after process exit |
| Dart 0055 | Start certificate and key imports with an empty worker error queue so a failed handshake in an earlier isolate cannot contaminate a valid chain. Preserve errors raised by the current import. | `net_http` checks recovery and rejects malformed input. Run `https_bad_certificate_test` and `https_client_certificate_test` in the same batch. |
| Dart 0056 | On immediate stream destruction, check for abandoned incoming data before queuing an orderly FIN. Keep explicit half-closes on the drain path. | `sockets`, `http_server_early_client_close_test` |
| Dart 0057 | Bound each asynchronous stream send to 64 KiB and rearm the level-triggered CTR poller after a partial send. Leave synchronous writes and datagrams unchanged. | `sockets`, `client_socket_add_close_error_test`, `client_socket_add_close_result_error_test` |
| Dart 0058 | On a terminal stream hangup, wake an interested writer once so its pending send can surface the socket error. Keep read-side FIN distinct. | `sockets`, `client_socket_add_close_error_test`, `client_socket_add_close_result_error_test` |
| Dart 0059 | Translate SOC poll requests and replies at the service boundary. A queued write abandoned by a loopback peer returned `0x69` in Azahar. The `0x20` error bit previously looked like an invalid descriptor and stranded the write. [libctru forwards the masks](https://github.com/devkitPro/libctru/blob/master/libctru/source/services/soc/soc_poll.c) and [Azahar maps the service bits](https://github.com/azahar-emu/azahar/blob/master/src/core/hle/service/soc/soc_u.cpp#L488-L558). | `eventhandler_host_test`, `sockets`, `client_socket_add_close_error_test` |
| Dart 0060 | Select a CTR front-end target for user programs. Keep platform bootstrap unchanged, but reject imports of `dart:concurrent` and `dart:mirrors` in both modes and report their library declarations as false. Loading a foreign kernel that requires disabled shared data produces a load error. | Library import and declaration checks, `package_entry` |
| Dart 0061 | Release temporary VM handles after each frame of the preallocated exception trace. A deep recursive call could otherwise exhaust the native heap while raising `StackOverflowError`. | `libraries`, `language/unsorted/stack_overflow_test`, `language/unsorted/stack_overflow_stacktrace_test` |
| Dart 0062 | Use the remaining regular-file length to size large read buffers. Issue a real read even at the reported end, as another handle may have appended data. Short synchronous reads can otherwise retain an entire large allocation. Check the 32-bit allocation limit before converting the requested length. | `files`, `standalone/io/large_file_read_small_file_test` |
| Dart 0063 | Admit the root and busy child isolates concurrently, interrupt at 3 ms intervals and give a resumed mutator time to run. The launcher prefers core 2 for the application and retries on core 0. | `scheduling_probe`, `resource_probe` |
| Dart 0064 | Publish executable code across all ARM11 cores using Luma3DS 9.0+ `svc 0x92` (`svcFlushEntireDataCache`) and `svc 0x94` (`svcInvalidateEntireInstructionCache`) instead of single-core `svc 0x80`. Unifies the Luma3DS version check with upper-32-bit validation. | `memory_test`, `libraries`, `scheduling_probe`, `isolates`, `ffi_interop`, `hooks_sqlite` |
| Dart 0065 | Pack 512 KiB-aligned Dart heap pages into multi-page slabs (`{8, 4, 2}` slots with 1-slot fallback, selecting the fullest non-full slab) to prevent newlib `dlmalloc` alignment checkerboarding across the C heap. | `memory_test`, `kernel_uri`, `resource_probe`, `limits` |
| Dart 0066 | Add `CtrTryDoubleToInt64` with exact `[-2^63, 2^63)` bounds checking, route CTR compiler constant folding (`evaluator.cc`), constant narrowing (`il.cc`, `ConstantInstr::EmitMoveToLocation`), `Double::OperatorEquals`, `DLRT_TryDoubleAsInteger`, and `Float32` deopt/catch-entry paths through software float helpers, and guard ARMv6K `HashDoubleOpInstr` against VFPv2 flush-to-zero subnormal hashing. | `rounded_addition_test.cc`, `subnormal` |
| Dart 0067 | Adds `'ctr'` to the `--target` allowed list in `pkg/frontend_server/lib/frontend_server.dart` so `ctr-kernel --frontend-server` serves persistent incremental CTR compilations. | `toolchain_scripts_test.dart`, `frontend_session_test.dart` |
| Dart 0068 | Exposes `GetExitCode()` and `SetExitCode(int)` unconditionally in `runtime/include/bin/dart_io_api.h` and `runtime/bin/dart_io_api_impl.cc` so the launcher resets process `exitCode` to `0` across in-process hot restarts. | `host_vm_test.cc` |
| Dart 0069 | Rounds CTR large pages up to whole 512 KiB slab slots in `PageSpace::LargePageSizeInWordsFor` (with overflow guard) and generalizes `PageSlabPool` to contiguous multi-slot runs (up to 8 slots / 4 MiB) in `0069-ctr-large-page-slabs.patch`. | `toolchain/test/ctr_memory_host/test.cc` |
| Dart 0070 | Adds opt-in runtime `package_config.json` registration (`_configurePackageConfig`), `VMLibraryHooks.packageConfigUriSync` / `resolvePackageUriSync`, `romfs:` support in `File.fromUri`/`Directory.fromUri`/`Link.fromUri`, and JIT `package:` / `romfs:` URI resolution in `Isolate.spawnUri` (`0070-ctr-package-uri.patch`). | `bundle_package_config` and URI resolution tests |
| Dart 0071 | Adds optional `tlsCertPem`/`tlsKeyPem` parameters to `vmservice_io.dart` and `vmservice_server.dart`, binding via `HttpServer.bindSecure` and emitting `https://`/`wss://` URIs and matching origin checks (`0071-ctr-vmservice-tls.patch`). | TLS VM Service and `DevToolsTlsProxy` tests |
| Dart 0072 | Accepts `EWOULDBLOCK`/`EAGAIN` alongside `EINPROGRESS` in `ConnectStreamSocket` (`runtime/bin/socket_ctr.cc`) so non-blocking `Socket.connect` / `SecureSocket.connect` succeeds on Windows Azahar's Winsock-backed `soc:u` (`0072-ctr-nonblocking-connect.patch`). | `sockets` TCP checks, Azahar hybrid TLS/`--no-tls` tests |
| ICU 0011 | Embeds the pinned emoji property trie for the CTR build. | `libraries` and `corelib/regexp/unicode-property-binary_test` |

## Scheduling under load

The [scheduling probe](../test/programs/scheduling_probe.dart) runs two
synchronous loops in separate child isolates. It measures the largest
absolute deviation from a 20 ms timer interval and the slowest of 20 TCP
echoes on loopback. Limits are 100 ms and 200 ms respectively. The probe
also checks that both workers made progress. An idle timer cannot pass it.

In the original build the root could hold one of two mutator slots between
messages. Giving the root higher priority and increasing the semi-space
to 6 MiB still left one worker without a report during the three-second
window. Moving the root to core 2 alone also stalled. The timer could
interrupt a worker while it waited to run, sending it straight back to
the end of the queue when it resumed.

Patch 0063 keeps the existing heap caps. With a 4 MiB semi-space it allows
four simultaneous mutators, reserving half of that space for their 512 KiB
allocation buffers. A 2 MiB semi-space allows two. Threads service safepoints
and garbage collection immediately. They defer a voluntary yield during
the first 500 microseconds after returning from a yield. The application
requests core 2 and falls back to core 0. Workers remain on core 0.

These development measurements cover one New 3DS. The AOT diagnostics
used a 6 MiB semi-space. The JIT diagnostics used the normal heap and
the revised slot limit. They informed the choice of the 3 ms interval.
Each release must rerun the probe on its packaged binaries.

| Mode | Application core | Interrupt interval | Minimum run | Worst jitter | Slowest echo |
| --- | --- | ---: | ---: | ---: | ---: |
| AOT | 0 | 3 ms | 500 µs | 65.357 ms | 127.445 ms |
| AOT | 2 | 5 ms | 650 µs | 16.114 ms | 49.814 ms |
| JIT | 0 | 2 ms | 500 µs | 121.465 ms | 156.470 ms |
| JIT | 0 | 3 ms | 500 µs | 109.459 ms | 170.087 ms |
| JIT | 2 | 3 ms | 500 µs | 82.242 ms | 118.592 ms |

The qualified `0.1.0-preview.6` packaged binaries measured `24.970 ms` worst
jitter / `45.271 ms` slowest echo in AOT and `83.551 ms` worst jitter /
`118.786 ms` slowest echo in JIT on New 3DS (recorded in
[results.json](qualification/0.1.0-preview.6/results.json)).

The qualified `0.1.0-preview.7` packaged binaries measured `25.352 ms` worst
jitter / `51.756 ms` slowest echo in AOT and `90.863 ms` worst jitter /
`110.852 ms` slowest echo in JIT on New 3DS (recorded in
[results.json](qualification/0.1.0-preview.7/results.json)).

The core 0 fallback missed the JIT jitter target. Plan for that delay
if the application cannot obtain the extra core. A blocking native call
can also delay a yield until Dart resumes.

### Thread budget

The console reported a quota of 32 for the resource group. Three libctru
startup threads were observed. Count the main loop, the application runner,
the reaper, the timer and the I/O event handler, plus one keepalive with a
host link. The VM's global pool permits four workers. The I/O service caps
concurrent requests at four. Each isolate group's worker pool can admit
two more threads than its active mutator count, up to six with the normal
heap. Pools start workers on demand. A child spawned with `Isolate.spawn`
shares its group's pool. A separate JIT kernel group has its own pool.

A `NativeCallable.listener` delivers a message to the owning isolate.
Separately created native threads count against the same quota. These
limits do not reserve a fixed number of threads for a native library.
Use the resource probe in the same build and launch configuration as the
application. Its thread numbers include other users of the resource group.

## Conformance

Upstream Dart SDK conformance suites can be executed via
`packages/release_tools/bin/run_conformance.dart` against
`test/conformance/ctr.status`. The runner batches tests into a single `.3dsx`
using one child isolate per test, emits `CTR_CONFORMANCE` JSON events, isolates
compile errors by bisection, and resumes after a crash using the last started
test. Qualification also requires the pinned discovery inventory, compiler
diagnostics, ARM graph comparisons and completed device receipts. See the
[qualification procedure](qualification/README.md). The public library inventory lives in
`test/conformance/public_api_inventory.json` and is checked against
`toolchain/versions.json` by `release_tools` tests and `check_release`.

See the [supported features](ctr-supported-features.md) for the current extent
of file I/O, timers and other platform services.
