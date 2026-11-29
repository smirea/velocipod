---
project: a/VelociPod
gc: agent-t3-worktree gc --repo .
teardown: agent-t3-worktree teardown
ship: pr-ship --merge
---

Repo config for the global `task-orchestrator` skill (`~/code/ai-files/skills/task-orchestrator/`). Its `scripts/check-config.ts` validates this file.

# Orchestrator

- `AGENTS.md` holds the product, UX, and architecture decisions. `docs/research.md` is background research. There are no other decision docs.
- Most tasks arrive from the app's Feedback editor (Share › ProcrastiMate) with an annotated image and `feedback.json`, which names each component's source file and line. `procrastimate images` downloads both. Titles start with a number (`1 Listen Feedback: …`): it orders Stefan's captures, not priority.
- Natural areas, one per `app-ios/Sources/App/<Feature>` folder: Listen (the home list), Podcasts (tab, detail, add-podcast sheet, playlists), Audiobooks, Player (mini player and Now Playing sheet), Playback (the audio engine and `AudioSessionController`, which owns remote commands and Now Playing info), Downloads and storage, Settings, plus `server/` and `scripts/`. Every task that restructures the same screen goes in one job.
- Clients a job can cover: iPhone, server.
- Usual shared work: a change to `shared/db/schema.ts` (additive only), a new `DesignSystem/` component several screens adopt (a row style, swipe actions in `RowSwipe.swift`), a sync or server capability.
- Every iPhone job needs a simulator and counts toward the cap of 3 at once.
- Human-only tasks: none usual. A check on a physical iPhone (Bluetooth or CarPlay controls, lock-screen remote commands, background audio, real downloads over cellular) is never a task: it goes in the child's `verification` and your final summary.
- Known shared failures: a simulator runtime that stopped booting; a red master CI on the Swift job.

# Worker

## Setup

- `AGENTS.md` is the whole rulebook: read it before anything else, including the Feedback accessibility skill it names for any SwiftUI screen, row, card, or chart you change.
- Your worktree builds from the schema defaults and syncs with its own local Bun server over `.data/<checkout>.sqlite` and a local disk media bucket, on its own ports from `.env.override`. Nothing is shared with the main checkout. Seed podcasts with `bun scripts/import-opml.ts` and audiobooks with `bun run audiobooks import … --env local` when the screen you change needs data.

## Verification: boot a simulator only to look at the app

The Mac runs many jobs at once, and each booted simulator slows all of them. Climb this ladder and stop at the first rung that proves the change, but a change to what Stefan sees or taps always reaches rung 3, and you tap it.

1. Rules and pure logic in `app-ios/Sources/Core`: `cd app-ios && swift test` (about a second, no simulator). Write a test only for a rule the tests skill admits. Server and scripts: `bun run lint:ci && bun run typecheck && bun run test && bun run build`.
2. Does the app compile for iOS: `xcodebuild build -project app-ios/App.xcodeproj -scheme App -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO -derivedDataPath app-ios/DerivedData/simulator -clonedSourcePackagesDirPath app-ios/DerivedData/SourcePackages` (no boot). Skip it when rung 3 runs next. Use it after every rebase, and as the check for a Swift conflict when `pr-ship` exits 2.
3. UI behavior: `cd app-ios && ./scripts/run -t "$(agent-simulator udid)" --headless --no-watch` starts your server, claims and boots your simulator, builds, and launches. If it exits 3 the Mac was busy: rerun it. Drive it only with T3's device tools (`device_list`, `device_open`, then the exact `agent-device` command it returns; tap by label with `press 'label="Save"' --settle`). Finish logic and server work first and batch every check into one session, so the simulator boots once, late.

- Shut it down as soon as you have what you need: `agent-device close`, `device_close` with `shutdown: true`, then `./scripts/run --stop`.
- Device-only checks: a simulator can't prove Bluetooth/CarPlay/lock-screen remote commands, background audio behavior, or real cellular downloads. Prove the logic with tests, show what the simulator can (Control Center's Now Playing, state after relaunch), and name the device check in `verification`.
- Upgrade check for entitlements, `Info.plist`, signing, or the stored schema: install master's build on your simulator (from a throwaway `git worktree add`), then yours over it, and launch with the existing data.
- New calls to `UserDefaults`, disk space, file timestamps, or boot time need `app-ios/Sources/App/PrivacyInfo.xcprivacy` updated, or App Store Connect rejects the build.

## PR

- Add the changelog entry before you push, with every task from your brief's `# Tasks being addressed`, passing each one's `[title](link)` line whole so the app can show the title: `bun scripts/changelog.ts add "<what changed, in Stefan's words, one line>" --task "[<task title>](<task link>)" [--task …] [--desc "<one short sentence, only when the title needs it>"]`. Pre-push and CI fail a PR that changes shipped code without one; `--internal` covers a refactor with no visible change (AGENTS.md › Changelog).
- After changing `shared/db/schema.ts`, run `bun run generate` and commit `app-ios/Sources/Core/Sync/Generated/SyncSchema.swift`. Schema changes are additive only. Two schema PRs conflict in that file: the one that merges second takes master's copy, rebases, and reruns `bun run generate`. Never hand-merge it.

## After the merge

- A push to `master` deploys the Worker after CI passes, so a server change is live once master's CI run for your merge is green. A merge touching `app-ios/` also starts `testflight.yml` after a 10-minute debounce; wait for that run and report `merged` only once it succeeds.
- A Worker secret goes on the Worker with `bun run secrets:push` after its `env-manager up`. If master's deploy already failed on `verify-secrets`, `gh run rerun --failed <run>`, and report `merged` only once it succeeds.
