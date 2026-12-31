# Deep Implementation Plan: Feasible CTR Feature Additions and Session-Pinned TLS

**Date:** 2026-12-29  
**Status:** Approved — architecture-review hardened, executing  
**Estimated time:** `~29–41.5h` active execution across 3 PRs / 10 vertical slices (implementation, verification, SDK assembly, hardware qualification, and independent reviews; excluding planning and wait time).

---

## Summary

Implements the 10 cleanly feasible capabilities identified from [unsupported-dart-features.md](../unsupported-dart-features.md) across three incremental PRs:

- **PR 1 — Phase A (`~12–16h`, Slices 1–5):** Host CLI and test-runner capabilities (zero Dart SDK rebuilds), built on shared `ManagedProcess`, `DevToolsSession`, `RunResult.returnConfirmed`, and `ProjectFileWatcher.refreshRebuildPrefixes()` foundations.
- **PR 2 — Phase B (`~3.5–5h`, Slice 6):** Dynamic loader `DT_NEEDED` chaining across staged `.so` libraries (build-time `depends_on` + `-Wl,-soname` + post-merge closure validation + lock-safe runtime loader).
- **PR 3 — Phase C–D (`~13.5–20.5h`, Slices 7–10):** CTR-aware `dartbrew analyze` (`ctr-sdk-lib/` overlay via `--sdk-path`), opt-in RomFS `package_config.json` + patch `0070` (`Isolate.resolvePackageUri` and JIT `package:` `Isolate.spawnUri`), end-to-end session-pinned TLS + patch `0071` (custom BoringSSL non-blocking `BIO_METHOD`, `ssl_mutex_`, `pointycastle` host X.509 certgen, `127.0.0.1` DevTools TLS proxy), batched SDK rebuild/assembly, docs, hardware qualification, and independent reviews.

### Non-Goals

- **Polling `FileSystemEntity.watch`:** Excluded (FAT32 SD polling is slow and battery-heavy).
- **Launch-injected `Platform.environment` and timezone offsets:** Excluded (do not apply to standalone installed `.3dsx` apps).
- **Hard platform / upstream limits:** Browser/JS libraries, child processes, POSIX signals, transferable pipe FDs, FAT32/RomFS limits, `FSUSER` `utimes`, IPv6, `AF_UNIX`, `SO_REUSEPORT`, `FIONREAD`, OS CA store, AOT `Isolate.spawnUri`, native C/FFI blocking `Isolate.kill`, O3DS, Azahar JIT/Luma SVCs, `PT_TLS`, cross-`.so` C++ exceptions, and `--profiler` remain out of scope.
- **Unrelated repo state:** `test/projects/flutter_channels/` (untracked WIP) and the qualified `0.1.0-preview.7` baseline `test/conformance/public_api_inventory.json` remain untouched until an explicit release bump.

### Branch Hygiene

The working tree (`feat/milestone-2-hot-reload`) holds uncommitted Milestone 2 changes plus README, docs, and icon updates. Keep Milestone 2 intact and stack PR 1–3 cleanly.

### Load-Bearing Codebase Constraints

- Bundled `host-dart` ships `bin/resources/devtools/`, `dart devtools [service uri]` (positional URI, not `--uri`), and `bin/snapshots/analysis_server_aot.dart.snapshot`, and `dart analyze` already supports `--sdk-path`.
- `dart devtools` spawns a detached `DDSRunner` that triggers a second `vm_service` event with `127.0.0.1`; `vm_service.cc` must guard single-emit, and the DevTools proxy must destroy active sockets on close so detached DDS exits.
- `ctr_boringssl` is compiled with `-DOPENSSL_NO_SOCK` (removing `SSL_set_fd`), and `compile_plan.dart` / `runtime/ctr/Makefile` do not currently add `-I@src@/sdk/third_party/boringssl/src/include`. `ctr::Link` therefore uses a custom non-blocking `BIO_METHOD` wrapping `send`/`recv` with `ssl_mutex_` released before `poll()`.
- Paired `--link` Rosalina argv is capped at **`1024` bytes** (`dartbrewLinkRosalinaArgBytes`), while netloader argv is capped at `3072` bytes. Launch arguments are validated against both caps (omitting redundant linked fields like `compatibility` and embedded `mode`/`fixture`/`build_id` that `report.cc` already backfills, and sharing a single `TlsSession` cert between host link and `HybridTestHost`).
- `packages/dartbrew/pubspec.yaml` lacks a direct `stream_channel` dependency and lacks an ECDSA/X.509 generator; Slice 9 adds `pointycastle` (BSD-3) with `release/licenses/pointycastle.LICENSE` and a minimal deterministic DER X.509 v3 encoder.
- `DynamicLibraryLoader::Unload` ([loader.cc](../../runtime/ctr/source/loader.cc)) runs `.fini_array` destructors and frees mapped pages when `ref_count` drops to zero; modules stay resident only across in-process hot restarts (documented accurately at [unsupported-dart-features.md](../unsupported-dart-features.md#L87)).

### Locked Decisions

1. **`dart_test.yaml` `on_platform` selector tokens (Slice 2):** Match `{'ctr', 'vm', 'arm'}` only (never `'linux'` or `'posix'`).
2. **RomFS `package_config.json` bundling (Slice 8):** Opt-in via `dartbrew.bundle_package_config: true` in `pubspec.yaml` or `--bundle-package-config`, off by default.
3. **Session-pinned TLS default (Slice 9):** Enabled by default for connected runs (host output link, VM Service, and `HybridTestHost`), paired with an automatic `127.0.0.1` TLS-terminating DevTools proxy; `--no-tls` opt-out only.
4. **`dartbrew run --link --watch` auto-rebuild (Slice 4):** Always enabled whenever both `--link` and `--watch` are set, with **no opt-out flag** (manual `r`/`R` stays on plain `dartbrew run` without `--watch`).
5. **Direct `dartbrew <file.dart>` shorthand (Slice 1):** Rewrite `[global..., '<entry>.dart', ...rest]` -> `[global..., 'run', '<entry>.dart', ...rest]`.
6. **PR cadence:** 3 PRs — PR 1 (Slices 1–5), PR 2 (Slice 6), PR 3 (Slices 7–10).
7. **Host X.509 certgen dependency (Slice 9):** Pure-Dart `pointycastle` (BSD-3) + `release/licenses/pointycastle.LICENSE` + compact deterministic DER X.509 v3 encoder.
8. **Plaintext LAN `HybridTestHost` gate in PR 1 (Slice 5):** Loopback (`-d azahar`) allowed by default; require `--allow-insecure-hybrid` on plaintext LAN consoles until PR 3 Slice 9 turns on TLS.
9. **`dartbrew devtools` with zero URI args (Slice 1):** Launch DevTools home screen (matching stock `dart devtools`), not exit `64`.
10. **`DT_NEEDED` scope (Slice 6):** Add optional `depends_on: [libbase.so]` on `dartbrew.native.shared_libraries` (with `-Wl,-soname` + topological linking), allow versioned sonames (`libfoo.so.1`) alongside `*.so`, and resolve `DynamicLibrary.open('liba.so').lookup('sym')` across transitive `DT_NEEDED` (POSIX `dlsym` semantics).
11. **`File.fromUri` / `Directory.fromUri` with `romfs:` URIs (Slice 8):** Patch CTR `sdk/lib/io/{file,directory}.dart` in `0070`.
12. **Azahar default TLS transport (Slice 9):** TLS **on** by default for Azahar loopback too (`--no-tls` opt-out).
13. **Slice 7 `ctr-sdk-lib/` packaging:** Ship patched checkout's consistent `sdk/lib/` (excluding browser-only dirs) + CTR-filtered `libraries.dart` (omitting `'mirrors'`/`'concurrent'`) + generated `3.14.0-315.3.beta` version, invoked via sealed `host-dart/bin/dart analyze --sdk-path=<cached-overlay>`.

---

## Overview Table

| PR | Slice | Estimate | Summary | Depends on |
| --- | --- | --- | --- | --- |
| PR 1 | 1 | `1.5–2h` | `ManagedProcess`, `DevToolsSession`, `dartbrew devtools`, `d` hotkey, direct `<file.dart>` shorthand | Pass 1 foundations |
| PR 1 | 2 | `2–2.5h` | Full `dart_test.yaml` (`tags`, `presets`, `add_presets`, `--preset`, `on_platform`, `skip`, `retry`, `fold_stack_frames`) + `dartbrew.retry` | none (parallel with 1 & 3) |
| PR 1 | 3 | `2.5–3.5h` | `package:hooks` `hook/link.dart` single-pass linking before `compileKernel` & `hasHooks` | none (parallel with 1 & 2) |
| PR 1 | 4 | `2.5–3h` | `WatchSupervisor` auto rebuild + relaunch under `dartbrew run --link --watch` (no opt-out) | Slice 1 + `RunResult.returnConfirmed` + `refreshRebuildPrefixes()` |
| PR 1 | 5 | `3.5–5h` | Multiplexed `HybridTestHost` (`spawnHybridUri` & `spawnHybridCode`) + `--allow-insecure-hybrid` gate | Slice 2 + `ManagedProcess` |
| PR 2 | 6 | `3.5–5h` | Dynamic loader `DT_NEEDED` chaining (`depends_on`, `-Wl,-soname`, versioned sonames, lock-safe BFS) | Slice 3 |
| PR 3 | 7 | `2–2.5h` | CTR-aware `dartbrew analyze` (`ctr-sdk-lib/` + `--sdk-path`) | Slice 1 |
| PR 3 | 8 | `2.5–4h` | Opt-in RomFS `package_config.json`, `VMLibraryHooks`, `romfs:` `File`/`Directory.fromUri`, `0070` | Slice 3 |
| PR 3 | 9 | `5–8h` | End-to-end session-pinned TLS (`pointycastle`, custom BoringSSL `BIO_METHOD`, `0071`, `devtools_proxy`) | Slices 1, 5, 8 |
| PR 3 | 10 | `4–6h` | Docs update, batched SDK rebuild/assembly, physical New 3DS qualification & reviews | Slices 1–9 |

---

## PR 1 — Phase A: Host CLI & Test Runner (`~12–16h`, Zero SDK Rebuilds)

### Shared Foundations (Pass 1, Sequential Before Slices 1–5)

- **Owned files:**
  - Modify [tool_group.dart](../../packages/dartbrew/lib/src/process/tool_group.dart), [device.dart](../../packages/dartbrew/lib/src/device/device.dart), and [project_file_watcher.dart](../../packages/dartbrew/lib/src/hot_reload/project_file_watcher.dart).
  - Create `packages/dartbrew/lib/src/process/managed_process.dart` and `packages/dartbrew/lib/src/hot_reload/devtools_session.dart`.
  - Add/update tests: `packages/dartbrew/test/process/managed_process_test.dart`, `packages/dartbrew/test/hot_reload/devtools_session_test.dart`, `packages/dartbrew/test/hot_reload/project_file_watcher_test.dart`, and [device_test.dart](../../packages/dartbrew/test/device/device_test.dart).
- **Changes:**
  1. Extend `WindowsToolJob` in [tool_group.dart](../../packages/dartbrew/lib/src/process/tool_group.dart) with external PID Job Object assignment so Windows process-tree kills terminate descendants (not only parent `dart.exe`). Add `ManagedProcess` wrapping child start, graceful `SIGTERM`/Job close, bounded `SIGKILL` escalation, and guaranteed `await exitCode` cleanup on every path.
  2. Add `DevToolsSession` (`devtools_session.dart`) owning one `ManagedProcess` child running bundled `sdk.tool('dart')` with `['devtools', ...]` (positional URI, never `--uri`), supporting 0-URI home-screen launch, single-instance guard, restart-on-new-URI, and redacted error reporting.
  3. Extend `RunResult` in [device.dart](../../packages/dartbrew/lib/src/device/device.dart) with explicit `bool returnConfirmed` (default `true` for non-return-receipt devices; `false` when `device.dispose()` throws `DartbrewException` such as unconfirmed `PairedLink.waitForReturn`) and `String? cleanupError`. Preserve existing failure messaging and `onCleanupError` routing.
  4. Add `refreshRebuildPrefixes()` to [project_file_watcher.dart](../../packages/dartbrew/lib/src/hot_reload/project_file_watcher.dart) so `pubspec.yaml` edits dynamically update watched `dartbrew.assets` and `dartbrew.native` prefixes.

---

### Slice 1 — Host `dartbrew devtools`, `d` Hotkey, and Direct `dartbrew <file.dart>` (`~1.5–2h`)

- **Owned files:**
  - Create `packages/dartbrew/lib/src/commands/devtools.dart`.
  - Modify [passthrough.dart](../../packages/dartbrew/lib/src/commands/passthrough.dart), [cli.dart](../../packages/dartbrew/lib/src/cli.dart), [attach.dart](../../packages/dartbrew/lib/src/commands/attach.dart), [terminal_key_controller.dart](../../packages/dartbrew/lib/src/hot_reload/terminal_key_controller.dart), and [hot_reload_session.dart](../../packages/dartbrew/lib/src/hot_reload/hot_reload_session.dart).
  - Tests: `packages/dartbrew/test/commands/devtools_test.dart`, [passthrough_test.dart](../../packages/dartbrew/test/commands/passthrough_test.dart), [logs_and_attach_test.dart](../../packages/dartbrew/test/commands/logs_and_attach_test.dart), and [hot_reload_session_test.dart](../../packages/dartbrew/test/hot_reload/hot_reload_session_test.dart).
- **Changes:**
  1. Remove `'devtools'` from `unsupportedNames` in [passthrough.dart](../../packages/dartbrew/lib/src/commands/passthrough.dart). Implement `devtoolsCommand()` delegating to `DevToolsSession`:
     - Accepts zero URI args (launches DevTools home screen, matching stock `dart devtools`), `--uri <uri>`, or one positional VM Service URI (rejecting both with exit `64`).
     - Validates URIs via `VmServiceUri.parse` and passes the URI **positionally** to bundled `dart devtools` (never `--uri`).
     - Forwards `--host`, `--port`, `--[no-]launch-browser`, `--machine`, and `--dtd-uri`.
  2. Always pass `sdkDirectory(args, globalResults)` from [attach.dart](../../packages/dartbrew/lib/src/commands/attach.dart) even for log-only attach so the `d` hotkey can launch DevTools.
  3. Add `TerminalAction.openDevTools` mapped to lowercase `d` in [terminal_key_controller.dart](../../packages/dartbrew/lib/src/hot_reload/terminal_key_controller.dart) and inject `DevToolsSession` into [hot_reload_session.dart](../../packages/dartbrew/lib/src/hot_reload/hot_reload_session.dart), updating the legend (`r reload | R restart | d devtools | q quit | c clear | h help`) and tearing down `ManagedProcess` cleanly on `q`/exit/`Ctrl-C` unless borrowed by `WatchSupervisor`.
  4. Replace `unsupportedInvocationMessage` in [passthrough.dart](../../packages/dartbrew/lib/src/commands/passthrough.dart) and [cli.dart](../../packages/dartbrew/lib/src/cli.dart) with `rewriteDirectFileInvocation(List<String> arguments)`: skip leading `--sdk <path>` / `--sdk=<path>` pairs and rewrite `[global..., '<entry>.dart', ...rest]` -> `[global..., 'run', '<entry>.dart', ...rest]`.
- **Invariants:** Preserve `dartbrew --version`, `dartbrew help devtools`, trailing app args after `<entry>.dart`, exit `64` on unknown commands, no duplicate DevTools spawns on repeated `d`, and redacted VM Service auth tokens on every error path.

---

### Slice 2 — Full `dart_test.yaml` Support (`~2–2.5h`, parallel-safe with Slices 1 & 3)

- **Owned files:**
  - Modify [test_config.dart](../../packages/dartbrew/lib/src/commands/test_config.dart), [test.dart](../../packages/dartbrew/lib/src/commands/test.dart), [test_entrypoint.dart](../../packages/dartbrew/lib/src/targets/ctr/test_entrypoint.dart), `packages/dartbrew/lib/src/test_runner/events.dart`, and `packages/dartbrew/lib/src/test_runner/reporter.dart`.
  - Tests: [test_command_test.dart](../../packages/dartbrew/test/commands/test_command_test.dart), `packages/dartbrew/test/test_runner/test_reporter_test.dart`, and `packages/dartbrew/test/targets/ctr/test_entrypoint_test.dart`.
- **Changes:**
  1. Expand `DartTestConfig` and `loadDartTestConfig` in [test_config.dart](../../packages/dartbrew/lib/src/commands/test_config.dart):
     - `tags`: tag selector -> override block (`timeout`, `skip`, `retry`, `add_tags`, `verbose_trace`, `chain_stack_traces`, `fold_stack_frames`), validating tag names with `anchoredHyphenatedIdentifier`.
     - `presets`: preset name -> override block, supporting recursive **`add_presets`** list inheritance (standard `dart_test.yaml` key, cycle-checked with `FormatException`).
     - `on_platform`: `boolean_selector` expression -> override block evaluated against **`{'ctr', 'vm', 'arm'}`** only (never `'linux'` or `'posix'`).
     - `skip` (`bool` or `String`), `retry` (non-negative `int`), `add_tags` (`String` or `List<String>`), `verbose_trace` (`bool`), and `fold_stack_frames` (`{except: [...]}` or `{only: [...]}`; reject both in one block).
  2. Add repeatable `--preset` / `-P` in [test.dart](../../packages/dartbrew/lib/src/commands/test.dart); fail loudly with `UsageException` (exit `64`) on unknown preset names.
  3. Apply correct precedence: `yamlBase -> on_platform (declaration order) -> active presets (CLI order, depth-first add_presets) -> CLI flags`, and inside generated `dartbrew_test.dart` layer **`yamlBase -> yamlTags -> testMetadata`** so base config never clobbers tag overrides or explicit test metadata.
  4. Reuse `test_api`'s exported `StackTraceFormatter` for `fold_stack_frames` instead of hand-rolling frame filtering.
  5. Emit a device-only `dartbrew.retry` event from `live.onStateChange` re-entering `Status.running` in `test_entrypoint.dart`; clear `pendingErrors` for that test ID in `reporter.dart` on `dartbrew.retry` while preserving the existing duplicate-error failure behavior (`test_reporter_test.dart:762`).
- **Invariants:** Preserve YAML hardening (`validateSafeYamlSource`, no anchors/aliases, byte ceilings, symlink rejection, max nesting depth `<= 8`), and keep warnings for unsupported desktop-only keys.

---

### Slice 3 — `package:hooks` `hook/link.dart` Support (`~2.5–3.5h`, parallel-safe with Slices 1 & 2)

- **Owned files:**
  - Modify [hooks.dart](../../packages/dartbrew/lib/src/targets/ctr/hooks.dart), [pipeline.dart](../../packages/dartbrew/lib/src/targets/ctr/pipeline.dart), and [build_cache.dart](../../packages/dartbrew/lib/src/targets/ctr/build_cache.dart).
  - Tests: [build_cache_test.dart](../../packages/dartbrew/test/targets/ctr/build_cache_test.dart) and new `packages/dartbrew/test/targets/ctr/hooks_link_test.dart` (plus Azahar AOT fixture).
- **Changes:**
  1. Discover both `hook/build.dart` and `hook/link.dart` per package in [hooks.dart](../../packages/dartbrew/lib/src/targets/ctr/hooks.dart) (rejecting symlinks/junctions at `hook/`, `hook/build.dart`, `hook/link.dart`).
  2. Set `config.linking_enabled: true` in `BuildInput` whenever any package declares `hook/link.dart`.
  3. Parse `assets_for_linking` (all asset types, not only `code_assets/code`) from build hook `output.json`; reject unknown target packages or packages without `hook/link.dart`; check `output['status'] == 'failure'` explicitly.
  4. Run `hook/link.dart` **before `compileKernel`** in a single pass (`hook/build.dart` -> `hook/link.dart` -> final `native_assets.yaml` -> `compileKernel`) so both `gen_snapshot` and JIT observe the linked assets:
     - Speak `hooks 2.2.0` `LinkInput` schema (omit `linking_enabled` from `LinkInput.config`; use `resource_identifiers` when present, not `recorded_usages_file`).
     - Include validated build-hook input asset file paths in link-hook `allowedAssetRoots`.
     - Audit every output `.a`/`.so` via `auditCtrElf`, `_validateHookAssetFile`, and `ctrMaxSharedObjectBytes`.
  5. Track `CtrHookResult.hasHooks` so tree-shaken empty outputs still disable Split-JIT (`canTrySplitJit = false`) in [pipeline.dart](../../packages/dartbrew/lib/src/targets/ctr/pipeline.dart), and track every `hook/link.dart` path and declared `dependencies` in [build_cache.dart](../../packages/dartbrew/lib/src/targets/ctr/build_cache.dart).
- **Invariants:** Update the existing `build_cache_test.dart:734` expectation from rejecting `hook/link.dart` to running it and invalidating cache on edits.

---

### Slice 4 — Auto Rebuild + Relaunch under `dartbrew run --link --watch` (`~2.5–3h`)

- **Owned files:**
  - Create `packages/dartbrew/lib/src/hot_reload/watch_supervisor.dart`.
  - Modify [hot_reload_session.dart](../../packages/dartbrew/lib/src/hot_reload/hot_reload_session.dart) and [run.dart](../../packages/dartbrew/lib/src/commands/run.dart).
  - Tests: [run_hot_reload_test.dart](../../packages/dartbrew/test/commands/run_hot_reload_test.dart), [hot_reload_session_test.dart](../../packages/dartbrew/test/hot_reload/hot_reload_session_test.dart), and new `packages/dartbrew/test/hot_reload/watch_supervisor_test.dart`.
- **Changes:**
  1. Introduce `sealed class HotReloadSessionOutcome` (`SessionExited(int exitCode)` | `RebuildRequested(List<String> files)`) in [hot_reload_session.dart](../../packages/dartbrew/lib/src/hot_reload/hot_reload_session.dart) (distinct from `vm_service_client.dart`'s `HotReloadOutcome`).
  2. Add `WatchSupervisor` (`watch_supervisor.dart`) owning across rebuild cycles:
     - **One persistent `TerminalKeyController`** (avoiding cycle-2 single-subscription `stdin` `StateError`).
     - **One persistent `ProjectFileWatcher`** calling `refreshRebuildPrefixes()` after each `pubspec.yaml` change and suppressing self-writes to `pubspec.lock` produced by `pub get` during rebuild.
     - **One shared `DevToolsSession`** updated/restarted with the new VM Service URI on relaunch.
     - **Pinned `ConsoleAt(discoveredHost)`** after the first run so `DiscoverConsole` never drifts to a second console on rebuild.
  3. Serialize rebuild transitions inside `HotReloadSession`'s operation queue so an in-flight reload/restart completes or cancels before `ext.dartbrew.exit` fires.
  4. Gate every relaunch on `RunResult.returnConfirmed == true`; if unconfirmed, abort loudly without uploading (never short-circuiting on `_remoteExitSent`).
  5. Always active whenever both `--link` and `--watch` are set (**no opt-out flag** per Locked Decision #4). Non-`--link` `--watch` keeps the rebuild-required notice. Failed rebuilds print errors and remain in watch mode so the next save retries automatically; concurrent edits during a rebuild coalesce into at most one queued follow-up rebuild.

---

### Slice 5 — Multiplexed Host-Proxied `package:test` Hybrid Tests (`~3.5–5h`)

- **Owned files:**
  - Create `packages/dartbrew/lib/src/test_runner/hybrid_host.dart`.
  - Modify `packages/dartbrew/lib/src/test_runner/classify.dart`, [device.dart](../../packages/dartbrew/lib/src/device/device.dart), [device_runner.dart](../../packages/dartbrew/lib/src/device/device_runner.dart), [netloader.dart](../../packages/dartbrew/lib/src/targets/ctr/netloader.dart), [paired_link.dart](../../packages/dartbrew/lib/src/targets/ctr/paired_link.dart), [azahar_device.dart](../../packages/dartbrew/lib/src/targets/ctr/azahar_device.dart), [test_entrypoint.dart](../../packages/dartbrew/lib/src/targets/ctr/test_entrypoint.dart), and [test.dart](../../packages/dartbrew/lib/src/commands/test.dart).
  - Tests: `packages/dartbrew/test/test_runner/hybrid_host_test.dart`, `packages/dartbrew/test/targets/ctr/test_entrypoint_test.dart`, and Azahar AOT hybrid fixture.
- **Changes:**
  1. **Multiplex on existing `hostPort` (`17491`)** (avoiding second-port firewall issues and eager connections): in [device.dart](../../packages/dartbrew/lib/src/device/device.dart), demux secondary accepted sockets (after `acceptsPeer`) whose first line matches `CTR_HYBRID_AUTH <64hex>\n` (constant-time token check, 5s deadline) into `HybridTestHost`.
  2. Resolve the exact routable host IPv4 from the upload socket (`socket.address.address` in `netloader.dart` / `paired_link.dart`; `127.0.0.1` for Azahar) instead of passing `0.0.0.0`.
  3. Pass compact hybrid arg (`--dartbrew-hybrid=<ip>:<port>:<64hex>`) and validate both Rosalina `1024`-byte (`validateRosalinaArguments`) and netloader `3072`-byte caps pre-upload (omitting redundant linked fields that `report.cc` backfills).
  4. **Lazy device connect + `suitePath` decorator:** Connect only on the first `spawn-hybrid-uri` inside `test_entrypoint.dart`, attaching `'suitePath'` via a per-suite zone decorator. Keep `stream_channel` handling strictly inside the generated test app (not adding unused direct `stream_channel` dependency to `packages/dartbrew` unless required).
  5. **Host worker isolation (`hybrid_host.dart`):**
     - Resolve relative, root-relative, `package:`, and `data:application/dart` (`<= 1 MiB`) URIs with symlink-resolved containment checks rejecting escapes outside `<project>` or package roots.
     - Emit `Uri.file(realPath)` inside the generated worker wrapper and run each worker in a `ManagedProcess` (max `16` concurrent workers, max `4 MiB` JSON frame), killing workers in `finally` on test end (`stayAlive: false`), suite end, timeout, or `Ctrl-C`.
  6. **PR 1 plaintext LAN gate:** Allow loopback (`-d azahar`) by default; require `--allow-insecure-hybrid` on plaintext LAN consoles until PR 3 Slice 9 turns on TLS.
  7. **Azahar cleanup:** Unlink `ctr-runtime-run.cfg` (which carries the ephemeral run token) inside `AzaharDevice.dispose()`.
  8. Remove `hybrid tests (spawnHybridUri and spawnHybridCode)` from `classify.dart`.

---

## PR 2 — Phase B: Dynamic Loader `DT_NEEDED` Chaining (`~3.5–5h`)

### Slice 6 — `DT_NEEDED` Chaining Across Staged `.so` Files (`~3.5–5h`)

- **Owned files:**
  - Build-time: modify [elf_audit.dart](../../packages/dartbrew/lib/src/targets/ctr/elf_audit.dart), [hooks.dart](../../packages/dartbrew/lib/src/targets/ctr/hooks.dart), `packages/dartbrew/lib/src/targets/ctr/native_sources.dart`, [symbol_table.dart](../../packages/dartbrew/lib/src/targets/ctr/symbol_table.dart), and [pipeline.dart](../../packages/dartbrew/lib/src/targets/ctr/pipeline.dart).
  - Runtime: modify [loader.h](../../runtime/ctr/source/loader.h) and [loader.cc](../../runtime/ctr/source/loader.cc).
  - Tests: `runtime/ctr/test/loader_test.cc`, [native_interop_test.dart](../../packages/dartbrew/test/targets/ctr/native_interop_test.dart).
- **Changes:**
  1. Support optional `depends_on: [libbase.so]` on `dartbrew.native.shared_libraries` (topological linking, `-Wl,-soname,<soname>` in `native_sources.dart`), and allow versioned sonames (`libfoo.so.1`) alongside `*.so` in `ctrSharedLibraryNamePattern` (still rejecting `/`, `\`, `..`, control chars).
  2. Parse `readelf -dW` (wide output) for `(NEEDED) Shared library: [...]` and reject host/glibc sonames (`libc.so*`, `libm.so*`, `libpthread.so*`, `libdl.so*`, `libgcc_s.so*`, `ld-linux*`, `libstdc++.so*`).
  3. Run post-merge `validateSharedLibraryClosure` in [pipeline.dart](../../packages/dartbrew/lib/src/targets/ctr/pipeline.dart) after combining project + hook `.so` bundles (missing companion `.so` or static cycle fails loudly).
  4. Update [symbol_table.dart](../../packages/dartbrew/lib/src/targets/ctr/symbol_table.dart) to use `nm -D` and subtract symbols defined by transitive `DT_NEEDED` companion `.so` libraries while preserving required app exports.
  5. **Runtime (`loader.h` / `loader.cc`):**
     - `kDtNeeded = 1u`, `kMaxTotalSharedObjectBytes = 24 MiB`, `kMaxLoadDepth = 16`, `kMaxNeededCount = 64`.
     - Buffer `DT_NEEDED` string offsets until `DT_STRTAB`/`DT_STRSZ` are validated; search parent `.so`'s directory first in `BuildSearchPaths`.
     - Use stack-local `active_keys` (no shared `loading_keys` race) and **never hold `mutex_` across I/O, recursive load, `.init_array`, or `.fini_array`**.
     - Unify relocation and `dlsym` lookup via `ResolveInModuleLocked` BFS over transitive `DT_NEEDED` (POSIX `dlsym` semantics; global before weak at each tier).
     - Execute iterative reverse-order ref-count release outside `mutex_` for `Unload()` (finishing `A`'s `.fini_array` before decrementing `B->ref_count`) and rollback; in `UnloadAll()`, swap `modules_` and do not chase dangling `dependencies` pointers.
- **Proof:** `make -C runtime/ctr loader-test REQUIRE_ARM_FIXTURES=1` covering diamond `A -> B, C -> D`, init/fini order, `dlsym` transitive lookup, cycle rejection, missing-dep rollback, traversal soname, out-of-bounds `DT_STRTAB`, `> 24 MiB` cap, and `UnloadAll()`; plus Dart tests in `native_interop_test.dart`.

---

## PR 3 — Phase C–D: SDK Patches, Session-Pinned TLS & Qualification (`~13.5–20.5h`, One Batched SDK Rebuild)

### Slice 7 — CTR-Aware `dartbrew analyze` (`~2–2.5h`)

- **Owned files:**
  - Modify `packages/release_tools/lib/src/runtime_build.dart` (or `toolchain/` packaging script exporting `ctr-sdk-lib/`), [sdk_assembly.dart](../../packages/release_tools/lib/src/sdk_assembly.dart), and [passthrough.dart](../../packages/dartbrew/lib/src/commands/passthrough.dart).
  - Create `packages/dartbrew/lib/src/commands/analyze.dart`.
  - Tests: `packages/dartbrew/test/commands/analyze_test.dart` and `packages/release_tools/test/sdk_assembly_test.dart`.
- **Changes:**
  1. Ship the patched checkout's consistent `sdk/lib/` (excluding browser-only dirs) plus a CTR-filtered `lib/_internal/sdk_library_metadata/lib/libraries.dart` (omitting `'mirrors'`/`'concurrent'`) and generated `3.14.0-315.3.beta` version under `ctr-sdk-lib/` in `runtime.tar.gz`.
  2. Allowlist `ctr-sdk-lib/` in [sdk_assembly.dart](../../packages/release_tools/lib/src/sdk_assembly.dart) and verify hashes in `sdk.json`.
  3. Materialize `<user-cache>/dartbrew/analyzer-sdk/<sdk_manifest_sha256>/` using `NativeSdk.asset()` + `cache_lock.dart` atomic swap (never modifying sealed SDK or symlinking `bin/dart`).
  4. Invoke sealed `host-dart/bin/dart analyze --sdk-path=<cached-overlay>` (bypassing overlay when `--host` is passed).
- **Proof:** `dartbrew analyze` passes on `Abi.ctrArm` (`exit 0`), rejects `dart:mirrors`/`dart:concurrent`, leaves `dartbrew doctor` green, and `--host` matches stock host SDK.

---

### Slice 8 — `Isolate.resolvePackageUri` & JIT `package:` `Isolate.spawnUri` (`~2.5–4h`)

- **Owned files:**
  - Modify [pipeline.dart](../../packages/dartbrew/lib/src/targets/ctr/pipeline.dart), [project_assets.dart](../../packages/dartbrew/lib/src/targets/ctr/project_assets.dart), `packages/dartbrew/lib/src/targets/ctr/project_pubspec.dart`, [build_cache.dart](../../packages/dartbrew/lib/src/targets/ctr/build_cache.dart), [embedder.cc](../../runtime/ctr/source/embedder.cc), `toolchain/native_kernel.dart`, and `toolchain/versions.json`.
  - Create `toolchain/patches/dart/0070-ctr-package-uri.patch`.
  - Tests: `packages/dartbrew/test/targets/ctr/package_config_romfs_test.dart`, `runtime/ctr/test/host_vm_test.cc`, `packages/dartbrew/test/device/host_vm_test.dart`.
- **Changes:**
  1. Opt-in via `dartbrew.bundle_package_config: true` / `--bundle-package-config`: rewrite `.dart_tool/package_config.json` into canonical, host-path-free `romfs:/.dart_tool/package_config.json` (`<= 256 KiB`, root package mapped to `rootUri: "romfs:/"` + `packageUri` matching `dartbrew.assets`), disable Split-JIT, and hash `bundlePackageConfig` into `build_cache.dart` and `pipeline.dart` `buildId`.
  2. Patch `0070-ctr-package-uri.patch`:
     - Wire `VMLibraryHooks.packageConfigUriSync` and `VMLibraryHooks.resolvePackageUriSync` (matching `isolate_patch.dart` contracts) and verify retention in `native_kernel.dart`'s `verifyRetainedHooks`.
     - Extend CTR `sdk/lib/io/file.dart` and `directory.dart` so `File.fromUri` / `Directory.fromUri` accept `romfs:` URIs.
     - Resolve `package:` URIs in JIT `Isolate.spawnUri` before canonicalizing to a local `romfs:` or `file:` path.
  3. In `embedder.cc`, configure `VMLibraryHooks` from bounded `romfs:/.dart_tool/package_config.json` in `Embedder::ConfigureIsolate()`, harden `ReadKernel()` against `..` and `\`, and support a `romfs_root` override for Linux `host_vm_test`.

---

### Slice 9 — End-to-End Session-Pinned TLS (`~5–8h`)

- **Owned files:**
  - Add `pointycastle` (BSD-3) to `packages/dartbrew/pubspec.yaml` + `release/licenses/pointycastle.LICENSE`.
  - Create `packages/dartbrew/lib/src/device/tls_session.dart` and `packages/dartbrew/lib/src/hot_reload/devtools_proxy.dart`.
  - Create `toolchain/patches/dart/0071-ctr-vmservice-tls.patch` (registered in `toolchain/versions.json`).
  - Modify [run_identity.dart](../../packages/dartbrew/lib/src/device/run_identity.dart), [device_runner.dart](../../packages/dartbrew/lib/src/device/device_runner.dart), `packages/dartbrew/lib/src/test_runner/hybrid_host.dart`, `packages/dartbrew/lib/src/targets/ctr/compile_plan.dart` (add `-I@src@/sdk/third_party/boringssl/src/include`), `runtime/ctr/Makefile`, [link.h](../../runtime/ctr/source/link.h), [link.cc](../../runtime/ctr/source/link.cc), [main.cc](../../runtime/ctr/source/main.cc), [vm_service.cc](../../runtime/ctr/source/vm_service.cc), `runtime/ctr/source/report.{h,cc}`, `packages/dartbrew/lib/src/device/verdict.dart`, [vm_service_uri.dart](../../packages/dartbrew/lib/src/hot_reload/vm_service_uri.dart), `packages/dartbrew/lib/src/hot_reload/vm_service_client.dart`, [attach.dart](../../packages/dartbrew/lib/src/commands/attach.dart), and `packages/dartbrew/lib/src/commands/devtools.dart`.
  - Tests: `tls_session_test.dart`, `devtools_proxy_test.dart`, `vm_service_client_test.dart`, `runtime/ctr/test/link_tls_test.cc` (in `sdk-host-test` / `host-vm`, guarding `vm_service.cc` certgen from `CTR_HOST_NO_DART`).
- **Changes:**
  1. **Host `TlsSession` (`tls_session.dart`):** Ephemeral in-memory ECDSA P-256 keypair + self-signed X.509 v3 cert via `pointycastle` + compact deterministic DER encoder, shared between host output link and `HybridTestHost`. Enabled by default for both LAN consoles and Azahar loopback (`--no-tls` opt-out only). Validate both Rosalina `1024`-byte and netloader `3072`-byte caps with placeholder `'0' * 64` fingerprint.
  2. **Console `ctr::Link` (`link.cc`):** Because `ctr_boringssl` is built with `-DOPENSSL_NO_SOCK`, implement a custom non-blocking `BIO_METHOD` wrapping `send`/`recv`. Use `SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER` and `ctr::Mutex ssl_mutex_` **always released before `poll()`** (with bounded handshake/write deadlines) so `WriteStdio`/`SendKeepalives` and `StdinSource::Read` cannot race or deadlock. Use `SSL_VERIFY_NONE` (tolerating 3DS RTC skew) + mandatory post-handshake `i2d_X509` + `SHA256` + `CRYPTO_memcmp` pin verification before sending any `CTR_RUNTIME` record or reading stdin; best-effort `SSL_shutdown` in `Close()`.
  3. **VM Service (`0071` + `vm_service.cc` + `verdict.dart` + `vm_service_uri.dart` + `vm_service_client.dart`):**
     - Guard `vm_service.cc` with an atomic `server_announced` single-emit flag so DDS's `127.0.0.1` `ddsUri` update does not abort `dartbrew run`.
     - Annotate `_tlsCertPem`/`_tlsKeyPem` with `@pragma('vm:entry-point', !bool.fromEnvironment('dart.vm.product'))` and remove hardcoded `http`/`ws` assumptions in `vmservice_server.dart`.
     - Carry `tls_sha256` in `report.{h,cc}` and `verdict.dart` (rejecting `https://` without pin), accept & redact `https`/`wss` in `vm_service_uri.dart`, and honor `https` WS upgrade scheme in `vm_service_client.dart`.
     - **Always use `SecurityContext(withTrustedRoots: false)`** plus constant-time DER SHA-256 verification (never default `HttpClient()`, which trusts OS CAs and bypasses `badCertificateCallback`).
     - Add `--tls-fingerprint=<64hex>` to `dartbrew attach` and `dartbrew devtools`.
  4. **Localhost DevTools TLS proxy (`devtools_proxy.dart`):** Bind strictly `127.0.0.1:0`, validate `Host`/`Origin`, rewrite/block off-loopback `Location` redirects, verify upstream `tls_sha256` + auth token, and destroy all active sockets on close so detached DDS exits cleanly.
  5. **Note:** Measure `.3dsx` size growth (`~400–800 KiB` from BoringSSL) and peak memory on New 3DS (`resource_probe`) before adjusting `resource_limits.h`.

---

### Slice 10 — Documentation, Batched SDK Assembly, Hardware Qualification & Reviews (`~4–6h`)

- Update [unsupported-dart-features.md](../unsupported-dart-features.md), [ctr-supported-features.md](../ctr-supported-features.md), [user-guide.md](../user-guide.md), and [ctr-native-sdk.md](../ctr-native-sdk.md).
- Run **one batched** precompiler build (patches `0070`–`0071`), shared `runtime.tar.gz` rebuild (with `ctr-sdk-lib/`), and SDK assembly on Linux & Windows (plus macOS arm64 at release time).
- Qualify every capability on Azahar AOT and physical New 3DS hardware (`resource_probe`, `scheduling_probe`, TLS interactive JIT + DevTools proxy, `--link --watch` auto-rebuild, `DT_NEEDED` diamond, `resolvePackageUri` + `package:` `spawnUri`).

---

## Verification

1. **Dart static checks & related tests:** `running-related-tests --files <changed>` during slices; full `packages/dartbrew` / `packages/release_tools` checks per PR (`dart format --output=none --set-exit-if-changed`, `dart analyze`, `dart test`).
2. **Native C/C++ & toolchain checks** (Docker Compose `toolchain`): `make test-toolchain` (`0001..0071`), `make test-runtime`, `make -C runtime/ctr loader-test REQUIRE_ARM_FIXTURES=1`, `make -C runtime/ctr host-vm`, `dart test test/device/host_vm_test.dart`, and `link_tls_test` under `sdk-host-test` / `host-vm`.
3. **Integrated & hardware verification:** Sealed Linux & Windows `assemble_sdk` (`doctor`, `test`, `integration`), Azahar AOT fixtures, and physical New 3DS hardware suite.
4. **Independent review gate:** `fresh-context-review` and `iterative-security-review` until zero blocking and zero security issues remain.

**Execution guardrails:** Tests-first (red -> green), verify each slice before dependent ones (combined check after parallel slices), inspect real diffs and outputs, baseline unexpected failures on merge-base, no silent shortcuts/hardcoded stubs/silent fallbacks, track measured execution time from 0 per new plan (excluding planning and user-wait time) on mid-execution pauses and completion.
