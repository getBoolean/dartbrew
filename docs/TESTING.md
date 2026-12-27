# Testing Philosophy

dartbrew favors a **vertical-slice, integration-first ("Testing Trophy")** approach across `packages/dartbrew`, `packages/dartbrew_channels`, `packages/release_tools`, `runtime/ctr`, and `apps/dartbrew_link`.

The goal is high-signal tests that catch real regressions at subsystem seams without slowing down refactors or feature work.

## Core principles

1. **Test whole journeys across real subsystems.**
   Default to multi-subsystem vertical slices using tiny synthetic fixtures inside package-local temp folders (`testFolder()` under git-ignored `out/test-temp/<package>/`). Exercise real CLI commands, `DeviceRunner`, `buildCtrApplication`, `build_cache`, `PackageConfig`, `TestSession`, `TestRenderer`, and `qualify_fixtures` together.

2. **Never write 1:1 unit tests for internal functions or helpers.**
   Splitting oversized modules, renaming internal classes, or reshaping helper code should break zero tests. Assert on observable contracts, exit codes, persisted outputs (`run.json`, `verdict.json`, `build_cache.json`, `fixtures.json`), typed exceptions/verdicts, and user-visible behavior—not private call choreography or internal prose.

3. **Do not mock sibling subsystems we own.**
   Substitute only true external boundaries: OS tool processes (`startBuildStub` / `startDepfileBuildStub`), console netloader/link transport (`FakeConsole`), Azahar (`FakeAzahar`), or real hardware. Run our own codecs, manifests, caches, staging pipelines, and reporters for real.

4. **Zero wall-clock flakes and zero ambient host coupling.**
   Never wait on fixed sleeps (`Future.delayed`) for asynchronous synchronization; wait on explicit conditions, `Completer`s, socket close events, or loopback rendezvous coordinators. Never depend on ambient host `HOME`, `APPDATA`, `XDG_*`, `DARTBREW_*`, or optional installed toolchains inside everyday test runs. Keep every test temp folder under `testFolder()` as enforced by `test_folder_policy_test.dart`.

5. **Prove each invariant once at the cheapest layer that owns it.**
   Update contract tests cleanly whenever intentional behavior changes, and delete duplicate or brittle tests once equivalent vertical-slice coverage exists.

## Where each kind of test belongs

| Kind | Location | What belongs here |
| --- | --- | --- |
| **Multi-subsystem vertical slices (default)** | `packages/dartbrew/test/commands/`<br>`packages/dartbrew/test/device/`<br>`packages/dartbrew/test/targets/ctr/`<br>`packages/dartbrew/test/test_runner/`<br>`packages/release_tools/test/` | End-to-end flows exercising real commands, `DeviceRunner`, incremental build cache, hooks, `TestSession`/`TestRenderer`, SDK sealing, and `qualify_fixtures` against fake external boundaries. |
| **Targeted narrow unit tests (exceptions only)** | `packages/dartbrew/test/targets/ctr/`<br>`packages/dartbrew/test/device/`<br>`packages/dartbrew_channels/test/`<br>`packages/release_tools/test/conformance/` | Reserved strictly for: (a) adversarial security, symlink, path-traversal, INI, depfile, bounded-file, and ELF-audit fuzzing, (b) binary format and ARMv6K math (`romfs`, `smdh`, `native_elf`, `soft_math`), and (c) wire schemas and codecs (`dartbrew_channels`, `verdict`, `stream`, `run_identity`, `sdk_manifest`). |
| **Static policy gates** | `packages/dartbrew/test/test_folder_policy_test.dart`<br>`packages/release_tools/test/test_folder_policy_test.dart` | Temp-folder containment under `out/test-temp/<package>/`, ancestor `pubspec.yaml` isolation, and bans on `Directory.systemTemp`, hard-coded drive roots, and `'unused'` fallback paths. |
| **Host C/C++ & VM tests** | `runtime/ctr/`, `apps/dartbrew_link/`, `packages/dartbrew/test/device/host_vm_test.dart` | Native host checks (`make test-runtime`, `make test-link`, `make test-toolchain`) and opt-in host VM checks (`CTR_HOST_VM`). |
| **Live emulator / hardware qualification** | Opt-in only (`qualify_fixtures.dart`, `DARTBREW_*_INTEGRATION`) | Real Azahar and physical New 3DS verification, kept outside everyday `dart test` runs. |

## Guardrails against friction

- **Parameterized synthetic builders:** shared helpers (`ctrBuildSdk`, `writeFreshPackageManifests`, `startDepfileBuildStub`, `sampleManifest`, `sampleProfile`) accept optional overrides with valid defaults so new optional fields do not break unrelated tests.
- **No eager global side effects:** isolate caches, `DEVKITPRO`, `HOME`, `APPDATA`, and `XDG_*` per test so parallel or reordered runs stay independent.
- **Typed assertions over prose:** assert on exit codes, exception types, structured JSON fields, digests, and verdict outcomes rather than exact wording of informational messages.
- **Two-speed verification loop:** run only touched test files during iteration, then run `dart format --output=none --set-exit-if-changed`, `dart analyze --fatal-infos`, and full `dart test -j 1` across affected packages before committing.
- **No ancestor `pubspec.yaml` for temp folders:** `testFolder()` roots live under `<repo-root>/out/test-temp/<package>/` (never `packages/<pkg>/build/test-temp/`) so `findOwningProject` does not walk up into the package's own `pubspec.yaml` during pubspec-less fixture tests.
