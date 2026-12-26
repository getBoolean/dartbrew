# Qualification results

Each dartbrew preview is qualified before it is published. Its results live in
`docs/qualification/<version>/results.json`, next to any verification files the
results name.

## Release results

`results.json` records:

- `version`: the release version, matching `release/preview.json`.
- `status`: `qualified` once all required host archives, device fixtures,
  inline library probes, and compiler checks pass.
- `hosts`: one entry per host SDK archive, with `sdk_archive` (the file name,
  `dartbrew-<version>-<host>.zip`), `sdk_sha256`, `sdk_manifest_sha256`
  (SHA-256 of the enclosed `sdk.json`), and `result` (`pass` or `fail`).
- `console` and `azahar`: what ran on a real console and in Azahar, and how.
- `devkitpro`: package versions in `devkitARM` and `libctru`. Record
  host-specific differences alongside the host records.
- `features`: per-feature results (required from `0.1.0-preview.5` on).

Other fields (build provenance, notes) are free-form records for people.

## Feature results

`features` is a list. Each feature has a `name`, the units or requirements it
`covers` (free text) and `results` for every required environment:

- `console_aot`: AOT app on a real console.
- `console_jit`: JIT app on a real console.
- `azahar_aot`: AOT app in Azahar.

Use `"pass"` or `"fail"` for completed runs. In a blocked draft, use
`"pending"` for missing evidence. The release guard rejects both failures
and pending results. Both console modes require a pass for every feature.

From `0.1.0-preview.6` onward, the required feature roster lives in
`release/qualification/<version>.json`. The only Azahar exception is
`hooks_sqlite`, which must record `not_applicable` and a reason because the
test needs the Luma3DS runtime loader. Historical `0.1.0-preview.4` and
`0.1.0-preview.5` records retain their original legacy rules.

```json
"features": [
  {
    "name": "files",
    "covers": "U6, R1",
    "results": {"console_aot": "pass", "console_jit": "pass", "azahar_aot": "pass"}
  },
  {
    "name": "hooks_sqlite",
    "covers": "U18, U19, R14, R15",
    "results": {
      "console_aot": "pass",
      "console_jit": "pass",
      "azahar_aot": {"result": "not_applicable", "reason": "Azahar cannot run the runtime .so loader"}
    }
  }
]
```

## Compatibility evidence

From `0.1.0-preview.6` onward, `results.json` includes a `compatibility`
object with `schema: 1`, rather than checking multi-megabyte `.json.gz`
conformance dumps into Git:

- `sdk_head`: the patched Dart SDK commit matching every host archive.
- `api_sha256`: LF-normalized SHA-256 of
  `test/conformance/public_api_inventory.json`.
- `status_sha256`: LF-normalized SHA-256 of `test/conformance/ctr.status`.
- `azahar_aot`, `console_aot`, and `console_jit`: full fixture receipt records
  produced by `dart run release_tools:qualify_fixtures` for each environment.
  Each receipt binds `run_id`, `sdk_manifest_sha256`, `build_id`,
  `artifact_sha256`, `cleanup == "pass"`, exit code, and golden stdout/stderr
  or test counts.
- `libraries`: inline JSON report produced by
  `dart run release_tools:check_libraries` verifying direct imports,
  environment declarations, and conditional imports for both AOT and JIT
  against `linux-x64`'s `ctr-kernel` and `platform.dill`.
- `compiler_checks`:
  - `il_aot` (required): summary from `summarizeIlReport` covering all pinned
    AOT IL optimization cases (`mode`, `inventory_sha256`, `kernel_sha256`,
    `snapshot_sha256`, `platform_sha256`, `report_sha256` of decompressed
    `il-aot.json.gz`, `passed`, `total`).
  - `negative_aot` and `negative_jit` (optional): summaries from
    `summarizeNegativeReport` (`mode`, `inventory_sha256`, `kernel_sha256`,
    `platform_sha256`, `report_sha256`, `matched`, `excluded`, `mismatches`,
    `total`). Upstream Dart contains cases whose CFE annotations mismatch even
    on the stock reference SDK, so mismatches are recorded diagnostically.
- `runtime_reports` (optional): map from fixed report stem (`azahar-aot`,
  `hardware-aot`, `hardware-jit`) to decompressed JSON SHA-256 when full
  conformance runtime logs are retained outside Git.

## Generating conformance reports outside Git

Generate the pinned per-mode corpora from the materialized SDK checkout and
keep them plus full compressed reports in a release build directory passed
via `--conformance-dir`:

```sh
dart "$REPO/toolchain/conformance_inventory.dart" aot "$OUT/corpus-aot.json.gz"
dart "$REPO/toolchain/conformance_inventory.dart" jit "$OUT/corpus-jit.json.gz"

dart run release_tools:check_libraries \
  --inventory "$REPO/test/conformance/public_api_inventory.json" \
  --kernel "$KERNEL" --platform "$PLATFORM" \
  --output "$OUT/libraries.json"

dart run release_tools:check_il \
  --inventory "$OUT/corpus-aot.json.gz" --dart-sdk "$SOURCE" \
  --kernel "$KERNEL" --snapshot "$SNAPSHOT" --platform "$PLATFORM" \
  --output "$OUT/il-aot.json.gz"

for mode in aot jit; do
  dart run release_tools:check_negatives \
    --inventory "$OUT/corpus-$mode.json.gz" --dart-sdk "$SOURCE" \
    --kernel "$KERNEL" --platform "$PLATFORM" --mode "$mode" \
    --output "$OUT/negative-$mode.json.gz"
done
```

For diagnostic front-end comparisons against the unpatched stock Dart SDK,
run `dart run release_tools:compare_kernels`. For full upstream runtime suite
execution on Azahar or hardware, run `dart run release_tools:run_conformance`
with `--inventory`, `--status-file`, `--public-api-inventory`, `--progress`,
and `--resume-from`.

## Checking the archives

Run `dart run release_tools:check_release` from `packages/release_tools`,
passing `--results`, optional `--conformance-dir <dir>` (which verifies the
full compressed reports and pinned corpora against `report_sha256`), and the
three SDK ZIP paths. The guard streams each ZIP, verifies `sdk.json` integrity
and cross-host runtime/compiler/plan/devkitPro consistency, validates the
inline `libraries` report, `compiler_checks`, and the versioned device
fixture receipt matrix. The [release checklist](../releasing.md) gives the full
sequence.
