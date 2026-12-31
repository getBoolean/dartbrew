# Current Dart CTR support

[Preview.7](qualification/0.1.0-preview.7/results.json) is the qualified release. It covers 26 feature fixtures plus hardware `resource_probe`, `scheduling_probe`, and JIT `kernel_uri` (run with the `windows-x64` archive), and 25/25 public library probes plus 49/49 AOT ARM IL checks (run with the `linux-x64` compiler and shared platform kernel); all three host archives (`windows-x64`, `linux-x64`, `macos-arm64`) passed `doctor`, 8 integration tests each, and matched `comparable_sha256` code generation. [Preview.6](qualification/0.1.0-preview.6/results.json) is the prior baseline. A development run proves only the tested configuration. For the complete list of unavailable or restricted APIs, libraries, and limits, see [Unsupported Dart features](unsupported-dart-features.md).

| Area | Available in this checkout | Verification boundary |
| --- | --- | --- |
| Dart programs | ARMv6K AOT snapshots, on-console JIT and package tests | AOT runs in Azahar and on hardware. JIT requires a physical Luma3DS console. |
| Build tools | `compile`, `compile exe`, `compile kernel`, `run`, `<file.dart>` shorthand, `test`, `logs`, `attach`, `devtools`, `analyze`, `create`, `ffigen` and host Dart commands | [User guide](user-guide.md) covers target selection, interactive JIT hot reload/restart, automatic DevTools proxy, CTR-aware `analyze` (`ctr-sdk-lib/` overlay with `--host` opt-out), live logs, package resolution, definitions and application arguments. |
| Core and async | Collections, regular expressions, Unicode, timers, zones, streams, weak references and finalizers | The inventory below describes library availability. Individual upstream tests have separate results. |
| Numeric operations | ARMv6K software helpers for subnormals and rounding, typed data, SIMD lanes, 64-bit integers and BigInt | Native probes and focused target regressions cover selected operands. |
| Files and stdio | SD card, read-only RomFS, temporary directories, random access, compression, host stdin, stdout, stderr and exit codes | File locking is a single-process no-op. FAT and OS restrictions are listed below. |
| Networking | IPv4 TCP and UDP, DNS, HTTP, WebSocket, compression, TLS with bundled roots and custom certificates | Qualified in 0.1.0-preview.7 across console AOT/JIT and Azahar AOT with an HTTPS client, two isolate workers, and a shelf server contacted by the PC. Device runs (host output link, hybrid tests, and VM Service) use session-pinned TLS 1.2+ by default (`--no-tls` opt-out), and `dartbrew devtools` launches desktop DevTools through an automatic loopback `127.0.0.1` TLS-terminating proxy. |
| Isolates | `spawn`, `run`, `exit`, ports, transferables, pause, resume, kill and error/exit listeners | Separate local kernels in JIT (`kernel_uri`) are qualified on physical hardware; Azahar runs AOT only. `File.fromUri`/`Directory.fromUri`/`Link.fromUri` accept `romfs:` URIs unconditionally on CTR. Opt-in `dartbrew.bundle_package_config: true` / `--bundle-package-config` enables `Isolate.resolvePackageUri` (`*Sync`) and JIT `package:` `Isolate.spawnUri` (disables Split-JIT). Compiling source at runtime is unavailable. |
| Native packages | FFIgen, C/C++ sources, build and link hooks, static FFI, the Dart API DL, callbacks, shared objects with `DT_NEEDED` chaining and platform channels | Qualified in 0.1.0-preview.7 on physical hardware (console AOT and JIT), loading SQLite through a build hook and exercising callbacks; Azahar lacks the Luma3DS runtime loader SVC. `DT_NEEDED` chaining across staged `.so` modules (`depends_on`, `-Wl,-soname`, versioned sonames) enforces `16 MiB` per `.so` / `24 MiB` total mapped bytes, depth `16`, and `64` deps. Thread-local storage (`PT_TLS`) and host glibc sonames are unsupported. |

### Process symbols in pure Dart apps

`DynamicLibrary.process()` resolves `malloc`, `calloc`, `realloc`, `free`, `printf`,
`putchar`, `puts` and `fflush` even in a project without native sources or
shared libraries. Application exports take precedence. A handle returned by
`DynamicLibrary.open` searches the named library for the requested symbol.

## Pinned public Dart SDK library inventory

The complete, machine-checked inventory of every public `dart:*` library in the
pinned Dart SDK (`sdk/lib/libraries.json`) lives in
[`test/conformance/public_api_inventory.json`](../test/conformance/public_api_inventory.json)
and is validated against `toolchain/versions.json` by `release_tools` tests and
`check_release` (and reconciled against `<dart-sdk>/sdk/lib/libraries.json` by
`run_conformance --public-api-inventory`).
`test/conformance/public_api_inventory.json` records the qualified
`0.1.0-preview.7` baseline, while the table below reflects current checkout
capabilities (for example, `dart:vmservice_io` as `Partial`).

| Library | Status | Failure mode | Notes |
| --- | --- | --- | --- |
| `dart:async` | Supported | none | Futures, Streams, `runZonedGuarded`, microtasks, and CTR event-handler timers |
| `dart:cli` | Supported | none | Empty deprecated post-Dart-3.4 stub library |
| `dart:collection` | Supported | none | Full pure-Dart collection library |
| `dart:concurrent` | Out of scope | import-time | Gated upstream behind `--experimental-shared-data` (disabled by default) |
| `dart:convert` | Supported | none | JSON, UTF-8 (including `allowMalformed`), Base64, ASCII, Latin1 |
| `dart:core` | Supported | none | 64-bit ints, `BigInt`, `RegExp`, `Uri`, `DateTime` with local clock interpreted as UTC (zero offset), monotonic `Stopwatch` using system ticks, `Expando`, `WeakReference`, `Finalizer` |
| `dart:developer` | Partial | call-time | `log`, `Timeline`, `inspect`, `debugger(when: false)` accepted. The experimental `NativeRuntime.writeHeapSnapshotToFile` writes to SD. During interactive JIT runs (`--ctr-vm-service`), `log()`, `registerExtension`, `postEvent`, and `Service.getInfo()` operate over the authenticated VM Service (session-pinned TLS 1.2+ by default, `--no-tls` opt-out); AOT and non-interactive runs return no-service defaults (`Service.getInfo().serverUri == null`). |
| `dart:ffi` | Partial | call-time | Static `@Native`, `DynamicLibrary.process`/`executable`, `dart_api_dl`, `NativeFinalizer` everywhere; `DynamicLibrary.open` (with `DT_NEEDED` chaining) & `NativeCallable` require Luma3DS (catchable error on Azahar) |
| `dart:io` | Partial | call-time | Files, directories, RomFS, zlib/gzip, stdio, `Platform`, `exit`, RSS, IPv4 TCP/UDP/multicast/sync sockets, DNS, HTTP, WebSocket, BoringSSL TLS; see unsupported table below |
| `dart:isolate` | Partial | call-time | Up to 32 live children across groups. Only JIT can load a separate, self-contained kernel from a local file (or `package:`/`romfs:` URI when `bundle_package_config` is enabled). |
| `dart:math` | Supported | none | `Random`, `Random.secure()` (`ps:ps`), IEEE-754 double math via CTR soft-math bridge |
| `dart:mirrors` | Unsupported by design | import-time | Unavailable in AOT and not shipped on CTR |
| `dart:nativewrappers` | Supported | none | VM native field wrapper base classes |
| `dart:typed_data` | Supported | none | Little/big endian and unaligned `ByteData`, typed views, `Float32x4`/`Int32x4`/`Float64x2` |
| `dart:vmservice_io` | Partial | call-time | Enabled on physical consoles during interactive JIT runs (`--ctr-vm-service`) with authentication codes, origin checks, and ephemeral ECDSA P-256 TLS enabled by default (`--no-tls` opt-out). On-console DevTools UI stays disabled; `dartbrew devtools` and the `d` key launch desktop DevTools through an automatic loopback `127.0.0.1` TLS proxy. Disabled in AOT and non-interactive runs. |
| `dart:html`, `dart:html_common`, `dart:indexed_db`, `dart:js`, `dart:js_interop`, `dart:js_interop_unsafe`, `dart:js_util`, `dart:svg`, `dart:web_audio`, `dart:web_gl` | Unsupported by design | import-time | Browser / JavaScript-only libraries |

## Enforced CTR resource limits

The launcher (`runtime/ctr/source/resource_limits.h` and `main.cc`) derives and
enforces deterministic resource limits before `Dart_Initialize` so exhaustion
surfaces as a catchable Dart exception rather than an unhandled OS abort:

| Resource | Enforced limit | Exhaustion behavior |
| --- | --- | --- |
| Dart old-gen heap (`--old_gen_heap_size`) | Computed from available C heap (`fake_heap_end - fake_heap_start - mallinfo().uordblks`) reserving two semi-spaces and 20 MiB (AOT), 28 MiB (JIT), or 44 MiB (interactive VM Service JIT: +16 MiB headroom) native reserve; clamped to `8–24 MiB` (fallback `24 MiB` AOT / `20 MiB` JIT / `16 MiB` interactive VM Service JIT). With 70 MiB available, the non-interactive JIT budget is 24 MiB | Catchable `OutOfMemoryError`; clearing references allows clean recovery (`test/programs/limits.dart`) |
| Dart new-gen semi-space (`--new_gen_semi_max_size`) | `4 MiB` per semi-space when available C heap >= `48 MiB` (`64 MiB` for interactive VM Service JIT), `2 MiB` otherwise | Bounded scavenger footprint (`4–8 MiB` backing) |
| Concurrent live child isolates | `32` (`ctr::kMaxLiveChildIsolates`) | Catchable `IsolateSpawnException`; slots release as children exit |
| Horizon OS threads | The test console reported a quota of 32. The runtime uses a bounded worker pool, event handler, reaper, mutator timer and optional keepalive. | Same-group isolates share workers. The system reports this quota for the resource group, which includes non-Dart threads. |
| Loaded `.so` shared object size & chaining | `16 MiB` per `.so` (`DynamicLibraryLoader::kMaxSharedObjectBytes`), `24 MiB` total (`kMaxTotalSharedObjectBytes`), depth `16` (`kMaxLoadDepth`), `64` `DT_NEEDED` deps (`kMaxNeededCount`); checked at build time and runtime | Build-time `FormatException` / runtime `ArgumentError` |
| `dartbrew_channels` message size | `4 MiB` (`DARTBREW_MAX_MESSAGE_BYTES`), channel name `<= 256` UTF-8 bytes | Rejected with `false` / `0` without native crash |

### Qualified `0.1.0-preview.7` measurements on New 3DS

Measured by the [resource probe](../test/programs/resource_probe) and
[scheduling probe](../test/programs/scheduling_probe.dart) on the packaged
`0.1.0-preview.7` binaries (recorded in
[results.json](qualification/0.1.0-preview.7/results.json)). The process memory
counter includes reserved memory; it does not measure live Dart objects. The
retained column counts the payload kept in Dart when allocation failed. Thread
counts cover the resource group and include threads outside the Dart VM.

| Mode | Process bytes at start | Peak sampled bytes with 32 children | Retained bytes at allocation failure | Threads at start / peak (quota) |
| --- | ---: | ---: | ---: | ---: |
| AOT | 130,093,056 | 130,117,632 | 23,592,960 | 9 / 15 (32) |
| JIT | 130,097,152 | 130,105,344 | 15,990,784 | 10 / 12 (32) |

Both modes caught the allocation failure, rejected the 33rd child, and
recovered. Lower heap limits requested by a test must also fit the budget
available at launch.

Scheduling probe results (within the 100 ms jitter and 200 ms echo limits):

| Mode | Workers | Progress / pulses | Worst jitter | Slowest of 20 echoes |
| --- | ---: | ---: | ---: | ---: |
| AOT | 2 | 23 / 54 | 25.352 ms | 51.756 ms |
| JIT | 2 | 37 / 60 | 90.863 ms | 110.852 ms |

## Unsupported APIs and failure shapes

See [Unsupported Dart features](unsupported-dart-features.md) for the full
inventory covering unsupported libraries, `dart:io`, `dart:isolate`, `dart:ffi`,
`dart:developer`, `dart:core`, CLI commands, and emulator/hardware limits. The
[unsupported API tests](../test/programs/unsupported_apis.dart) and [native interop tests](../test/programs/ffi_interop/bin/main.dart) check these core failure paths.

| API | Error type | Reason |
| --- | --- | --- |
| `Process.run`, `Process.start` | `ProcessException` | Horizon OS has no child process spawning |
| `Process.killPid` | returns `false` | Horizon OS has no child process spawning |
| `ProcessSignal.watch` | `SignalException` / `UnsupportedError` | Horizon OS has no POSIX process signals |
| `ResourceHandle.fromReadPipe`, `ResourceHandle.fromWritePipe` | `UnsupportedError` naming the factory | `Pipe.create` and `Pipe.createSync` use local byte streams. They have no descriptors to transfer to another process. |
| `Link.*` | `FileSystemException` | CTR FAT32 SD card has no symbolic links |
| `FileSystemEntity.watch` / `Directory.watch` | `FileSystemException` / `UnsupportedError` | Horizon OS has no kernel filesystem watch API |
| `File.setLastModified` / `setLastAccessed` (`*Sync`) | `FileSystemException` (`ENOSYS`) | Horizon OS `FSUSER` / devkitARM does not implement `utimes` (reading `lastModifiedSync` works) |
| `Isolate.spawnUri` in AOT or with missing files, source code or remote URIs | `IsolateSpawnException` or `UnsupportedError` | AOT uses its linked program. JIT needs a readable local kernel built with the matching SDK (`package:` and `romfs:` URIs also work in JIT when `bundle_package_config` is enabled). |
| `Isolate.resolvePackageUri` (`*Sync`) without `bundle_package_config` | `UnsupportedError` (AOT and JIT) | CTR omits runtime package config files by default; opt in with `dartbrew.bundle_package_config: true` / `--bundle-package-config` (returns `null` for unknown or invalid `package:` URIs; disables Split-JIT). |
| `ServerSocket.bind` / `Socket.connect` (IPv6, Unix domain) | `SocketException` | CTR `soc:U` is IPv4-only (`AF_INET6` and `AF_UNIX` unsupported) |
| `RawDatagramSocket.joinMulticast` (IPv6) | `OSError` / `SocketException` | CTR `soc:U` supports IPv4 multicast only |
| `DynamicLibrary.open` (missing library) | `ArgumentError` | Names every searched path (or Luma3DS requirement on Azahar) |
| `DynamicLibrary.open` & `NativeCallable.*` (Azahar only) | `ArgumentError` / `UnsupportedError` | Requires Luma3DS 9.0+ cache SVCs (`0x92`/`0x94`) for executable memory; works on physical Luma3DS consoles |

## Azahar vs. physical console

Azahar runs AOT only. The JIT VM publishes compiled code with Luma3DS's custom
cache SVCs (`0x92`/`0x94`); Azahar does not emulate them (`svcGetSystemInfo(0x10000)` fails) and
the VM aborts right after `begin`. `dartbrew run -d azahar` and
`dartbrew test -d azahar` therefore default to AOT and refuse `--mode jit`.

`package:test` files run with `dartbrew test` and report per test in both
console (AOT/JIT) and Azahar (AOT), with `--name`, `--plain-name`,
`--tags`, `--exclude-tags`, `--preset`, `--timeout`, `--fail-fast`,
`--run-skipped`, `--[no-]chain-stack-traces`, `--test-randomize-ordering-seed`,
multiplexed host-proxied hybrid tests (`spawnHybridUri`/`spawnHybridCode`, over
default TLS on consoles and Azahar, or `--allow-insecure-hybrid` on `--no-tls`
LAN consoles), full `dart_test.yaml` support (`timeout`, `include_tags`,
`exclude_tags`, `names`, `plain_names`, `paths`, `reporter`, `fail_fast`,
`run_skipped`, `chain_stack_traces`, `skip`, `retry`, `add_tags`,
`verbose_trace`, `fold_stack_frames`, `tags` overrides, `on_platform` matching
`ctr`/`vm`/`arm`, `presets`, and `add_presets`; unsupported desktop-only keys
such as `pause_after_load` warn and are ignored), per-suite
`?name=`/`?plain-name=`/`?full-name=` path queries, and
`compact` / `expanded` / `failures-only` / `silent` / `json` reporters.

## Reproducibility and evidence

The [source manifest](../toolchain/versions.json) pins the SDK and dependency patches. [Target settings](../toolchain/target-ctr.json) define the ABI. A clean materialization replays the queue. `bootstrap.py verify` checks the resulting checkout.
The host checks the journal identity, expected output, cleanup and terminal
status for each run.

No throughput, frame-rate, battery-life, or elapsed-time guarantee is claimed.
`0.1.0-preview.7` records hardware qualification on Dart `3.14.0-315.3.beta`
(with multicore cache visibility patch `0064`, slab allocation `0065`, and
subnormal soft-math fixes `0066`) shipping fast `SITE PUTZ` / full-SD
`dartbrew-link` FTP, Split-JIT runner caching, incremental CTR native build
caching, and parallel qualification.
