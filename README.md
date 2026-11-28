# velocipod

Private, single-user iOS 27 audio player combining **Overcast** (podcasts) and **Audible** (audiobooks) into one offline-first native app.

## Stack

- **iOS app (`app-ios/`)**: Native SwiftUI (iOS 27, Liquid Glass), custom `AVAudioEngine` DSP (Smart Speed + Voice Boost LUFS), GRDB SQLite + [`smirea/sync-engine`](https://github.com/smirea/sync-engine), shake-to-feedback via [`smirea/feedback-engine`](https://github.com/smirea/feedback-engine) (`a/VelociPod` in ProcrastiMate).
- **Backend & infra (`server/`, `shared/`, `wrangler.jsonc`)**: Single Cloudflare Worker at `https://velocipod.stf.lol` with a SQLite Durable Object (`Space`) for sync, private Cloudflare R2 (`velocipod-media` for immutable audiobooks/covers/PDFs, `velocipod-backups` for daily SQLite dumps), and podcast RSS polling.
- **Environment (`env-manager`)**: Root `.env` schema with `dev` (local) and `prod` environments.

## Running locally

Requires Bun and Xcode 27+.

```sh
bun install
env-manager gen --local
bun run start:server          # local SQLite + disk media bucket on http://127.0.0.1:6161
bun run start:ios             # build, launch, and rebuild on save
```

Ingest audiobooks (local or production R2):

```sh
bun run audiobooks import ~/Downloads/audiobooks --env local --only Antifragile
bun run audiobooks import ~/Downloads/audiobooks --env prod
bun run audiobooks add /path/to/book.m4b --env prod
```

## Docs

- [AGENTS.md](AGENTS.md) — product rules, monorepo layout, workflow, and testing.
- [docs/research.md](docs/research.md) — audio DSP design, Overcast/Audible feature notes, and architecture decisions.
- [.github/CI.md](.github/CI.md) — CI checks.
