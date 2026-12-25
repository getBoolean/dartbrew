# Getting started with dartbrew

Install devkitPro's **3DS Development** tool group, including devkitARM and libctru, on your computer. On Windows the devkitPro graphical installer offers this group. Linux and macOS use the devkitPro package manager and the `3ds-dev` group. [devkitPro installation guide](https://devkitpro.org/wiki/Getting_Started)

Extract the dartbrew archive for your host. Keep the extracted directory together and add it to your PATH, or invoke `./dartbrew` (`.\dartbrew.exe` on Windows) directly. Run `dartbrew doctor` to verify the files and inspect the installed and qualified devkitPro versions. If dartbrew cannot find your custom installation, set `DEVKITPRO` to its root directory.

## Compile and run

Create a project outside the SDK directory.

```sh
dartbrew create hello
cd hello
dartbrew compile --output build-hello bin/main.dart
```

If your project uses a different entrypoint, pass its path. The output directory must be new. Copy the contents of `build-hello/SDROOT` onto the console's SD card and open the app from Homebrew Launcher. The first build for each mode compiles the runtime sources with your installed devkitARM. Later builds reuse those objects. AOT is the compile default. Pass `--mode jit` when you want a JIT application.

For a live console run, open Homebrew Launcher, press **Y** to start its netloader, and run `dartbrew run` in your project directory. Use `dartbrew devices` to see available devices, or select a console by IPv4 address with `-d`. Open UDP and TCP port 17491 on the host for discovery and output. Use `--host-port` to select another output port.

For repeated runs on a trusted LAN, follow the [dartbrew-link pairing guide](../apps/dartbrew-link/README.md) once. Keep the key private. Start the paired app on the console, then use the following commands when a single paired device is online.

```sh
dartbrew devices --link
dartbrew run --link --mode aot --verdict bin/main.dart
dartbrew test --link --mode jit
```

The app requests a return to dartbrew-link after each normal exit. The CLI checks the returned run ID. If the return cannot be confirmed, check the console before launching again. A complete upload alone does not prove that the program ran.

To pass command-line arguments to the program's `main(List<String> arguments)`, pass them after the entrypoint path just as with `dart run`:

```sh
dartbrew run -d azahar bin/main.dart hello "two words" --flag
```

Place `dartbrew run` options before the entrypoint. A single `--` immediately after the entrypoint is an optional separator. Use `-- --` to pass a literal first `--` argument. Empty strings, Unicode, spaces and flags such as `--ctr-run=x` retain their original argument boundaries.

`dartbrew run --verdict` and `dartbrew test --verdict` write `run.json` and `verdict.json` beside the application in `.dart_tool/dartbrew/<run-or-test>/ctr/<mode>/`. The first file identifies the build and run. The second records the SDK manifest digest, cleanup, terminal outcome and any exit code. A test receipt also includes `test_exit_code`. Check it alongside the device outcome because an app can exit cleanly after reporting a failed test. The test reporter keeps stdout for its normal events, including with `--reporter json`.

To pass compile-time environment declarations (`String.fromEnvironment`, `bool.fromEnvironment`, `int.fromEnvironment`), pass repeatable `-D<key=value>` or `--define=<key=value>` flags to `compile`, `run`, or `test`:

```sh
dartbrew compile -DFLAVOR=prod -DAPI_URL=https://example.com/?a=1 -o build-hello bin/main.dart
dartbrew run -d azahar -DFLAVOR=dev bin/main.dart
dartbrew test -d azahar -DFLAVOR=test
```

Empty values (`-DKEY=`) and embedded `=` signs are preserved, and the last occurrence wins for duplicate keys. Compiler-supplied `dart.*` capability flags cannot be overridden.

To run in Azahar, use `dartbrew run -d azahar`. Set `DARTBREW_AZAHAR` to the emulator executable or provide `--azahar` if it is outside PATH. Use `DARTBREW_AZAHAR_SDMC` when dartbrew needs the location of the emulator's configured SD card.

Azahar does not supply an executable path. The CLI stages the app as `/dartbrew-azahar/<run-id>.3dsx` on its emulated SD card so `Platform.script` points at a readable file. The app starts in `/dartbrew-azahar`. Relative files persist between launches. The CLI removes its staged executable when the run ends.

Run package tests with `dartbrew test`. Use `dartbrew pub`, `analyze`, `format`, `fix`, `doc`, and `info` for host-side Dart tools. Pub needs network access on first resolution or a populated cache with `--offline`. Use `dartbrew help <command>` for options.

## Bundling assets (RomFS)

Declare project-relative files and directories under `dartbrew.assets` in `pubspec.yaml` to pack them into the application's embedded RomFS image:

```yaml
dartbrew:
  assets:
    - data/
    - config.json
```

Directories are walked recursively (including empty files, empty directories, and dotfiles), overlapping declarations are coalesced, and entries are packed in deterministic canonical order. Paths must stay inside the project directory; missing entries, absolute or escaping paths, and symbolic links or Windows junctions are rejected before compilation. Omitting `dartbrew.assets` or leaving the list empty builds an asset-free `.3dsx`.

At runtime, dartbrew mounts the embedded image as the read-only `romfs` device before `main()` runs. Read bundled files through `romfs:/`:

```dart
final text = File('romfs:/data/hello.txt').readAsStringSync();
```

`romfs:/` paths are absolute (preserving `romfs:/...` on `.absolute`) and strictly read-only — attempts to write, create, or delete under `romfs:/` throw a `FileSystemException`. Embedded RomFS mounting works across `dartbrew run` and `dartbrew test` netloader uploads, manual SD-card launches from Homebrew Launcher, and Azahar (`-d azahar`).

## Running a separate Dart entrypoint

Use `Isolate.run` or `Isolate.spawn` for most background work. For a different
entrypoint in JIT mode, build it with the same SDK as its parent. Run these
commands from [the kernel URI example](../test/programs/kernel_uri) with a
paired physical console.

```sh
dartbrew compile kernel -o data/child.dill bin/child.dart
dartbrew run --link --mode jit --verdict bin/main.dart
```

The first command resolves the project's packages and writes a self-contained
CTR kernel. It accepts `--offline`, `--packages`, `-D` and `--enable-asserts`.
Use `--force` to replace an existing kernel. The parent owns native libraries
and asset packaging. It bundles the kernel through `dartbrew.assets`, copies
it to a local file and calls `Isolate.spawnUri` with the file URI. A successful
run ends with `kernel-uri:nested:42` and a passing verdict. This example is
pending physical qualification. Source compilation, remote URIs and loading
a separate kernel in AOT are unavailable.

## Create a native channel example

The preview.6 SDK includes an optional Dart and C project.

```sh
dartbrew create -t channel echo_demo
cd echo_demo
dartbrew run -d azahar bin/main.dart
dartbrew test -d azahar
```

Use `--link` instead of `-d azahar` on a paired console. The program prints
`Native echo: Hello from echo_demo`. The app uses a `BasicMessageChannel` and
`StandardMessageCodec` to send a string to `native/echo.c`. The handler replies
with the same bytes. The device tests exercise both the codec and the native
round trip. Host `dart test` runs the codec check.

Share one `FfiBinaryMessenger` across the app's channels. A second live
messenger throws `StateError`. Call `close()` in a `finally` block to free the
port and fail outstanding requests. A delayed native reply cannot complete a
request on the next messenger. Native handlers receive a null pointer for a
null message and a non-null pointer for an empty byte buffer.

The CLI copies the verified `dartbrew_channels` package into
`vendor/dartbrew_channels` with its license, headers and build hook. Keep that
directory with the project. It is a local path dependency, so moving the project
or the SDK leaves the dependency intact.

## Calling native code

Start with [the libctru input example](../test/programs/ffigen_libctru).
Install LLVM with libclang locally. In the example directory run

```sh
dartbrew pub get
dartbrew ffigen
dartbrew run -d azahar bin/main.dart --show-keys
```

If LLVM is installed in a custom location, pass `--llvm-path` with the
installation directory. If libclang cannot find `stdbool.h` on Linux, give
it the compiler's own headers for the generation step. This also works when
only the libclang shared library is installed alongside devkitPro.

```sh
C_INCLUDE_PATH="$("$DEVKITARM/bin/arm-none-eabi-gcc" -print-file-name=include)" \
  dartbrew ffigen --llvm-path /usr/lib/llvm-14
```

The generator reads the project's `ffigen` settings
and uses the CTR target, include paths and ABI. The example generates bindings
for `hidScanInput`, `hidKeysDown`, and the project's own header. It checks
the C and Dart layout of `CtrInput` before reading the controls. Regenerate
the bindings whenever the declarations or target compiler flags change.

The CTR generator uses `-fshort-enums` to match devkitARM. A wider enum in
Dart can move every field that follows it. The sample places a one-byte
version after the enum and checks it after the call. When publishing a new
C interface, explicit-width integer fields make the layout portable across
toolchains.

Use direct FFI for synchronous calls. For named asynchronous messages, see
[the channel and FFI example](../test/programs/ffi_interop) and
[dartbrew_channels](../packages/dartbrew_channels). The
[SQLite example](../test/programs/hooks_sqlite) builds its native library
through a package hook. Loading a shared object at runtime and creating
native callbacks require executable memory on a physical Luma3DS console.

## Verifying a package on the target

Run these commands in [the package example](../test/programs/package_entry).
The SDK passes compile-time definitions to the target compiler. Program
arguments after the entrypoint remain separate, including empty strings.

```sh
dartbrew compile -DLABEL=ctr -DEMPTY= -DEQUALS=x=y -o build-ctr bin/main.dart
dartbrew run --link --mode aot -DLABEL=ctr -DEMPTY= -DEQUALS=x=y bin/main.dart "one two" --flag ""
dartbrew test --link --mode aot -DLABEL=ctr -DEMPTY= -DEQUALS=x=y test/io_test.dart
```

Repeat with `--mode jit` on hardware or use `-d azahar` in place of `--link`
for AOT emulation. The tests verify conditional imports, declarations,
the native ABI, an embedded asset and a file closed and reopened on the SD
card. Host commands such as `dartbrew analyze`, `dartbrew format` and
`dartbrew pub` use the bundled host Dart installation. The host analyzer
can flag CTR-only declarations such as `Abi.ctrArm` as undefined. Use
`dartbrew compile` and the target tests above to verify CTR code. When
working on the SDK itself, the Dart analysis server accepts
`--dart-sdk=<patched-source>/sdk` to resolve the patched libraries.
For CLI analysis, `dart analyze --sdk-path` needs an SDK that also contains
the analysis server. Use a separate directory with the patched source
tree's `sdk/lib` and `sdk/version` and the matching host SDK's `bin`.
Run `dart analyze --sdk-path=<that-directory>` inside the package.
Keep the extracted release SDK intact so `dartbrew doctor` can verify it.
