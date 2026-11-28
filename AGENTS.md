# Product

- **Private, single-user app**: Velocipod combines **Overcast** (podcasts) and **Audible** (audiobooks) into one native SwiftUI iPhone app (`com.stefan.velocipod`) for a single user. Never design for multi-tenancy, public App Store discovery, onboarding wizards, or generic account systems.
- **Offline-first & selective storage**:
  - Backed by **`smirea/sync-engine`** (GRDB SQLite locally on device, SQLite Durable Object `SPACE` on Cloudflare Workers at `https://velocipod.stf.lol`).
  - Media files (audiobooks `.m4b`, covers `.jpg`, companion `.pdf`s) live in private Cloudflare R2 (`velocipod-media`) behind immutable content-addressed keys (`audiobooks/<id>/<sha256>.*`), streamed through `GET /api/media/*` with `Range`/206 support and bearer auth.
  - Global storage budget (default: Unlimited / store everything, with a 2 GB free-space floor) + deterministic priority download/eviction planner (`StoragePlanner` in `Core`). Errs on the side of downloading offline when playback starts on Wi-Fi, with global and per-podcast/per-book cellular overrides.
  - Podcasts support Overcast-style global and per-show controls for auto-download, keep latest `N` episodes, auto-delete played, intro/outro skip, priority, and manual/in-progress protection.
- **Audio processing**: Custom `AVAudioEngine` pipeline (`ByteSource` decoder with `Int64` frames handling 22.05/44.1 kHz cleanly, producer-thread SkipSegment crossfader + Smart Speed + Voice Boost using measured integrated LUFS toward -14 LUFS, lock-free SPSC ring buffer, real-time `AVAudioSourceNode` → `AVAudioUnitTimePitch` → `PeakLimiter`), with separate defaults for podcasts vs. audiobooks and per-show/per-book overrides.
- **Future ad extraction (do not implement yet)**: Keep `PlayableItem.skipSegments` clean in Swift so future non-destructive ad-skip ranges plug right in without speculative synced schema columns (`sync-engine` is additive-only).
- **Feedback engine**: `smirea/feedback-engine` (`master`) is enabled in Debug & Release, wired to ProcrastiMate project `a/VelociPod` via shared keychain group `$(AppIdentifierPrefix)com.stefan.shared`, plus optional `POST /api/feedback` GitHub webhook.
  - When you build or change a SwiftUI screen, row, card, or chart, follow Feedback's accessibility skill. Read the latest with `gh api repos/smirea/feedback-engine/contents/packages/web/skills/feedback-accessibility/SKILL.md -H 'Accept: application/vnd.github.raw'`.

# UX

- Follow **Overcast's high-level design**: fast, focused, low-chrome, color-coded playlist pills & library-first home screen, persistent floating mini-player, slide-up Now Playing sheet with swipeable panes (Player, Chapters & Bookmarks, Show Notes & PDF, Audio Effects), swipe gestures on rows, Smart Resume, and Undo Large Seek.
- Build natively with **Liquid Glass** (iOS 27): `.tabViewBottomAccessory`, `.tabBarMinimizeBehavior(.onScrollDown)`, `.glassEffect`, `GlassEffectContainer`, and `DesignSystem/` helpers (`Buttons.swift`, `Theme.swift`, `RowSwipe.swift`).

# Monorepo Layout & Stack

- `shared/db/schema.ts`: Single source of truth for synced tables (Drizzle + `sync-engine/schema`). Catalog tables (`audiobooks`, `episodes`) are split from user-owned `media_state` so catalog re-imports/polls never overwrite playback progress or overrides. After changing it, run `bun run generate` and commit `app-ios/Sources/Core/Sync/Generated/SyncSchema.swift`.
- `server/`: Shared HTTP router (`api.ts`), local Bun dev server (`index.ts` over `.data/<checkout>.sqlite` + local disk bucket with HTTP `Range`), and Cloudflare Worker + `Space` Durable Object (`worker.ts`, declarative config in `wrangler.jsonc`). Only two environments exist: local dev and production (`velocipod.stf.lol`).
- `scripts/`: `generate.ts`, `check-generated.ts`, `secrets.ts`, `audiobooks.ts` (direct R2 S3 multipart ingestion + `ffmpeg ebur128` LUFS + `library.json` seed), `import-opml.ts`, `wrangler-dev.ts`.
- `app-ios/`: iPhone-only SwiftUI app (`IPHONEOS_DEPLOYMENT_TARGET = 27.0`, `TARGETED_DEVICE_FAMILY = 1`), Swift 6, GRDB + SyncEngine + Feedback.
- Environment variables live in root `.env` (`env-manager` project `velocipod`, `dev` and `prod` environments). Targets: `server`, `app-ios` (`Config/LocalSecrets.xcconfig` + `Config/check-env.sh`), `scripts`.

# Development & Commands

- `bun run start:server` — start local Bun API + sync + media server (zero cloud services).
- `bun run start:ios` (or `cd app-ios && ./scripts/run`) — build, install, and launch iOS app with live rebuild on save.
- Agents run simulators headless: `cd app-ios && ./scripts/run -t "$(agent-simulator udid)" --headless --no-watch` (starts the worktree's server automatically, claims/boots simulator, ad-hoc signs entitlements). Drive simulator only via T3 Code's `device_open` (`agent-device`) and `device_screenshot`.
- `bun run audiobooks import ~/Downloads/audiobooks --env local --only <asin-or-title>` — ingest books into local dev (or `--env prod` for Cloudflare R2 + prod sync space).
- `bun run generate` — regenerate `app-ios/Sources/Core/Sync/Generated/SyncSchema.swift`.
- `bun run lint:ci && bun run typecheck && bun run test && bun run build` — full TypeScript + Wrangler dry-run checks.
- `bun run secrets:push | secrets:github | secrets:check | env:ios` — sync `env-manager` `prod` values to Worker, GitHub Actions, and Release iOS xcconfig.

# Logic and Tests

- `app-ios/Sources/Core` contains pure Swift logic with no UI or device framework imports (enforced by `bun app-ios/scripts/lint-swift.ts`). Xcode compiles `Sources/Core` directly into the `App` target (no `import Core` or `public` boilerplate), while `app-ios/Package.swift` builds `Core` + `CoreTests` so `cd app-ios && swift test` runs in ~1 second on macOS with no simulator.
- Follow the `tests` skill: commit tests only for decided business rules, invariants, and contracts that run in milliseconds in-process.
