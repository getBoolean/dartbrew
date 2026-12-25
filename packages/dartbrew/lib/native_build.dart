/// Producer operations for building and verifying CTR native runtime components.
library;

export 'sdk_manifest.dart' show BuildMode, DevkitProVersions, ctrLinkTemplate;
export 'src/process/build_worker.dart' show serveBuildWorker;
export 'src/process/stage_runner.dart' show StageFailure, StageRunner;
export 'src/sdk/devkitpro.dart' show DevkitPro;
export 'src/sdk/package_config.dart' show packageNamePattern;
export 'src/sdk/sdk.dart' show fileDigest;
export 'src/targets/ctr/build_options.dart'
    show ctrDebugInfoOption, supportsCtrVmOption;
export 'src/targets/ctr/hook_defaults.dart' show ctrBundledSqlite3SourceAsset;
export 'src/targets/ctr/link_template.dart' show ctrLinkArguments;
export 'src/targets/ctr/native_build.dart' show NativeBuild;
export 'src/targets/ctr/pipeline.dart' show programAssembly;
