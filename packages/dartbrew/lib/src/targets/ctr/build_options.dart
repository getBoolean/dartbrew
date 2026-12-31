/// Verbosity levels accepted by `--verbosity`, matching official `dart`.
const allowedVerbosityLevels = ['all', 'error', 'info', 'warning'];

/// The SDK test runner requests this specific debug artifact. The actual
/// path always comes from the private build directory, never from a flag.
const ctrDebugInfoOption =
    r'--save-debugging-info=$TEST_COMPILATION_DIR/debug.so';

/// VM settings supported by the linked runtime. Only permit compiler and
/// allocation variations that stay within the launcher's heap budget.
bool supportsCtrVmOption(String option) {
  if (!option.startsWith('--')) return false;
  if (option == ctrDebugInfoOption) return true;
  if (isCtrLauncherOption(option)) return true;
  final flag = option.replaceAll('_', '-');
  return const {
        '--no-background-compilation',
        '--no-use-osr',
        '--deterministic',
        '--intrinsify',
        '--intrinsify=false',
        '--no-intrinsify',
        '--enable-ffi=true',
        '--enable-mirrors=false',
        '--show-internal-names',
        '--no-show-internal-names',
        '--trace-shutdown',
        '--test-il-serialization',
        '--compiler-passes=-Inlining',
        '--no-eliminate-type-checks',
        '--no-load-cse',
        '--no-dead-store-elimination',
        '--always-generate-trampolines-for-testing',
        '--no-polymorphic-with-deopt',
        '--inlining-hotness=0',
        '--max-polymorphic-checks=1',
        '--max-subtype-cache-entries=0',
        '--hash-map-probes-limit=2000',
        '--dedup-instructions',
        '--inline-alloc',
        '--inline-alloc=false',
        '--no-inline-alloc',
        '--no-use-field-guards',
        '--enable-testing-pragmas',
        '--optimization-level=3',
        '--use-slow-path',
        '--gc-on-foc-slow-path',
        '--shared-slow-path-triggers-gc',
        '--enable-fast-object-copy',
        '--enable-fast-object-copy=true',
        '--enable-fast-object-copy=false',
        '--no-enable-fast-object-copy',
        '--new-gen-semi-max-size=1',
        '--new-gen-semi-max-size=2',
        '--new-gen-semi-max-size=4',
        '--mark-when-idle',
        '--disable-heap-verification',
        '--runtime-allocate-old',
        '--runtime-allocate-spill-tlab',
        '--verify-store-buffer',
        '--verify-before-gc',
        '--verify-after-gc',
        '--verify-after-marking',
        '--use-compactor',
        '--no-use-compactor',
        '--concurrent-mark',
        '--no-concurrent-mark',
        '--concurrent-sweep',
        '--no-concurrent-sweep',
        '--force-evacuation',
        '--dontneed-on-sweep',
        '--gc-at-throw',
        '--force-switch-dispatch-type=0',
        '--force-switch-dispatch-type=1',
        '--force-switch-dispatch-type=2',
        '--stress-async-stacks',
        '--trace-debugger-stacktrace',
        '--deoptimize-every=1',
        '--deoptimize-every=10',
        '--deoptimize-alot',
        '--disable-thread-pool-limit',
        '--dwarf-stack-traces',
        '--dwarf-stack-traces=true',
        '--dwarf-stack-traces=false',
        '--no-retain-function-objects',
        '--no-retain-code-objects',
        '--resolve-dwarf-paths',
        '--max-deoptimization-counter-threshold=1000',
        '--deoptimize-on-runtime-call-every=1',
        '--deoptimize-on-runtime-call-every=3',
      }.contains(flag) ||
      RegExp(
        r'^--(?:(?:compactor|marker)-tasks=[0-2]|scavenger-tasks=(-1|[0-2]))$',
      ).hasMatch(flag) ||
      RegExp(r'^--old-gen-heap-size=(?:[89]|1[0-9]|2[0-4])$').hasMatch(flag) ||
      RegExp(r'^--stacktrace-every=[1-9][0-9]{0,5}$').hasMatch(flag) ||
      RegExp(
        r'^--(?:stacktrace-filter|optimization-filter|deoptimize-on-runtime-call-name-filter)=[a-zA-Z0-9_-]{1,64}$',
      ).hasMatch(flag) ||
      RegExp(
        r'^--optimization-counter-threshold=(-1|[0-9]{1,7})$',
      ).hasMatch(flag);
}

/// These switches are consumed by the embedder, outside the VM.
bool isCtrLauncherOption(String option) => const {
  '--short_socket_read',
  '--short_socket_write',
  '--disable-exit',
  '--compile_all',
}.contains(option);

/// The precompiled runtime omits JIT compiler flags. For AOT, gen_snapshot
/// consumes them when producing the payload.
bool isCtrCompilerOption(String option) => const {
  '--intrinsify',
  '--no-intrinsify',
  '--no-use-osr',
  '--force-switch-dispatch-type',
  '--test-il-serialization',
  '--compiler-passes',
  '--no-eliminate-type-checks',
  '--no-load-cse',
  '--no-dead-store-elimination',
  '--always-generate-trampolines-for-testing',
  '--no-polymorphic-with-deopt',
  '--inlining-hotness',
  '--max-polymorphic-checks',
  '--optimization-filter',
  '--dedup-instructions',
  '--deoptimize-alot',
  '--dwarf-stack-traces',
  '--no-retain-function-objects',
  '--no-retain-code-objects',
  '--resolve-dwarf-paths',
}.contains(option.replaceAll('_', '-').split('=').first);

/// Immutable compile/build options shared across `compile`, `run`, and `test`.
final class BuildOptions {
  /// Compile-time environment declarations (`-D` / `--define`).
  final Map<String, String> defines;

  /// Whether `assert(...)` statements are enabled in the compiled program.
  final bool enableAsserts;

  /// Language experiments accepted by the bundled kernel compiler.
  final List<String> experiments;

  /// Ordered VM options shared by the snapshot producer and the launcher.
  final List<String> vmOptions;

  /// Explicit path to a `package_config.json` file (`-p` / `--packages`), or
  /// null to use the project's default `.dart_tool/package_config.json`.
  final String? packagesPath;

  /// Compiler diagnostic verbosity (`--verbosity`), or null when unset.
  final String? verbosity;

  /// Whether to rewrite and bundle a project-local `package_config.json` into
  /// RomFS (`--[no-]bundle-package-config`), or null to defer to `pubspec.yaml`
  /// (`dartbrew.bundle_package_config`, defaulting to `false`).
  final bool? bundlePackageConfig;

  const BuildOptions({
    this.defines = const {},
    this.enableAsserts = false,
    this.experiments = const [],
    this.vmOptions = const [],
    this.packagesPath,
    this.verbosity,
    this.bundlePackageConfig,
  });
}
