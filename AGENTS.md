# Product

- **Private, single-user app**: Velocipod combines **Overcast** (podcasts) and **Audible** (audiobooks) into one native SwiftUI app for a single user. Never design for multi-tenancy, public App Store discovery, onboarding wizards, or generic account systems.
- **Selective storage**: The user should never have to download their entire library onto the phone.
  - **Audiobooks**: Cloud-backed library with explicit download/offload per book (storage backend under evaluation — iCloud Drive container vs. Cloudflare R2; see `docs/research.md`).
  - **Podcasts**: Overcast-style global and per-podcast controls for auto-download, episode retention limits (e.g., keep latest 1/3/5/all), auto-delete after completion, and manual download protection.
- **Audio processing**: Custom `AVAudioEngine`-based playback pipeline supporting pitch-preserving speed controls, Smart Speed (dynamic silence compression, not hard clipping), and Voice Boost (LUFS loudness normalization + dynamics + limiting), with separate defaults for podcasts vs. audiobooks and per-show/per-book overrides.
- **Future ad extraction (do not implement yet)**: The user plans to integrate an existing podcast ad-extraction script later. Keep the playback and episode models cleanly ready for it (non-destructive skip ranges and/or canonical processed audio URL overrides), and remember that Dynamic Ad Insertion (DAI) requires ad timestamps to match the exact downloaded audio bytes.
- **Research & design reference**: See `docs/research.md` for detailed DSP, storage, infrastructure trade-offs, and implementation milestones.

# UX

- Follow **Overcast's high-level design**: fast, focused, low-chrome, playlist- and library-first home screen, persistent floating mini-player, slide-up Now Playing sheet with swipeable panes (Info/Show Notes, Player, Audio Effects/Chapters/Bookmarks), swipe gestures on episode rows, and accidental-seek undo.
- Build natively with **Liquid Glass** (iOS 27 / macOS 27): native glass surfaces and controls (`glassEffect`, `GlassEffectContainer`, `.tabViewBottomAccessory`, `.tabBarMinimizeBehavior(.onScrollDown)`), clean typography, and zero visual clutter.

# Stack

- Language: Swift
- Package Manager: Swift Package Manager
- Minimum targets: iOS 27 and macOS 27
- Keep dependencies rare and intentional

# Development

- Run `./scripts/run` to build, install, and launch the app, with automatic rebuild and relaunch after saving. Requires Bun and Xcode. Stop with Ctrl-C, or use `--no-watch` for one launch.
- Use `./scripts/run --targets` to list devices and simulators; `*` marks the effective default. Select with `-t simulator`, `-t mac`, or `-t "iPhone 17"` (also accepts an identifier). It opens Device Hub on Xcode 27 or Simulator.app on earlier Xcode versions.
- Selection precedence is `-t` / `--target`, then `SWIFT_RUN_DEFAULT_TARGET`, then a connected iOS device, booted simulator, available simulator, or My Mac. Duplicate simulator names prefer a booted instance, then the newest runtime; use an identifier to select exactly. Add simulator runtimes in Xcode's settings.
- Agents run simulators headless: `./scripts/run -t "$(agent-simulator udid)" --headless` builds, installs, and launches without opening Simulator.app or Device Hub, booting the simulator while the app builds. `agent-simulator udid` creates and claims the worktree's own simulator, named after the worktree directory (`udid 2` for a second one). Never pick or create one with `xcrun simctl create`.
- When the launcher targets a simulator it runs `agent-simulator claim`, and before a headless boot `agent-simulator wait`, which holds the boot while the Mac is busy. Exit code 3 means rerun the same command. Both are skipped where `~/bin/agent-simulator` is missing, as in CI.
- Drive the simulator only with the command T3 Code's `device_open` returns, tapping by label (`press 'label="Save"' --settle`), and look at it with `device_screenshot`. Never write a wrapper around `simctl` or `idb` for taps or screenshots.
- Settling the thread, or merging its PR, stops and deletes the worktree's simulators. `agent-simulator stop` shuts them down earlier.
- `--pair-watch` pairs the simulator with a watch (the newest model on the newest watchOS, reusing an existing pair), boots both while the app builds, and installs and launches an embedded watch app. `./scripts/run -t <udid> --delete` (a udid only, never a name) shuts down and deletes the simulator and its paired watches; `simctl delete` of the phone alone leaves the watch behind.
- `./scripts/run` grants every `simctl privacy` service on a first install, so simulators start on the default, granted path. It skips later installs because the grant also resets HealthKit access. To test a denied state, run `xcrun simctl privacy <udid> revoke <service> <bundle id>` first. HealthKit has no `simctl` service.
- Physical devices need Xcode pairing, Developer Mode, and an unlocked screen. Configure automatic signing in Xcode, pass `--team`, or set `SWIFT_RUN_DEVELOPMENT_TEAM`.
- Edit SwiftUI code and resources in `Sources/App`; Xcode picks up new files automatically. Open `App.xcodeproj` and use the shared `App` scheme for debugging.
- Build errors leave the watcher running; fix the error and save again. Build output is in `DerivedData/device/build.log`, `DerivedData/simulator/build.log`, or `DerivedData/mac/build.log`.
- Use the Xcode project for simulator builds and bundled resources; `swift run` launches the macOS executable.

# Logic and tests

- `Sources/Core` is a library with no UI or device framework imports (SwiftUI, UIKit, HealthKit, WidgetKit, ActivityKit). Logic with rules worth testing lives there, with `public` on what the app uses, and `Sources/App` reads it through `import Core`. A logic type that needs a color, an icon, or a view gets it from an extension in `Sources/App`.
- Tests cover `Core` only and run with `swift test` on the Mac in about a second, with no app build and no simulator. The app target has no test target, so don't add one. The first test adds `Tests/CoreTests/` and `.testTarget(name: "CoreTests", dependencies: ["Core"])` to `Package.swift`. Read the `tests` skill for what earns a test.
- `swift test` also compiles `Sources/App` for macOS, so it is the fastest compile check. CI runs it as the `package` job and builds the Xcode project as the `app` job.
