import { $ } from "bun";
import { env } from "node:process";

const directory = env.SWIFT_DIRECTORY ?? "";
if (!directory) throw new Error("Missing SWIFT_DIRECTORY");

// This build only proves that the app compiles as Release, without `DEBUG` code: nothing runs or ships its output, and
// TestFlight archives the optimized app. A generic simulator destination would compile every target for x86_64 too, and
// optimizing whole modules for both took most of the job.
const compileOnly = [
  "ARCHS=arm64",
  "SWIFT_OPTIMIZATION_LEVEL=-Onone",
  "SWIFT_COMPILATION_MODE=singlefile",
  "GCC_OPTIMIZATION_LEVEL=0",
  "DEBUG_INFORMATION_FORMAT=dwarf",
  "COMPILER_INDEX_STORE_ENABLE=NO",
];

switch (Bun.argv[2]) {
  case "package":
    await $`bun app-ios/scripts/lint-swift.ts`;
    await $`swift test`.cwd(directory);
    break;
  case "app":
    await $`bun scripts/own-packages.ts .build/SourcePackages`.cwd(directory);
    await $`xcodebuild build -project App.xcodeproj -scheme App -derivedDataPath DerivedData/ci -clonedSourcePackagesDirPath .build/SourcePackages CODE_SIGNING_ALLOWED=NO -configuration Release -destination ${"generic/platform=iOS Simulator"} ${compileOnly}`.cwd(
      directory,
    );
    break;
  default:
    throw new Error(`Unknown Swift task: ${Bun.argv[2]}`);
}
