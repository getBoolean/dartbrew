<p align="center">
  <img src="./docs/images/hero-banner.png" alt="dartbrew" width="800" />
</p>

<p align="center">
  <a href="https://github.com/getBoolean/dartbrew/actions/workflows/ci.yml"><img src="https://github.com/getBoolean/dartbrew/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/getBoolean/dartbrew/releases"><img src="https://img.shields.io/github/v/release/getBoolean/dartbrew?include_prereleases&color=0284c7" alt="Latest Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/github/license/getBoolean/dartbrew?color=0d9488" alt="License" /></a>
</p>

**dartbrew** is an open-source Dart SDK and CLI for building, running, and testing Dart programs as New Nintendo 3DS homebrew. It works alongside **[devkitPro](https://devkitpro.org/wiki/Getting_Started)**, **Luma3DS / Homebrew Launcher**, and **Azahar**.

## Current Features

- Runs real Dart programs in AOT mode or on-console JIT mode on New 3DS hardware.
- Provides familiar CLI commands to create, compile, run, and test projects with streamed results.
- Supports interactive JIT hot reload, hot restart, and file watching over a trusted LAN.
- Streams structured logs live and attaches to running console VM Service sessions.
- Transfers builds wirelessly through `dartbrew-link` with paired verification and built-in FTP access.
- Emulates AOT applications and package tests locally in Azahar without console hardware.
- Integrates C and C++ code via FFI, build hooks, generated bindings, and platform channels.
- Bundles project assets into a read-only RomFS image inside every application package.
- Ships prebuilt SDK archives for Windows, Linux, and Apple Silicon macOS hosts.

Experimental preview targeting New 3DS-family consoles; see the [issue tracker](../../issues) for updates and requests.

## Getting Started

Install devkitPro's `3ds-dev` group and extract the archive for your host from [GitHub Releases](https://github.com/getBoolean/dartbrew/releases):

```sh
dartbrew doctor
dartbrew create hello && cd hello
dartbrew run
```

Explore the [User Guide](./docs/user-guide.md), [Supported Features](./docs/ctr-supported-features.md), [Unsupported Dart Features](./docs/unsupported-dart-features.md), and [dartbrew-link](./apps/dartbrew-link/README.md).

## Support

- Report bugs and request features through [GitHub Issues](../../issues).

## Contributing

Contributions are welcome! To run the core checks locally:

```sh
make check-dartbrew && make check-dartbrew_channels && make check-release_tools
make test-runtime
```

See the [SDK Overview](./docs/ctr-native-sdk.md) and [Release Checklist](./docs/releasing.md) for architecture and packaging details.

## License

Licensed under the [BSD 3-Clause License](./LICENSE). See [CREDITS.md](./CREDITS.md) for third-party notices.

Unofficial project, not affiliated with or endorsed by Nintendo. Nintendo 3DS and New Nintendo 3DS are trademarks of Nintendo; Dart is a trademark of Google LLC.
