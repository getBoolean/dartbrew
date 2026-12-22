# Current Dart CTR support

Preview.5 covers nine programs in AOT and JIT on a physical New 3DS-family
console and in AOT on Azahar 2126.2. The host SDK archives were tested on
Windows x64, Linux x64 and macOS arm64.
[Preview.5 qualification results](qualification/0.1.0-preview.5/results.json)

| Area | Current evidence | Remaining boundary |
| --- | --- | --- |
| Native AOT | Nine curated programs match their expected output and exit codes on New 3DS, plus `--enable-asserts` support in AOT and JIT | Wider language/library and resource coverage |
| On-device JIT | The same nine programs match their expected output and exit codes on New 3DS | Wider optimization, lifecycle and compiler stress |
| CLI packaging | Each extracted preview.5 SDK passed seven integration checks, including AOT and JIT builds; 1:1 official `dart` CLI surface across `compile [exe]`, `run`, `test`, `create`, and passthrough | Gatekeeper rejected the quarantined CLI on macOS 27.0. [Native SDK](ctr-native-sdk.md) |
| Core language and collections | Hello, retained GC data, exception/stack, `-D` environment declarations, focused numeric checks, and batched upstream SDK conformance runner (`run_conformance` + `test/conformance/ctr.status`) | Broader upstream suite execution and hardware matrix qualification (Phases 2–5) |
| Async/timers | Curated asynchronous work completes and cleans up in both modes | Broader timer, cancellation and long-running application coverage |
| Numeric semantics | Focused target tests plus software-helper/provider checks | Broader upstream/optimization-mode corpus; not universal numeric compatibility |
| Files, compression, entropy & platform | Files, `Directory.createTemp`, `GZipCodec`/`ZLibCodec`, `Random.secure()`, RomFS assets (`romfs:/`), `stdout`/`stderr` separation, `exit(n)`, `ProcessInfo.currentRss`/`maxRss`, and region-qualified `Platform.localeName` | Links, file watching and child processes remain unsupported by design |
| Networking, HTTP, WebSocket & TLS | IPv4 TCP (`Socket`, `ServerSocket`, `RawSocket`, `RawSynchronousSocket`), UDP (`RawDatagramSocket`), DNS (`InternetAddress.lookup`/`reverse`), `NetworkInterface.list`, `HttpClient`/`HttpServer`, `WebSocket`, and BoringSSL TLS (`SecureSocket`, `SecureServerSocket`, `SecurityContext` with pinned Mozilla CA root store) | IPv4-only (`AF_INET6` and `AF_UNIX` rejected with `SocketException`); physical console qualification pending |
| Public isolates | `Isolate.spawn`, `Isolate.run`, `Isolate.exit`, `SendPort`/`ReceivePort`, `TransferableTypedData`, `Capability` pause/resume/kill, `onExit`/`onError`, concurrent fan-out (bounded to 32 live child isolates), and catchable `IsolateSpawnException` for `Isolate.spawnUri` | Cooperative core-0 scheduling pending physical hardware thread tuning; `Isolate.spawnUri` unsupported by design |
| FFI/native packages | Static `@Native`, `DynamicLibrary.process()`/`executable()`, project C/C++ builds (`dartbrew.native`), `exports.S` symbol table, `dart_api_dl` (`Dart_PostCObject_DL` from native threads), `package:hooks` v2 code assets (`ctr-cc-wrapper` + ARMv6K ELF audit), `packages/dartbrew_channels` (`StandardMessageCodec` / `MethodChannel` / `BasicMessageChannel`), `dartbrew ffigen`, and production ELF32 ARMv6K `.so` runtime loader (`DynamicLibrary.open`) | `NativeCallable` callbacks and `DynamicLibrary.open` require Luma3DS executable memory (catchable error on Azahar); TLS in loaded `.so`s deferred; physical console qualification pending |
| Flutter | Planned after universal Dart compatibility | No Flutter engine rendering or application qualification |
| Other Nintendo targets | Research scope only | Original 3DS, DS/DS Lite, Switch and Switch 2 are unqualified |

## `dart:io` and runtime behavior on CTR

The runtime links the SDK's own `dart:io` layer ported to CTR (SDK patch queue
`0001`–`0034` plus BoringSSL portability patch `0001` in
`toolchain/versions.json`), so `dart:io` calls execute real platform code.
Areas not supported by design fail with standard Dart I/O exceptions rather
than aborting the VM.

- **Supported today:** files, directories, `Directory.createTemp`, `GZipCodec`
  / `ZLibCodec` (`dart:io` zlib), `Random.secure()` (via `ps:ps`
  `PS_GenerateRandomBytes`), embedded RomFS assets (`romfs:/`), `stdin` /
  `stdout` / `stderr` streaming with separate `stdout`/`stderr` channel
  routing, `exit(n)`, `ProcessInfo.currentRss` / `maxRss`, region-qualified
  `Platform.localeName`, timers on the `dart:io` event handler, `Uri.base`
  (`file:///`), public same-group isolates (`Isolate.spawn`, `Isolate.run`,
  `Isolate.exit`, `TransferableTypedData`, `Capability` pause/resume/kill,
  `onExit`/`onError`, up to 32 concurrent live child isolates), IPv4 TCP/UDP/sync
  sockets (`Socket`, `ServerSocket`, `RawSocket`, `RawDatagramSocket`,
  `RawSynchronousSocket`), DNS (`InternetAddress.lookup`/`reverse`),
  `NetworkInterface.list`, `HttpClient`/`HttpServer`, `WebSocket`, BoringSSL
  TLS (`SecureSocket`, `SecureServerSocket`, `SecurityContext` with a pinned
  Mozilla CA root certificate store), and native interop (project C/C++ builds
  via `dartbrew.native`, `@Native`, `DynamicLibrary.process()` /
  `executable()`, `dart_api_dl` `Dart_PostCObject_DL`, `package:hooks` v2 code
  assets, Flutter-compatible `dartbrew_channels`, `dartbrew ffigen`, and
  runtime ELF32 `.so` loading via `DynamicLibrary.open` plus `NativeCallable`
  callbacks on Luma3DS hardware).
- **Unsupported by design or Azahar-only limits:**
  - IPv6 (`AF_INET6`) and Unix domain (`AF_UNIX`) sockets (`SocketException` —
    `soc:U` is IPv4-only).
  - `DynamicLibrary.open` and `NativeCallable` callbacks on Azahar (`ArgumentError`
    / `UnsupportedError` naming Luma3DS — executable memory requires Luma3DS
    custom SVC `0x80`; works on physical Luma3DS consoles).
  - `Isolate.spawnUri` (`IsolateSpawnException` — CTR ships linked images
    without runtime source/URI isolate groups).
  - Subprocess spawning (`Process.run` / `Process.start` — CTR has no child
    processes).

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

The source queue is pinned in `toolchain/versions.json`; target ABI/flags are in
`toolchain/target-ctr.json`. A fresh SDK patch replay passed during consolidation.
The host checks the journal identity, expected output, cleanup and terminal
status for each run.

No throughput, frame-rate, battery-life, elapsed-time or peak-memory guarantee
has been measured. A diagnostic GC run observed a 32-thread resource allowance
and three startup threads on the owner's setup. The VM's normal global worker
budget is four; blocking compensation can exceed it, so this is not a strict
process-wide thread cap. Exact firmware/Luma/Homebrew Launcher versions remain
unrecorded.

The memory-region protection and input-ownership fixes are preserved as SDK
patches and launcher sources with their focused checks. Prior failed protection
and GC attempts were failures; later passing runs do not turn those attempts
into successes. Multicore cache visibility and larger concurrency and
memory/lifecycle workloads still need qualification.

Universal Dart compatibility is the active implementation roadmap. Programs
remain subject to actual hardware resources and native dependency availability.
