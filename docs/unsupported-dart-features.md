# Unsupported Dart features on CTR

This document lists every unsupported or restricted Dart library, API, runtime
behavior, CLI command, and platform limit on the CTR (New Nintendo 3DS) target.
For what works and how it is qualified, see
[Current Dart CTR support](ctr-supported-features.md).

CTR fails deterministically: unsupported libraries are rejected at compile time
and unsupported runtime APIs throw catchable Dart exceptions or return their
documented `null`/`false` values rather than aborting the VM. Automated checks
live in
[`test/programs/unsupported_apis.dart`](../test/programs/unsupported_apis.dart),
[`test/conformance/ctr.status`](../test/conformance/ctr.status), and the
machine-checked qualified `0.1.0-preview.7` baseline in
[`test/conformance/public_api_inventory.json`](../test/conformance/public_api_inventory.json).

## 1. Unsupported libraries (compile-time rejection)

Importing these libraries fails compilation in both AOT and JIT modes.
Conditional imports (for example `if (dart.library.mirrors)`) resolve
consistently across both modes via
[`0060-ctr-library-support.patch`](../toolchain/patches/dart/0060-ctr-library-support.patch).

| Library | Status | Reason |
| --- | --- | --- |
| `dart:mirrors` | Unsupported by design | Reflection is unavailable in AOT and not shipped on CTR. |
| `dart:concurrent` | Out of scope | Gated upstream behind `--experimental-shared-data` (disabled by default). |
| `dart:html`, `dart:html_common`, `dart:indexed_db`, `dart:js`, `dart:js_interop`, `dart:js_interop_unsafe`, `dart:js_util`, `dart:svg`, `dart:web_audio`, `dart:web_gl` | Unsupported by design | Browser and JavaScript-only libraries. |

## 2. `dart:io` — processes, signals, platform, and stdio

| API | Behavior / error | Reason and workaround |
| --- | --- | --- |
| `Process.run`, `Process.runSync`, `Process.start` | Throws `ProcessException` | Horizon OS has no child process spawning. Run work in-process or via isolates. |
| `Process.killPid` | Returns `false` | Horizon OS has no child process spawning. |
| `ProcessSignal.watch` | Throws `SignalException` or `UnsupportedError` | Horizon OS has no POSIX process signals. |
| `ResourceHandle.fromReadPipe`, `ResourceHandle.fromWritePipe` | Throws `UnsupportedError` | `Pipe.create` / `Pipe.createSync` use local byte streams without transferable OS descriptors ([`0051-ctr-file-operations.patch`](../toolchain/patches/dart/0051-ctr-file-operations.patch)). |
| `Platform.environment` | Returns empty map `{}` | Horizon OS has no OS environment variables. Use `-D` compile-time definitions (`String.fromEnvironment`). |
| `Platform.localHostname` | Returns `'ctr'` | Console has no network hostname ([`0029-ctr-platform-stdio.patch`](../toolchain/patches/dart/0029-ctr-platform-stdio.patch)). |
| Setting environment variables (`Platform::SetEnvironmentVariable`) | Fails with `ENOSYS` | Environment variables are unsupported on Horizon OS. |
| `Stdin.echoMode`, `Stdin.echoNewlineMode`, `Stdin.lineMode` (get/set) | Throws `StdinException` (`ENOTTY`) | Standard streams behave as redirected file streams with no terminal ([`0029-ctr-platform-stdio.patch`](../toolchain/patches/dart/0029-ctr-platform-stdio.patch)). `hasTerminal` and `supportsAnsiEscapes` are `false`. |
| `Stdout.terminalColumns`, `Stdout.terminalLines` | Throws `StdoutException` (`ENOTTY`) | No terminal window dimensions on standard streams (`supportsAnsiEscapes` is `false`). |
| `FDUtils::AvailableBytes` (`FIONREAD`) | Fails with `ENOTTY` | `libctru`'s `ioctl` supports only `FIONBIO` ([`0028-ctr-files.patch`](../toolchain/patches/dart/0028-ctr-files.patch)). |
| `exit(code)` | Unwinds immediately via VM API error | Avoids POSIX `_exit()` so the CTR launcher flushes output and records the exit code cleanly, but skips Dart `catch` and `finally` blocks ([`0029-ctr-platform-stdio.patch`](../toolchain/patches/dart/0029-ctr-platform-stdio.patch)). |

## 3. `dart:io` — filesystem and storage (`sdmc:/` and `romfs:/`)

| API / constraint | Behavior / error | Reason and workaround |
| --- | --- | --- |
| `Link.*` (symbolic links) | Throws `FileSystemException` | FAT32 SD cards and RomFS do not support symbolic links. Build-time asset, hook, and test scanning also rejects symlinks and Windows junctions. |
| `FileSystemEntity.watch`, `Directory.watch`, `File.watch` | Throws `FileSystemException` or `UnsupportedError` (`isWatchSupported == false`) | Horizon OS has no kernel filesystem watch API. |
| `File.setLastModified`, `File.setLastAccessed` (`*Sync`) | Throws `FileSystemException` (`ENOSYS`) | `FSUSER` / devkitARM does not implement `utimes`. Reading `lastModifiedSync` works on hardware; on Azahar, `FileStat.modified` and `changed` remain `2000-01-01`. |
| `RandomAccessFile.lock`, `unlock` (`*Sync`) | Single-process no-op | Horizon OS has no cross-process file locks. |
| Memory-mapped file I/O (`MappedMemory`) | Fails with `File` area error | Not supported by FAT32 / `libctru` devoptab. Read files with normal stream or buffer I/O. |
| File size, seek, and truncate `>= 4 GiB` | Rejected / capped at `4 GiB - 1` | FAT32 file-size ceiling ([`0050-ctr-file-position.patch`](../toolchain/patches/dart/0050-ctr-file-position.patch)). |
| Case-sensitive SD paths | Case-insensitive ASCII matching | FAT32 SD card behavior; `romfs:/` is case-sensitive. |
| Writing, creating, or deleting under `romfs:/` | Throws `FileSystemException` | Embedded RomFS is strictly read-only. Copy mutable files to the SD card or `Directory.systemTemp`. |

## 4. `dart:io` — networking and TLS (`soc:U`)

| API / constraint | Behavior / error | Reason and workaround |
| --- | --- | --- |
| IPv6 bind, connect, and multicast (`InternetAddressType.IPv6`) | Throws `SocketException` or `OSError` (`EAFNOSUPPORT`) | `soc:U` is IPv4-only. `InternetAddress.lookup` parses numeric IPv6 literals locally ([`0048-ctr-numeric-lookup.patch`](../toolchain/patches/dart/0048-ctr-numeric-lookup.patch)) but cannot open IPv6 sockets. |
| Unix domain sockets (`InternetAddressType.unix`) | Throws `SocketException` (`EAFNOSUPPORT`) | Unsupported by `soc:U` ([`0032-ctr-sockets.patch`](../toolchain/patches/dart/0032-ctr-sockets.patch)). |
| `reusePort: true` (`SO_REUSEPORT`) | Unsupported in `libctru` (logged and ignored) | Use `reuseAddress: true` (`SO_REUSEADDR`) where needed ([`0032-ctr-sockets.patch`](../toolchain/patches/dart/0032-ctr-sockets.patch)). |
| OS root certificate store | Unavailable (`root_certificates_unsupported.cc`) | Horizon OS exposes no system CA store ([`0033-ctr-boringssl-tls.patch`](../toolchain/patches/dart/0033-ctr-boringssl-tls.patch)). TLS uses bundled BoringSSL roots and custom `SecurityContext` certificates. |

## 5. `dart:isolate`

| API / constraint | Behavior / error | Reason and workaround |
| --- | --- | --- |
| `Isolate.spawnUri` in AOT | Throws `IsolateSpawnException` | AOT runs a linked image with no dynamic kernel loader. |
| `Isolate.spawnUri` with Dart source or remote URIs | Throws `IsolateSpawnException` or `UnsupportedError` | In JIT mode, `spawnUri` accepts readable local `file:` URIs pointing to self-contained `.dill` kernels compiled with the matching SDK via `dartbrew compile kernel` ([`0038-ctr-kernel-uri.patch`](../toolchain/patches/dart/0038-ctr-kernel-uri.patch)). `package:` and `romfs:` `.dill` URIs are also accepted in JIT when `dartbrew.bundle_package_config: true` (or `--bundle-package-config`) is enabled ([`0070-ctr-package-uri.patch`](../toolchain/patches/dart/0070-ctr-package-uri.patch)). |
| `Isolate.resolvePackageUri` (`*Sync`) | Throws `UnsupportedError` in both AOT and JIT by default | CTR apps omit runtime `package_config.json` by default, leaving the package-resolution hooks unset. Opt in with `dartbrew.bundle_package_config: true` in `pubspec.yaml` or `--bundle-package-config` to bundle a rewritten project-local `package_config.json` into `romfs:/`, enabling `Isolate.resolvePackageUri` (`*Sync`, returning `null` for unknown or invalid `package:` URIs) and JIT `package:` `Isolate.spawnUri`. Enabling it disables Split-JIT and requires bundling target assets/kernels under `romfs:/` ([`0070-ctr-package-uri.patch`](../toolchain/patches/dart/0070-ctr-package-uri.patch)). `File.fromUri`/`Directory.fromUri`/`Link.fromUri` accept `romfs:` URIs unconditionally on CTR. |
| More than 32 concurrent live child isolates | Throws `IsolateSpawnException` | Enforced across isolate groups by `ctr::kMaxLiveChildIsolates`. Slots release as children exit. |
| Killing CPU-bound isolates blocked inside native C/FFI calls | Delayed until returning to Dart | Interruption relies on VM stack-check interrupts (~3 ms); native calls must return to Dart before interruption takes effect. |

## 6. `dart:ffi`, native interop, and `package:hooks`

| Feature / constraint | Behavior / error | Reason and workaround |
| --- | --- | --- |
| `DynamicLibrary.open` and `NativeCallable.*` (`listener`, `isolateLocal`, `isolateGroupBound`) on Azahar | Throws catchable `ArgumentError` or `UnsupportedError` | Requires Luma3DS 9.0+ executable-memory cache SVCs (`0x92` / `0x94`) on physical hardware ([`0034-ctr-ffi-dynamic-library.patch`](../toolchain/patches/dart/0034-ctr-ffi-dynamic-library.patch)). Static `@Native`, `DynamicLibrary.process()`, `DynamicLibrary.executable()`, `dart_api_dl`, and `NativeFinalizer` work in both environments. |
| Non-CTR or incompatible `.so` binaries (ARMv7, NEON, host glibc prebuilts) | Build-time `FormatException` | `elf_audit.dart` permits only ARMv6K hard-float CTR ELFs compiled with devkitARM. |
| Shared objects larger than 16 MiB (or 24 MiB total) | Build-time `FormatException` / runtime `ArgumentError` | Enforced by `DynamicLibraryLoader::kMaxSharedObjectBytes` (`16 MiB` per `.so`) and `kMaxTotalSharedObjectBytes` (`24 MiB` total mapped across loaded `.so` modules). |
| `PT_TLS` (thread-local storage) inside loaded `.so` | Rejected | Not supported by CTR's dynamic loader. |
| Host glibc / system sonames in `DT_NEEDED`, or excessive chaining | Build-time `FormatException` / runtime `ArgumentError` | `DT_NEEDED` chaining across staged CTR `.so` modules **is supported** via `depends_on` (emits `-Wl,-soname,<name>`, including versioned sonames) up to `24 MiB` total mapped bytes, load depth `16` (`kMaxLoadDepth`), and `64` `DT_NEEDED` entries per module (`kMaxNeededCount`). Host/system sonames and `PT_TLS` remain rejected. |
| Unloading `.so` modules across in-process hot restarts | Not performed | Explicit `DynamicLibrary.close()` runs `.fini_array` destructors and frees pages once the reference count reaches zero ([`loader.cc`](../runtime/ctr/source/loader.cc#L1522)), but loaded `.so` modules remain resident across in-process hot restarts so static C state persists until full relaunch or process exit. |
| C++ exceptions crossing a `.so` boundary | Unsupported | Catch exceptions inside the shared library and return status codes across the C ABI. |
| Post-kernel `hook/link.dart` recorded-usages tree-shaking (`package:hooks`) | Not performed | Single-pass pre-kernel `hook/build.dart` and `hook/link.dart` (v2 code assets) are supported ([`hooks.dart`](../packages/dartbrew/lib/src/targets/ctr/hooks.dart)); `hook/link.dart` runs before `compileKernel` without post-kernel recorded-usages tree-shaking. |
| CTR C ABI differences (`-fshort-enums`, unsigned `char`, unsigned 32-bit `wchar_t`) | Layout mismatch if ignored | Generate bindings with `dartbrew ffigen` or use explicit-width integer fields. |
| `dartbrew analyze --host` on CTR-only symbols (e.g., `Abi.ctrArm`) | Analyzer reports undefined symbol | Default `dartbrew analyze` uses the bundled `ctr-sdk-lib/` CTR library overlay so CTR-only APIs resolve accurately. Passing `--host` selects the desktop host Dart SDK instead; see [Verifying a package on the target](user-guide.md#verifying-a-package-on-the-target). |

## 7. `dart:developer`, `dart:vmservice_io`, and hot reload

| Feature / constraint | Behavior / scope | Details |
| --- | --- | --- |
| VM Service in AOT, Azahar, or non-interactive runs | Disabled (`Service.getInfo().serverUri == null`) | Enabled only on physical New 3DS consoles during interactive JIT runs (`--ctr-vm-service`). |
| On-console DevTools web UI | Disabled (`_serveDevtools = false`) | DevTools assets are not shipped on the console. Use `dartbrew devtools` or press `d` during an interactive session to launch desktop DevTools via an automatic loopback `127.0.0.1` TLS-terminating proxy (`DevToolsTlsProxy`). |
| VM CPU profiler (`--profiler`), timeline recorders, and on-device Dart compilation (`kernel-service`) | Unavailable | Compilation runs on the host via `ctr-kernel`. |
| Plaintext mode (`--no-tls`) for VM Service or host output link | Unencrypted HTTP/WebSocket / TCP | Session-pinned TLS 1.2+ is **on by default** for the host output link, hybrid tests, and VM Service ([`0071-ctr-vmservice-tls.patch`](../toolchain/patches/dart/0071-ctr-vmservice-tls.patch)). Passing `--no-tls` disables encryption and should only be used on a trusted LAN. |
| Structural Dart edits during hot reload (`r`) | Rejected; prompts hot restart (`R`) | Changes such as `class` ↔ `enum` or incompatible class/signature changes require `R`. |
| `pubspec.yaml`, RomFS assets, native C/C++ sources, `hook/`, or new `@Native` exports | Rebuild required | Paired `dartbrew run --link --watch` automatically rebuilds and relaunches after a verified return to `dartbrew-link`. Non-`--link` `--watch` sessions print a rebuild-required notice instead. |

## 8. `dart:core`

| API | Behavior | Reason |
| --- | --- | --- |
| `DateTime` local timezone offset | Always zero (local clock interpreted as UTC) | No timezone database is shipped on CTR. |

## 9. CLI commands and `package:test`

| Feature | Behavior | Details |
| --- | --- | --- |
| `dartbrew build`, `install`, `installed`, `uninstall`, `migrate` | Rejected as unsupported commands | See [`passthrough.dart`](../packages/dartbrew/lib/src/commands/passthrough.dart). |
| Unsupported desktop-only `dart_test.yaml` keys (e.g., `pause_after_load`) | Ignored with warning | Supported keys are `timeout`, `include_tags`, `exclude_tags`, `names`, `plain_names`, `paths`, `reporter`, `fail_fast`, `run_skipped`, `chain_stack_traces`, `skip`, `retry`, `add_tags`, `verbose_trace`, `fold_stack_frames`, `tags` overrides, `on_platform` (matching `ctr`, `vm`, `arm`), `presets`, and `add_presets` ([`test_config.dart`](../packages/dartbrew/lib/src/commands/test_config.dart)). |

`dartbrew devtools`, direct `dartbrew <file.dart>` invocations (shorthand for
`dartbrew run <file.dart>`), and multiplexed host-proxied hybrid tests
(`spawnHybridUri`/`spawnHybridCode`, over default TLS on consoles and Azahar,
and on `--no-tls` LAN consoles with `--allow-insecure-hybrid`) are supported.

## 10. Hardware, emulator, and enforced resource limits

- **Original 3DS (O3DS) is unsupported.** A New 3DS-family console with Luma3DS 9.0+ is required.
- **Azahar supports AOT only.** `dartbrew run -d azahar` and `dartbrew test -d azahar` refuse `--mode jit` because Azahar does not emulate Luma3DS's executable-memory cache SVCs (`0x92` / `0x94`). Dynamic library loading (`DynamicLibrary.open`), `NativeCallable.*`, and the VM Service are likewise unavailable in Azahar.

| Resource | Enforced cap | Exhaustion behavior |
| --- | --- | --- |
| Dart old-gen heap (`--old_gen_heap_size`) | Clamped to `8–24 MiB` (fallback `24 MiB` AOT / `20 MiB` JIT / `16 MiB` interactive VM Service JIT) | Catchable `OutOfMemoryError` |
| Dart new-gen semi-space (`--new_gen_semi_max_size`) | `4 MiB` when available C heap `>= 48 MiB` (`64 MiB` interactive VM Service JIT), `2 MiB` otherwise | Bounded scavenger footprint |
| Concurrent live child isolates | `32` (`ctr::kMaxLiveChildIsolates`) | Catchable `IsolateSpawnException` |
| Horizon OS threads | ~`32` resource-group quota (includes non-Dart threads) | Thread creation fails once quota is reached |
| Loaded `.so` shared object size & chaining | `16 MiB` per `.so` (`kMaxSharedObjectBytes`), `24 MiB` total (`kMaxTotalSharedObjectBytes`), depth `16` (`kMaxLoadDepth`), `64` `DT_NEEDED` deps (`kMaxNeededCount`) | Build-time `FormatException` / runtime `ArgumentError` |
| `dartbrew_channels` message / channel name | `4 MiB` message, `<= 256` UTF-8 bytes channel name | Rejected (`false` / `0`) without crashing |
