# velocipod

Private, single-user audio player for iOS 27+ and macOS 27+ that merges **Overcast** (podcasts) and **Audible** (audiobooks) into one customizable app.

Built strictly for one user — no accounts, onboarding flows, or public distribution overhead.

## What it aims to do

- **Podcasts**: Standard RSS feeds, Overcast-style Smart Playlists, per-podcast episode retention limits, auto-download controls, OPML import, and download-first playback.
- **Audiobooks**: Cloud-backed audiobook library (`.m4b` and multi-file `.mp3`) with selective on-device downloads/offloading so the full library never needs to live on the phone.
- **Audio engine**: Custom real-time DSP with speed control, Smart Speed (dynamic silence compression), and Voice Boost (LUFS loudness normalization + dynamics).
- **UX**: Overcast's focused, low-chrome information architecture rendered natively in iOS 27 / macOS 27 Liquid Glass.
- **Future**: Hook points for integrating a personal podcast ad-extraction pipeline (not implemented yet).

## Running

Requires Bun and Xcode 27 or newer.

```sh
./scripts/run               # build, launch, and relaunch on save
./scripts/run --targets     # list devices and simulators
./scripts/run -t simulator  # or -t mac, -t "iPhone 17"
```

Open [App.xcodeproj](App.xcodeproj) with the shared `App` scheme to debug. Physical devices need signing: pass `--team YOUR_TEAM_ID` or set `SWIFT_RUN_DEVELOPMENT_TEAM`.

## Docs

- [AGENTS.md](AGENTS.md) — product constraints, UX direction, dev workflow, and testing rules.
- [docs/research.md](docs/research.md) — architecture research, Overcast/Audible feature breakdown, DSP design, iCloud vs. Cloudflare trade-offs, and roadmap.
- [.github/CI.md](.github/CI.md) — CI checks.
