# Product

- **Private, single-user app**: Velocipod combines **Overcast** (podcasts) and **Audible** (audiobooks) into one native SwiftUI iPhone app (`com.stefan.velocipod`) for a single user. Never design for multi-tenancy, public App Store discovery, onboarding wizards, or generic account systems.
- **Offline-first & selective storage**:
  - Backed by **`smirea/sync-engine`** (GRDB SQLite locally on device, SQLite Durable Object `SPACE` on Cloudflare Workers at `https://velocipod.stf.lol`).
  - Media files (audiobooks `.m4b`, covers `.jpg`, companion `.pdf`s) live in private Cloudflare R2 (`velocipod-media`) behind immutable content-addressed keys (`audiobooks/<id>/<sha256>.*`), streamed through `GET /api/media/*` with `Range`/206 support and bearer auth.
  - Global storage budget (default: Unlimited / store everything, with a 2 GB free-space floor) + deterministic priority download/eviction planner (`StoragePlanner` in `Core`). Only podcasts auto-download in the background; audiobooks download only on explicit user action (Play, Download, or Keep Offline), with global and per-podcast/per-book cellular overrides.
  - Podcasts support Overcast-style global and per-show controls for auto-download, keep latest `N` episodes, auto-delete played, intro/outro skip, priority, and manual/in-progress protection.
  - Show artwork comes from the feed's channel image. Feeds without one (Substack's, such as Dwarkesh) take the Apple Podcasts artwork sent with a subscribe from search, else the newest episode's artwork. Pinned shows (`podcasts.is_pinned`, a column so the settings sheet's "Reset to Defaults" never unpins) sort first on the Podcasts tab.
- **Audio processing**: Custom `AVAudioEngine` pipeline (`ByteSource` decoder with `Int64` frames handling 22.05/44.1 kHz cleanly, producer-thread SkipSegment crossfader + Smart Speed + Voice Boost using measured integrated LUFS toward -14 LUFS, lock-free SPSC ring buffer, real-time `AVAudioSourceNode` → `AVAudioUnitTimePitch` → `PeakLimiter`), with separate defaults for podcasts vs. audiobooks and per-show/per-book overrides.
- **Future ad extraction (do not implement yet)**: Keep `PlayableItem.skipSegments` clean in Swift so future non-destructive ad-skip ranges plug right in without speculative synced schema columns (`sync-engine` is additive-only).
- **Feedback & Observability**:
  - `smirea/feedback-engine` (`master`) is enabled in Debug & Release, wired to ProcrastiMate project `a/VelociPod` via shared keychain group `$(AppIdentifierPrefix)com.stefan.shared`, plus optional `POST /api/feedback` GitHub webhook.
  - When you build or change a SwiftUI screen, row, card, or chart, follow Feedback's accessibility skill. Read the latest with `gh api repos/smirea/feedback-engine/contents/packages/web/skills/feedback-accessibility/SKILL.md -H 'Accept: application/vnd.github.raw'`.
  - **Sentry** (org `self-uo7`, `https://us.sentry.io`): `velocipod-worker` (`@sentry/cloudflare` + `@sentry/bun`, production only, `SENTRY_DSN` required in prod) and `velocipod-ios` (`Sentry-Dynamic` 9.30.2 in `Telemetry.swift`, Release device builds only, 0.5 s app hang threshold, full tracing/profiling, dSYMs uploaded automatically by `app-ios/scripts/upload-dsyms`).

# UX

- Follow **Overcast's high-level design**: fast, focused, low-chrome, color-coded playlist pills & library-first home screen, persistent floating mini-player, slide-up Now Playing sheet with swipeable panes (Player, Chapters & Bookmarks, Show Notes & PDF, Audio Effects), swipe gestures on rows, Smart Resume, and Undo Large Seek.
- **Relaunch restore**: launch loads the most recently heard unfinished item paused at its saved position (`PlaybackResume` in `Core`), so the mini player, lock screen, and headphone play resume it. It reads existing data, the local cursor (`local_playback_position.updated_at`) and synced `media_state.last_heard_at`, whichever is newer, rather than a `UserDefaults` key or a new synced column. Only a downloaded item is restored.
- **Remote controls**: skip intervals follow the Skip Back / Skip Forward settings. Next/previous track (AirPods double/triple press, car buttons) move between chapters for audiobooks that have them and skip back/forward everywhere else. Every pause, including ones iOS makes itself (AirPods out, unplug, a call), saves progress and arms Smart Resume.
- **Row swipes** (`rowSwipeActions`): every swipeable row supports a full swipe, as in Mail, and it runs the edge-most (first) action on that side. Trailing, that is Mark Played / Mark Finished wherever the row has it (Listen cards, Queue and Recent Episodes rows, episode rows, book rows), never a download removal; leading, it is Play Next (Move to Top in the Queue, Pin on shows). Unsubscribe confirms first.
- **Finishing**: a finished item never stays loaded. Playing to the end, or Mark Played / Mark Finished on the loaded item (`PlayerSession.setPlayed`, the one path for every mark), continues to the next playable Queue item when it was playing with Continuous Playback on, and otherwise unloads the player, so the mini player and Continue Listening drop it and relaunch restore skips it.
- Podcasts tab: only the subscribed shows, separated by one divider inset to the title, with no section headers and no playlist rows. Swipe a show right to pin or unpin it, left to unsubscribe (with a confirm). Add Podcast search results sit on the sheet without a card, with a large round glass subscribe button.
- Build natively with **Liquid Glass** (iOS 27): `.tabViewBottomAccessory`, `.tabBarMinimizeBehavior(.onScrollDown)`, `.glassEffect`, `GlassEffectContainer`, and `DesignSystem/` helpers (`Buttons.swift`, `Theme.swift`, `RowSwipe.swift`, `SearchField.swift`).
- **Rows open details, artwork plays**: tapping an episode or book row anywhere (Listen, show pages, playlists) pushes its details screen (`EpisodeDetailView` or `AudiobookDetailView`) through `MediaRoute` and the `openMedia` environment action. The row's artwork, marked with a small play badge, is the one-tap play control; Continue Listening cards keep their round play button.
- **Download state**: rows, tiles, and cards anywhere in the app show only in-flight and failed downloads (plus the Keep Offline pin). "Downloaded" is implied and never gets a badge.
- **Tab roots** (Listen, Podcasts, Audiobooks, Settings) show no navigation title, since the selected tab already names the screen (`tabRoot` in `DesignSystem/Buttons.swift`). Pushed screens (show page, playlists, details, Storage) keep theirs. A tab root with no toolbar buttons (Listen, Settings) hides its navigation bar; Audiobooks hides it too, for one top row: search field on the left, List/Grid toggle on the right. Storage lives in Settings, not on a tab's toolbar.
- **Playlists**: only the built-in Queue and Recent Episodes exist, as Listen's pills (`Playlist.builtIn`). There is no way to create or edit a smart playlist; rows made earlier (or by an Overcast OPML import) stay in the synced `playlists` table but are never shown.
- **Offline**: offline means no usable network path (`DownloadCenter.isOnline`). Then media that isn't downloaded is grayed out (`.unavailable`) and can't start, though its details still open. `PlaybackAvailability` in `Core` holds that rule for every entry point: rows, details, Play All (plays and queues only downloaded items), and Queue auto-advance, which skips undownloaded items, leaves them queued, and stops when nothing downloaded is left. Cellular with downloads off is not offline: play keeps the cellular prompt. Debug builds launched with `-forceOffline` simulate it.

# Monorepo Layout & Stack

- `shared/db/schema.ts`: Single source of truth for synced tables (Drizzle + `sync-engine/schema`). Catalog tables (`audiobooks`, `episodes`) are split from user-owned `media_state` so catalog re-imports/polls never overwrite playback progress or overrides. After changing it, run `bun run generate` and commit `app-ios/Sources/Core/Sync/Generated/SyncSchema.swift`.
- `server/`: Shared HTTP router (`api.ts`), local Bun dev server (`index.ts` over `.data/<checkout>.sqlite` + local disk bucket with HTTP `Range`), and Cloudflare Worker + `Space` Durable Object (`worker.ts`, declarative config in `wrangler.jsonc`). Only two environments exist: local dev and production (`velocipod.stf.lol`).
- `scripts/`: `generate.ts`, `check-generated.ts`, `ios-env.ts` and `testflight.ts` (they read the environment `env-manager run --env prod` gives them), `verify-secrets.ts` (CI's check that the Worker has its required secrets), `audiobooks.ts` (direct R2 S3 multipart ingestion + `ffmpeg ebur128` LUFS + `library.json` seed), `import-opml.ts`, `wrangler-dev.ts`.
- `app-ios/`: iPhone-only SwiftUI app (`IPHONEOS_DEPLOYMENT_TARGET = 27.0`, `TARGETED_DEVICE_FAMILY = 1`), Swift 6, GRDB + SyncEngine + Feedback.
- Environment variables live in root `.env` (`env-manager` project `velocipod`, `dev` and `prod` environments). Targets: `server`, `app-ios` (`Config/LocalSecrets.xcconfig` + `Config/check-env.sh`), `scripts`.

# Development & Commands

- `bun run start:server` — start local Bun API + sync + media server (zero cloud services).
- `bun run start:ios` (or `cd app-ios && ./scripts/run`) — build, install, and launch iOS app with live rebuild on save.
- Agents run simulators headless: `cd app-ios && ./scripts/run -t "$(agent-simulator udid)" --headless --no-watch` (starts the worktree's server automatically, claims/boots simulator, ad-hoc signs entitlements). Drive simulator only via T3 Code's `device_open` (`agent-device`) and `device_screenshot`.
- `bun run audiobooks import ~/Downloads/audiobooks --env local --only <asin-or-title>` — ingest books into local dev (or `--env prod` for Cloudflare R2 + prod sync space).
- `bun run generate` — regenerate `app-ios/Sources/Core/Sync/Generated/SyncSchema.swift`.
- `bun run lint:ci && bun run typecheck && bun run test && bun run build` — full TypeScript + Wrangler dry-run checks.
- `bun run secrets:push | secrets:github | secrets:check | env:ios | deploy | testflight` — sync `env-manager` `prod` values to Worker, GitHub Actions, and Release iOS xcconfig, deploy the Worker, or archive & upload a TestFlight build (`--export-only` stops at `app-ios/DerivedData/archive/export/App.ipa`).

# TestFlight

- `.github/workflows/testflight.yml` archives Release on the `xcode-27` runner and uploads to App Store Connect on every push to `master` touching `app-ios/**`, `scripts/ios-env.ts`, or the workflow (10-minute debounce on push; `gh workflow run testflight.yml` runs immediately). The internal group `me` has access to all builds.
- `app-ios/scripts/archive` archives Release unsigned (`CODE_SIGNING_ALLOWED=NO`), expands `$(AppIdentifierPrefix)` in `Config/App.entitlements`, ad-hoc signs `App.app` to preserve `keychain-access-groups`, and signs/uploads in `xcodebuild -exportArchive` with the App Store Connect API key (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_PRIVATE_KEY_B64` in `env-manager` `prod`).
- Build numbers use UTC `year.MMdd.HHmmss`; raise `MARKETING_VERSION` in `app-ios/Config/Base.xcconfig` only for a new version.
- App Store Connect rejects builds using undeclared required-reason APIs: keep `app-ios/Sources/App/PrivacyInfo.xcprivacy` updated whenever adding calls to `UserDefaults`, disk space, file timestamps, or boot time.

# Logic and Tests

- `app-ios/Sources/Core` contains pure Swift logic with no UI or device framework imports (enforced by `bun app-ios/scripts/lint-swift.ts`). Xcode compiles `Sources/Core` directly into the `App` target (no `import Core` or `public` boilerplate), while `app-ios/Package.swift` builds `Core` + `CoreTests` so `cd app-ios && swift test` runs in ~1 second on macOS with no simulator.
- Follow the `tests` skill: commit tests only for decided business rules, invariants, and contracts that run in milliseconds in-process.
