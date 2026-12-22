/// Verbosity levels accepted by `--verbosity`, matching official `dart`.
const allowedVerbosityLevels = ['all', 'error', 'info', 'warning'];

/// Immutable compile/build options shared across `compile`, `run`, and `test`.
final class BuildOptions {
  /// Compile-time environment declarations (`-D` / `--define`).
  final Map<String, String> defines;

  /// Whether `assert(...)` statements are enabled in the compiled program.
  final bool enableAsserts;

  /// Explicit path to a `package_config.json` file (`-p` / `--packages`), or
  /// null to use the project's default `.dart_tool/package_config.json`.
  final String? packagesPath;

  /// Compiler diagnostic verbosity (`--verbosity`), or null when unset.
  final String? verbosity;

  const BuildOptions({
    this.defines = const {},
    this.enableAsserts = false,
    this.packagesPath,
    this.verbosity,
  });
}
