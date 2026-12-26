# Current Dart CTR support

[Preview.5](qualification/0.1.0-preview.5/results.json) is the published baseline. It covers nine programs in console AOT and JIT and Azahar AOT, with Windows x64, Linux x64 and macOS arm64 host archives. The rest of this page describes the current source tree. [Preview.6](qualification/0.1.0-preview.6/) is a qualification draft. A development run proves only the tested configuration.

| Area | Available in this checkout | Verification boundary |
| --- | --- | --- |
| Dart programs | ARMv6K AOT snapshots, on-console JIT and package tests | AOT runs in Azahar and on hardware. JIT requires a physical Luma3DS console. |
| Build tools | `compile`, `compile exe`, `compile kernel`, `run`, `test`, `create`, `ffigen` and host Dart commands | [User guide](user-guide.md) covers target selection, package resolution, definitions and application arguments. |
| Core and async | Collections, regular expressions, Unicode, timers, zones, streams, weak references and finalizers | The inventory below describes library availability. Individual upstream tests have separate results. |
| Numeric operations | ARMv6K software helpers for subnormals and rounding, typed data, SIMD lanes, 64-bit integers and BigInt | Native probes and focused target regressions cover selected operands. |
| Files and stdio | SD card, read-only RomFS, temporary directories, random access, compression, host stdin, stdout, stderr and exit codes | File locking is a single-process no-op. FAT and OS restrictions are listed below. |
| Networking | IPv4 TCP and UDP, DNS, HTTP, WebSocket, compression, TLS with bundled roots and custom certificates | A development console ran an HTTPS client, two isolate workers and a shelf server contacted by the PC in both modes. |
| Isolates | `spawn`, `run`, `exit`, ports, transferables, pause, resume, kill and error/exit listeners | Separate local kernels in JIT need a device run. Compiling source at runtime is unavailable. |
| Native packages | FFIgen, C/C++ sources, build hooks, static FFI, the Dart API DL, callbacks, shared objects and platform channels | Hardware development runs loaded SQLite through a hook and exercised callbacks. Thread-local storage in loaded objects is unsupported. |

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

| Library | Status | Failure mode | Notes |
| --- | --- | --- | --- |
| `dart:async` | Supported | none | Futures, Streams, `runZonedGuarded`, microtasks, and CTR event-handler timers |
| `dart:cli` | Supported | none | Empty deprecated post-Dart-3.4 stub library |
| `dart:collection` | Supported | none | Full pure-Dart collection library |
| `dart:concurrent` | Out of scope | import-time | Gated upstream behind `--experimental-shared-data` (disabled by default) |
| `dart:convert` | Supported | none | JSON, UTF-8 (including `allowMalformed`), Base64, ASCII, Latin1 |
| `dart:core` | Supported | none | 64-bit ints, `BigInt`, `RegExp`, `Uri`, `DateTime` with local clock interpreted as UTC (zero offset), monotonic `Stopwatch` using system ticks, `Expando`, `WeakReference`, `Finalizer` |
| `dart:developer` | Partial | call-time | `log`, `Timeline`, `inspect`, `debugger(when: false)` accepted. The experimental `NativeRuntime.writeHeapSnapshotToFile` writes to SD. VM service APIs return no-service defaults (`Service.getInfo().serverUri == null`) |
| `dart:ffi` | Partial | call-time | Static `@Native`, `DynamicLibrary.process`/`executable`, `dart_api_dl`, `NativeFinalizer` everywhere; `DynamicLibrary.open` & `NativeCallable` require Luma3DS (catchable error on Azahar) |
| `dart:io` | Partial | call-time | Files, directories, RomFS, zlib/gzip, stdio, `Platform`, `exit`, RSS, IPv4 TCP/UDP/multicast/sync sockets, DNS, HTTP, WebSocket, BoringSSL TLS; see unsupported table below |
| `dart:isolate` | Partial | call-time | Up to 32 live children across groups. Only JIT can load a separate, self-contained kernel from a local file. |
| `dart:math` | Supported | none | `Random`, `Random.secure()` (`ps:ps`), IEEE-754 double math via CTR soft-math bridge |
| `dart:mirrors` | Unsupported by design | import-time | Unavailable in AOT and not shipped on CTR |
| `dart:nativewrappers` | Supported | none | VM native field wrapper base classes |
| `dart:typed_data` | Supported | none | Little/big endian and unaligned `ByteData`, typed views, `Float32x4`/`Int32x4`/`Float64x2` |
| `dart:vmservice_io` | Unsupported by design | call-time | No VM service isolate on CTR |
| `dart:html`, `dart:html_common`, `dart:indexed_db`, `dart:js`, `dart:js_interop`, `dart:js_interop_unsafe`, `dart:js_util`, `dart:svg`, `dart:web_audio`, `dart:web_gl` | Unsupported by design | import-time | Browser / JavaScript-only libraries |

## Enforced CTR resource limits

The launcher (`runtime/ctr/source/resource_limits.h` and `main.cc`) derives and
enforces deterministic resource limits before `Dart_Initialize` so exhaustion
surfaces as a catchable Dart exception rather than an unhandled OS abort:

| Resource | Enforced limit | Exhaustion behavior |
| --- | --- | --- |
| Dart old-gen heap (`--old_gen_heap_size`) | Computed from available C heap (`fake_heap_end - fake_heap_start - mallinfo().uordblks`) reserving two semi-spaces and 20 MiB (AOT) / 28 MiB (JIT) native headroom; clamped to `8–24 MiB` (fallback `24 MiB` AOT / `20 MiB` JIT). With 70 MiB available, the JIT budget is 24 MiB | Catchable `OutOfMemoryError`; clearing references allows clean recovery (`test/programs/limits.dart`) |
| Dart new-gen semi-space (`--new_gen_semi_max_size`) | `4 MiB` per semi-space when available C heap >= `48 MiB`, `2 MiB` otherwise | Bounded scavenger footprint (`4–8 MiB` backing) |
| Concurrent live child isolates | `32` (`ctr::kMaxLiveChildIsolates`) | Catchable `IsolateSpawnException`; slots release as children exit |
| Horizon OS threads | The test console reported a quota of 32. The runtime uses a bounded worker pool, event handler, reaper, mutator timer and optional keepalive. | Same-group isolates share workers. The system reports this quota for the resource group, which includes non-Dart threads. |
| Loaded `.so` shared object size | `16 MiB` (`DynamicLibraryLoader::kMaxSharedObjectBytes`, checked at build time and runtime) | Build-time `FormatException` / runtime `ArgumentError` |
| `dartbrew_channels` message size | `4 MiB` (`DARTBREW_MAX_MESSAGE_BYTES`), channel name `<= 256` UTF-8 bytes | Rejected with `false` / `0` without native crash |

### Measurements on a development console

These are observations from the [resource probe](../test/programs/resource_probe)
before the scheduler timer was added. They describe one build, program and
console. The process memory counter includes reserved memory. It does not
measure live Dart objects. The retained column counts the payload kept in
Dart when allocation failed. The thread counts cover the resource group and include threads outside the Dart VM.

| Mode | Process bytes at start | Peak sampled bytes with 32 children | Retained bytes at allocation failure | Threads at start / with children |
| --- | ---: | ---: | ---: | ---: |
| AOT | 130,084,864 | 130,105,344 | 23,592,960 | 8 / 12 |
| JIT | 130,093,056 | 130,109,440 | 15,990,784 | 9 / 13 |

Both modes caught the allocation failure, rejected the 33rd child and
recovered. Repeat the probe on the assembled SDK before using these numbers
for a release. Lower heap limits requested by a test must also fit the
budget available at launch.

## Unsupported APIs and failure shapes

The [unsupported API tests](../test/programs/unsupported_apis.dart) and [native interop tests](../test/programs/ffi_interop/bin/main.dart) check these failure paths.

| API | Error type | Reason |
| --- | --- | --- |
| `Process.run`, `Process.start` | `ProcessException` | Horizon OS has no child process spawning |
| `Process.killPid` | returns `false` | Horizon OS has no child process spawning |
| `ProcessSignal.watch` | `SignalException` / `UnsupportedError` | Horizon OS has no POSIX process signals |
| `ResourceHandle.fromReadPipe`, `ResourceHandle.fromWritePipe` | `UnsupportedError` naming the factory | `Pipe.create` and `Pipe.createSync` use local byte streams. They have no descriptors to transfer to another process. |
| `Link.*` | `FileSystemException` | CTR FAT32 SD card has no symbolic links |
| `FileSystemEntity.watch` / `Directory.watch` | `FileSystemException` / `UnsupportedError` | Horizon OS has no kernel filesystem watch API |
| `File.setLastModified` / `setLastAccessed` (`*Sync`) | `FileSystemException` (`ENOSYS`) | Horizon OS `FSUSER` / devkitARM does not implement `utimes` (reading `lastModifiedSync` works) |
| `Isolate.spawnUri` in AOT or with missing files, source code or remote URIs | `IsolateSpawnException` or `UnsupportedError` | AOT uses its linked program. JIT needs a readable local kernel built with the matching SDK. |
| `Isolate.resolvePackageUri` (`*Sync`) | `UnsupportedError` (AOT) / `null` (JIT) | CTR ships linked images without runtime package config files |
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
`--tags`, `--exclude-tags`, `--timeout`, `--fail-fast`, `--run-skipped`,
`--[no-]chain-stack-traces`, `--test-randomize-ordering-seed`,
`dart_test.yaml`, per-suite `?name=`/`?plain-name=`/`?full-name=` path
queries, and `compact` / `expanded` / `failures-only` / `silent` / `json`
reporters.

## Reproducibility and evidence

The [source manifest](../toolchain/versions.json) pins the SDK and dependency patches. [Target settings](../toolchain/target-ctr.json) define the ABI. A clean materialization replays the queue. `bootstrap.py verify` checks the resulting checkout.
The host checks the journal identity, expected output, cleanup and terminal
status for each run.

No throughput, frame-rate, battery-life, or elapsed-time guarantee is claimed.
Multicore cache visibility and physical hardware qualification for the newly
added runtime, networking, interop, and limit suites remain to be recorded in
the next preview qualification manifest.
