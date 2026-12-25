# Generate and verify CTR input bindings

Install the host Dart SDK, dartbrew, devkitPro and LLVM with libclang. Set
`DEVKITPRO` to your local installation and run from this directory.

```sh
dartbrew pub get --enforce-lockfile
dartbrew ffigen
dartbrew analyze
dart run tool/check_layout.dart
dartbrew run --verdict --mode aot -d azahar bin/main.dart --show-keys
```

The [user guide](../../../docs/user-guide.md#calling-native-code) covers
nonstandard LLVM paths and missing built-in headers. Use `--link` on a
paired console in place of `-d azahar`.

The host check compiles a constant with devkitARM, extracts its bytes with
`objcopy` and reads the fields with the generated Dart bindings. The two
padding bytes have no semantic value. The observed bytes on devkitARM r68-1
are

| Offset | Bytes | Field |
| --- | --- | --- |
| 0 | `02` | Touch input enum |
| 1 | `7d` | Version |
| 2–3 | `00 00` | Padding |
| 4–7 | `78 56 34 12` | Keys |
| 8–15 | `55 77 66 55 44 33 22 11` | Tick |

The default devkitARM ABI uses short enums. Generating a four-byte enum
widens this struct from 16 to 24 bytes. The host check rejects that layout
before reading it. FFIgen may warn about implementation-defined enum
sizes. Regenerate the bindings and check them again after toolchain changes.

The target check calls libctru, compares struct sizes and then exercises
the ARM calling convention by returning a `CtrInput` by value.
