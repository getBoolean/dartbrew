# Current Dart CTR support

Preview.5 covers nine programs in AOT and JIT on a physical New 3DS-family
console and in AOT on Azahar 2126.2. The host SDK archives were tested on
Windows x64, Linux x64 and macOS arm64.
[Preview.5 qualification results](qualification/0.1.0-preview.5/results.json)

| Area | Current evidence | Remaining boundary |
| --- | --- | --- |
| Native AOT | Curated programs, isolates, sockets/TLS, native interop, library audit, resource limits, and unsupported-API fixtures verified in Azahar AOT (`--enable-asserts` supported) | Physical console qualification pending for post-preview.5 features |
| On-device JIT | Preview.5 baseline programs pass on New 3DS | Physical console qualification pending for post-preview.5 features |
| CLI packaging | Each extracted preview.5 SDK passed seven integration checks, including AOT and JIT builds; 1:1 official `dart` CLI surface across `compile [exe]`, `run`, `test`, `create`, `ffigen`, and passthrough | Gatekeeper rejected the quarantined CLI on macOS 27.0. [Native SDK](ctr-native-sdk.md) |
| Core language and collections | 64-bit integer shifts/BigInt, RegExp, Uri, DateTime UTC/local, monotonic `Stopwatch`, `Expando`/`WeakReference`/`Finalizer`, `-D` defines, and batched upstream SDK conformance runner (`run_conformance` + `test/conformance/ctr.status`) | Broader upstream suite execution and hardware matrix qualification |
| Async/timers | `runZonedGuarded`, 1 ms `Timer.periodic` ordering without microtask starvation, and `StreamController` verified on host and Azahar AOT | Long-running application soak qualification |
| Numeric semantics | Focused target tests plus software-helper/provider checks | Broader upstream/optimization-mode corpus |
| Files, compression, entropy & platform | SD FAT32 files/directories (including overwrite rename, positional `RandomAccessFile`, single-process no-op `lockSync`), `Directory.createTemp`, `GZipCodec`/`ZLibCodec`, `Random.secure()`, RomFS assets (`romfs:/`), `stdout`/`stderr` separation, `exit(n)`, `ProcessInfo.currentRss`/`maxRss`, and region-qualified `Platform.localeName` | `Link`, `FileSystemEntity.watch`, `File.setLastModified`/`setLastAccessed`, `Process.*`, and `ProcessSignal.watch` fail with catchable errors |
| Networking, HTTP, WebSocket & TLS | IPv4 TCP (`Socket`, `ServerSocket`, `RawSocket`, `RawSynchronousSocket`), UDP & IPv4 multicast (`RawDatagramSocket`), DNS (`InternetAddress.lookup`/`reverse`), `NetworkInterface.list`, `HttpClient`/`HttpServer`, `WebSocket`, and BoringSSL TLS (`SecureSocket`, `SecureServerSocket`, `SecurityContext` with pinned Mozilla CA root store) | IPv4-only (`AF_INET6`, IPv6 multicast, and `AF_UNIX` rejected with `SocketException`/`OSError`); physical console qualification pending |
| Public isolates | `Isolate.spawn`, `Isolate.run`, `Isolate.exit`, `SendPort`/`ReceivePort`, `TransferableTypedData`, `Capability` pause/resume/kill, `onExit`/`onError`, enforced 32 live child-isolate cap (`IsolateSpawnException`), and catchable `IsolateSpawnException` for `Isolate.spawnUri` | Cooperative core-0 scheduling; `Isolate.spawnUri` unsupported by design |
| FFI/native packages | Static `@Native`, `DynamicLibrary.process()`/`executable()`, project C/C++ builds (`dartbrew.native`), `exports.S` symbol table, `dart_api_dl` (`Dart_PostCObject_DL` from native threads), `package:hooks` v2 code assets (`ctr-cc-wrapper` + ARMv6K ELF audit), `packages/dartbrew_channels` (`StandardMessageCodec` / `MethodChannel` / `BasicMessageChannel`), `dartbrew ffigen`, and production ELF32 ARMv6K `.so` runtime loader (`DynamicLibrary.open`) | `NativeCallable` callbacks and `DynamicLibrary.open` require Luma3DS executable memory (catchable error on Azahar); TLS in loaded `.so`s deferred; physical console qualification pending |
| Resource limits | Launcher enforces C-heap-derived `--old_gen_heap_size` and `--new_gen_semi_max_size` (catchable `OutOfMemoryError` + clean recovery verified in Azahar AOT) and 32 live child-isolate cap | Physical console JIT/AOT peak-memory matrix pending |
| Flutter | Planned after universal Dart compatibility | No Flutter engine rendering or application qualification |
| Other Nintendo targets | Research scope only | Original 3DS, DS/DS Lite, Switch and Switch 2 are unqualified |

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
| `dart:core` | Supported | none | 64-bit ints, `BigInt`, `RegExp`, `Uri`, `DateTime`, monotonic `Stopwatch`, `Expando`, `WeakReference`, `Finalizer` |
| `dart:developer` | Partial | call-time | `log`, `Timeline`, `inspect`, `debugger(when: false)` accepted; VM service APIs return no-service defaults (`Service.getInfo().serverUri == null`) |
| `dart:ffi` | Partial | call-time | Static `@Native`, `DynamicLibrary.process`/`executable`, `dart_api_dl`, `NativeFinalizer` everywhere; `DynamicLibrary.open` & `NativeCallable` require Luma3DS (catchable error on Azahar) |
| `dart:io` | Partial | call-time | Files, directories, RomFS, zlib/gzip, stdio, `Platform`, `exit`, RSS, IPv4 TCP/UDP/multicast/sync sockets, DNS, HTTP, WebSocket, BoringSSL TLS; see unsupported table below |
| `dart:isolate` | Partial | call-time | Same-group isolates up to 32 live children; `Isolate.spawnUri` throws `IsolateSpawnException` |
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
| Dart old-gen heap (`--old_gen_heap_size`) | Computed from available C heap (`fake_heap_end - fake_heap_start - mallinfo().uordblks`) accounting for CTR's 2× `VirtualMemory::AllocateAligned` backing overhead and 20 MiB (AOT) / 28 MiB (JIT) native headroom; clamped to `8–36 MiB` (fallback `28 MiB` AOT / `20 MiB` JIT). On New 3DS / Azahar (~84 MiB available C heap), yields `24 MiB` old-gen (AOT) / `20 MiB` (JIT) | Catchable `OutOfMemoryError`; clearing references allows clean recovery (`test/programs/limits.dart`) |
| Dart new-gen semi-space (`--new_gen_semi_max_size`) | `4 MiB` per semi-space when available C heap >= `48 MiB`, `2 MiB` otherwise | Bounded scavenger footprint (`8–16 MiB` backing) |
| Concurrent live child isolates | `32` (`ctr::kMaxLiveChildIsolates`) | Catchable `IsolateSpawnException`; slots release as children exit |
| Horizon OS threads | Hardware allowance of ~32 threads (3 startup threads + launcher keepalive + event handler + bounded VM worker pool) | Bounded by VM worker budget and lightweight same-group isolate multiplexing |
| Loaded `.so` shared object size | `16 MiB` (`DynamicLibraryLoader::kMaxSharedObjectBytes`, checked at build time and runtime) | Build-time `FormatException` / runtime `ArgumentError` |
| `dartbrew_channels` message size | `4 MiB` (`DARTBREW_MAX_MESSAGE_BYTES`), channel name `<= 256` UTF-8 bytes | Rejected with `false` / `0` without native crash |

## Permanently unsupported APIs and failure shapes

Every permanently unsupported API is verified in `test/programs/unsupported_apis.dart`
(and Azahar-only executable-memory fallbacks in `test/programs/ffi_interop/bin/main.dart`)
to fail with a catchable Dart exception without aborting the VM:

| API | Error type | Reason |
| --- | --- | --- |
| `Process.run`, `Process.start` | `ProcessException` | Horizon OS has no child process spawning |
| `Process.killPid` | returns `false` | Horizon OS has no child process spawning |
| `ProcessSignal.watch` | `SignalException` / `UnsupportedError` | Horizon OS has no POSIX process signals |
| `Link.*` | `FileSystemException` | CTR FAT32 SD card has no symbolic links |
| `FileSystemEntity.watch` / `Directory.watch` | `FileSystemException` / `UnsupportedError` | Horizon OS has no kernel filesystem watch API |
| `File.setLastModified` / `setLastAccessed` (`*Sync`) | `FileSystemException` (`ENOSYS`) | Horizon OS `FSUSER` / devkitARM does not implement `utimes` (reading `lastModifiedSync` works) |
| `Isolate.spawnUri` | `IsolateSpawnException` | CTR ships linked AOT/JIT images without runtime source/URI isolate groups |
| `Isolate.resolvePackageUri` (`*Sync`) | `UnsupportedError` (AOT) / `null` (JIT) | CTR ships linked images without runtime package config files |
| `ServerSocket.bind` / `Socket.connect` (IPv6, Unix domain) | `SocketException` | CTR `soc:U` is IPv4-only (`AF_INET6` and `AF_UNIX` unsupported) |
| `RawDatagramSocket.joinMulticast` (IPv6) | `OSError` / `SocketException` | CTR `soc:U` supports IPv4 multicast only |
| `DynamicLibrary.open` (missing library) | `ArgumentError` | Names every searched path (or Luma3DS requirement on Azahar) |
| `DynamicLibrary.open` & `NativeCallable.*` (Azahar only) | `ArgumentError` / `UnsupportedError` | Requires Luma3DS custom SVC `0x80` for executable memory; works on physical Luma3DS consoles |

## Azahar vs. physical console

Azahar runs AOT only. The JIT VM publishes compiled code with Luma3DS's custom
cache SVC; Azahar does not emulate it (`svcGetSystemInfo(0x10000)` fails) and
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

The source queue is pinned in `toolchain/versions.json` (`0001`–`0034`, ICU
portability patch `0010`, and BoringSSL patch `0001`); target ABI/flags are in
`toolchain/target-ctr.json`.
A fresh SDK patch replay (`bootstrap.py verify`) verifies every patch digest.
The host checks the journal identity, expected output, cleanup and terminal
status for each run.

No throughput, frame-rate, battery-life, or elapsed-time guarantee is claimed.
Multicore cache visibility and physical hardware qualification for the newly
added runtime, networking, interop, and limit suites remain to be recorded in
the next preview qualification manifest.
