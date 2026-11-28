# Velocipod — Technical Research & Architecture Plan

This document captures the research, trade-offs, and architectural blueprint for Velocipod: a private, single-user iOS 27+ / macOS 27+ app combining **Overcast** (podcasts) and **Audible** (audiobooks).

---

## 1. Product Feature Inventory (What to Build)

### 1.1 Podcasts (Overcast Parity)
- **Feed ingestion & migration**:
  - Standard RSS 2.0 / Atom podcast feeds with iTunes (`<itunes:*>`) and Podcasting 2.0 tags (`<podcast:chapters>`, `<podcast:transcript>`, per-episode artwork).
  - **Overcast Extended OPML import** (day-1 migration): Overcast exports custom attributes (`overcastId`, `played`, `progress`, `userUpdatedDate`, playlist definitions), letting you migrate subscriptions, played history, and in-progress positions in one shot.
  - Conditional HTTP GET (`ETag` / `If-None-Match`, `Last-Modified` / `If-Modified-Since`) so feed polling returns `304 Not Modified` when unchanged.
- **Download & storage policies** (Global defaults + per-podcast overrides):
  - **Auto-download**: Off (manual), Wi-Fi only, or Wi-Fi + Cellular.
  - **Episode limit ("Keep")**: Latest 1, 2, 3, 5, 10, 20, or All unplayed — configurable globally and per podcast.
  - **Auto-delete played**: Immediately on completion, after 24 hours, or manual.
  - **Protection rules**: Manually downloaded episodes and partially played (in-progress) episodes are exempt from automatic limit eviction until finished or manually deleted.
  - **Download-first playback**: Download to local storage before/as playback begins (rather than naive HTTP Range streaming) to defeat Dynamic Ad Insertion (DAI) bugs — see Section 3.1.
- **Per-podcast overrides**:
  - Auto-download, episode limit, auto-delete rule.
  - Speed, Smart Speed toggle/level, Voice Boost toggle.
  - Intro skip (`skip first N seconds`) and outro skip (`skip last N seconds`).
  - Sort order (newest/oldest first), new-episode notifications, and playlist priority.
- **Queue & Smart Playlists**:
  - Dedicated **Queue** ("Play Next" / "Play Last") plus customizable **Smart Playlists** (include/exclude shows, pin priority podcasts to top, filter by unplayed/downloaded, sort order, color + icon).
  - Swipe gestures on episode rows (mark played, delete download, add to queue, play next).

### 1.2 Audiobooks (Audible Parity)
- **Formats & metadata**:
  - Single-file `.m4b` / `.m4a` (AAC with embedded cover art, title, author, narrator, series, description, and chapters).
  - Multi-file audiobook folders (`.mp3` / `.m4a` per chapter/part, sorted naturally, presented as one logical book with chapter boundaries).
  - **Critical `.m4b` chapter gotcha**: Tools like FFmpeg and Audible exporters (e.g., Libation) frequently write **Nero `chpl` atoms** in `moov.udta`, whereas Apple's `AVAsset.load(.availableChapterLocales)` **only reads QuickTime `chap` text tracks** and silently returns 0 chapters for Nero-only files. `Core` should include a lightweight pure-Swift MP4 atom parser (~100 lines) as a fallback for `chpl` chapters, plus ID3 `CHAP` frames for MP3 podcasts/audiobooks.
- **Selective storage**:
  - Full library catalog visible on phone (cover art, author, series, progress, duration, chapter list) **without downloading audio files**.
  - Explicit **Download** / **Offload** per book (offload deletes local audio while preserving progress, bookmarks, and catalog metadata).
- **Audiobook-specific listening ergonomics**:
  - Chapter list with per-chapter progress and speed-adjusted time remaining (both **time left in chapter** and **time left in book**).
  - Timestamped **Bookmarks / Notes** (synced across devices).
  - Separate default playback settings from podcasts (e.g., 1.3x + Voice Boost + Smart Speed off or gentle for audiobooks vs. 1.8x + Smart Speed on for podcasts), overridable per book.
  - Library filtering & grouping: In Progress, Downloaded, Unstarted, Finished, Series, Author.

### 1.3 Shared Playback & OS Integration
- **Smart Resume**: Automatically rewind 1–3 seconds after pausing or an audio interruption so resuming never clips the first word.
- **Undo Large Seek**: Temporary floating "Undo" pill in the player whenever you scrub or skip significantly (Overcast's safeguard against pocket/CarPlay/AirPods mis-taps — especially critical in 20-hour audiobooks).
- **Sleep Timer**: Fixed minutes (5/10/15/30/45/60), End of Chapter, or End of Episode, with gentle 5-second volume fade-out.
- **System Audio**: `AVAudioSession` category `.playback`, mode `.spokenAudio` (auto-pauses instead of ducking during navigation/Siri prompts, then resumes cleanly).
- **Now Playing & Hardware Controls**: `MPNowPlayingInfoCenter` (title, chapter/show, artwork, speed-adjusted elapsed/duration, playback rate) + `MPRemoteCommandCenter` (AirPods, Lock Screen, Control Center, Bluetooth car controls, customizable skip forward/back intervals e.g. 15s / 30s / 45s).
- **CarPlay note**: Bluetooth + Now Playing works automatically with zero special entitlements. A native CarPlay dashboard UI (`CPTemplateApplicationScene`) requires Apple's manual approval for the `com.apple.developer.carplay-audio` entitlement (free to request with a paid Individual Apple Developer account; typically takes 1–2 weeks).

---

## 2. UX Direction: Overcast + Liquid Glass

Targeting **iOS 27+ and macOS 27+** lets us adopt Apple's Liquid Glass design system natively with zero backwards-compatibility shims:

- **Information architecture (Overcast-inspired, unified for Podcasts + Audiobooks)**:
  - **Low-chrome, high-signal Home**: Prominent color-coded Playlist / Smart Queue pills at the top, followed by active Podcasts & In-Progress Audiobooks, with fast switching between **Listen / Playlists**, **Podcasts**, **Audiobooks**, and **Downloads/Search** via a minimal native `TabView`.
  - **Liquid Glass floating mini-player**: Use SwiftUI's `.tabViewBottomAccessory` paired with `.tabBarMinimizeBehavior(.onScrollDown)` so the mini-player floats naturally above the tab bar and smoothly collapses inline on scroll (matching Apple Music / Podcasts ergonomics while keeping Overcast's density). Read `@Environment(\.tabViewBottomAccessoryPlacement)` to adapt between `.expanded` and `.inline` layouts.
  - **Slide-up Now Playing sheet**:
    - Presented as a fluid sheet with artwork, chapter title, scrubber (with chapter ticks and future ad-skip markers), playback controls, and floating Undo-Seek toast.
    - Horizontal swipe / segmented Liquid Glass switcher inside the sheet for:
      1. **Player** (artwork, speed-adjusted remaining time, primary transport controls, quick speed/effects pills)
      2. **Chapters & Bookmarks** (chapter list with remaining time, one-tap bookmark button)
      3. **Show Notes / Info** (sanitized HTML/Markdown notes with clickable timestamps, episode/book metadata)
      4. **Audio Effects** (live Speed slider, Smart Speed toggle/strength, Voice Boost toggle, per-show/per-book vs. global toggle, time-saved stats)
  - **Liquid Glass usage discipline**:
    - Use `.glassEffect(_:in:)` and `GlassEffectContainer` for floating chrome, transport pill groups, speed/effects controls, and sheets — **never** stack glass over glass or apply glass to dense scrolling content rows.
    - On macOS 27, map the same views cleanly to a `NavigationSplitView` sidebar + persistent bottom Liquid Glass player bar.

---

## 3. Audio Engine & Overcast-Style DSP ("The Magic")

### 3.1 Why `AVPlayer` Is Not Enough (and Why Download-First Wins)
- **Why not `AVPlayer` + `MTAudioProcessingTap`?**
  - `MTAudioProcessingTap` enforces a **1:1 input-to-output frame contract** per render cycle. True Smart Speed compresses silence by outputting *fewer* frames than it reads, which breaks CoreMedia's presentation clock and causes drift, stutter, or dropouts. It also does not support HLS streams.
- **Why download-first beats live HTTP streaming for podcasts (the DAI lesson):**
  - Overcast's 2024 rewrite dropped live streaming specifically because **Dynamic Ad Insertion (DAI)** splices different-length ads on every HTTP request. If an episode buffers/retries mid-stream or resumes later via a new HTTP Range request, the byte offsets shift — causing audio jumps, repeated segments, and broken resume/chapter positions.
  - Downloading the episode once to local disk (optionally starting playback progressively as soon as enough bytes land) guarantees deterministic seeking, rock-solid offline playback, low battery use, and exact timeline alignment for future ad-skip ranges.

### 3.2 Recommended Playback Graph (`AVAudioEngine` + `Accelerate`/`vDSP`)
Build a dedicated audio engine in Swift (with zero heap allocations or locks on the real-time render thread):

```text
[ Local Audio File (AVAudioFile / ExtAudioFile) ]
            │  (background decode thread + SkipSegment jump/crossfade)
            ▼
[ Lock-Free PCM Ring Buffer ]
            │
            ▼
[ Smart Speed DSP (vDSP silence analysis + smooth pause compression) ]
            │
            ▼
[ Pitch-Preserving Time Scaler (AVAudioUnitTimePitch or unified WSOLA) ]
            │
            ▼
[ Voice Boost DSP (High-pass -> BS.1770 LUFS AGC/Compressor -> Vocal EQ -> Limiter) ]
            │
            ▼
[ AVAudioEngine.mainMixerNode -> Output ]
```

### 3.3 How Overcast's Smart Speed Works (and How We Build It)
Overcast's Smart Speed does **not** bluntly delete silence (which creates clicks and robotic, breathless speech). Instead:
1. **Frame analysis (20 ms windows)**: Compute frame energy with `vDSP_rmsqv` (optionally band-limited to ~200 Hz–4 kHz speech frequencies so mic hum doesn't count as speech).
2. **Adaptive noise floor**: Track a slow-moving minimum RMS floor so poorly recorded shows with background hiss or room tone still compress pauses reliably.
3. **Speech hysteresis & padding**: Require a minimum pause duration (e.g., >150 ms) before engaging compression and preserve ~80–100 ms of leading/trailing silence around words so consonants and breaths sound completely natural.
4. **Proportional compression (not hard cuts)**: Compress qualifying silences smoothly (e.g., 2.5x–4x via overlap-add / WSOLA micro-crossfades) instead of dropping them to 0 ms. Natural cadence survives while shaving ~10–20% off talk shows ("a free speed increment").
5. **Music / ambience guard**: Back off when spectral/energy variance indicates sustained music or ambience (prevents warping podcast theme music or audiobook soundscapes).
6. **Time-saved accounting**: Accumulate `(inputFrames - outputFrames) / sampleRate` to report exact Smart Speed time saved (plus speed-up time saved and, later, ad-skip time saved).

*Implementation phasing*: Start with a clean `AVAudioSourceNode` + `AVAudioUnitTimePitch` (for constant speed) + vDSP silence-compression ring buffer in front of it. If desired later, unify constant speed and Smart Speed into a single WSOLA/Sonic C stage to eliminate double time-stretching.

### 3.4 How Overcast's Voice Boost 2 Works (and How We Build It)
Overcast's Voice Boost 2 implements mastering-grade loudness normalization based on **ITU-R BS.1770-4 (LUFS)** targeting **-14 LUFS** (matching iOS Siri/navigation volume so quiet shows remain audible in cars/noisy environments without blowing out your ears):
1. **High-pass filter (~80 Hz)** via `vDSP_biquad`: strips rumble and plosive thumps before loudness measurement.
2. **K-weighting + sliding-window loudness (ITU-R BS.1770-4)**: Two cascaded biquad filters (high-shelf + high-pass) followed by mean-square energy over a ~400 ms–1 s sliding window (with a quiet gate so silence doesn't crank background hiss!).
3. **Smooth auto-gain + gentle dynamic compressor**: Applies makeup gain toward -14 LUFS with slow release (prevents audible pumping/breathing) and soft-knee compression (~2.5:1) to even out quiet vs. loud co-hosts.
4. **Subtle vocal presence EQ** (+1.5–2.5 dB shelf around 2–4 kHz, optional/tunable) + **brickwall true-peak limiter (-1 dBTP)** so sudden laughter or shouts never clip.

*Keep DSP math testable*: Put the pure frame-level analyzers (noise floor tracker, silence classifier, BS.1770 biquad coefficients, LUFS gain computer, skip-range resolver) in `Sources/Core` so `swift test` verifies them in milliseconds without audio hardware.

---

## 4. Pushback & Deep Dive: iCloud Drive Folder for Audiobooks

The initial idea — *"point the app at an iCloud Drive folder and drop new audiobooks in there"* — has great desktop UX, **but hits four real iOS platform traps** that we should face head-on before committing to it.

### 4.1 The Four Gotchas of an Arbitrary iCloud Drive Folder on iOS
1. **The Metadata Trap (biggest problem)**:
   - A 15-hour `.m4b` is 500 MB–1.5 GB. Its title, author, narrator, cover art, duration, and chapters live inside its binary MP4 `moov` atom.
   - When an iCloud Drive file is evicted (cloud-only `.icloud` stub) on iOS, **you cannot byte-range read the header**. Opening it with `AVAsset` or `FileHandle` forces iCloud to download the **entire 1 GB+ file**.
   - Without a separate metadata index, your phone either shows bare filenames with no covers/chapters, or triggers a multi-gigabyte download storm just to render your library.
2. **No streaming / partial reads**:
   - `FileManager.startDownloadingUbiquitousItem(at:)` downloads the entire file before playback can start. (Acceptable if you're happy with Audible-style download-before-play, just not instant-start.)
3. **Arbitrary picked folder (`UIDocumentPickerViewController`) vs. App iCloud Container**:
   - **Arbitrary picked folder**: Security-scoped bookmarks **do not sync** across devices (must re-pick on iPhone and Mac), can break on reinstall, and `NSMetadataQuery` does not cleanly monitor arbitrary external folders for `.icloud` stubs and download progress.
   - **App's own public iCloud Drive container** (`iCloud Drive/Velocipod/`, via `NSUbiquitousContainerIsDocumentScopePublic = true` + `NSUbiquitousContainerSupportedFolderLevels = Any`): Still visible in Finder and Files.app so you can drag-and-drop books straight into `iCloud Drive/Velocipod/Audiobooks/`, **without** security-scoped bookmark headaches, and with full `NSMetadataQuery` support for discovering cloud-only stubs and tracking download percentages.
4. **iCloud daemon quirks on 1 GB+ files**:
   - `FileManager.evictUbiquitousItem(at:)` **must never be called inside `NSFileCoordinator`** (it can deadlock).
   - iOS can unpredictably stall large iCloud Drive downloads or evict files under storage pressure unless actively copied/pinned in app storage.

### 4.2 Concrete Alternatives for Audiobooks

| Approach | How you add books | Browse without downloading? | Play speed / Reliability | Ops / Cost |
| :--- | :--- | :--- | :--- | :--- |
| **A. App iCloud Drive Container + Synced Index** | Drag `.m4b` or MP3 folder into `iCloud Drive/Velocipod/Audiobooks/` in Finder | **Yes**, once the Mac app (or a tiny Mac script) indexes metadata + compressed cover into CloudKit / sidecar JSON | Download-before-play; relies on Apple's iCloud Drive daemon for 1 GB transfers | **$0**, zero servers, pure Apple |
| **B. Cloudflare R2 + Tiny Worker (+ Mac dropzone/CLI)** | Drop into a watched Mac folder or run `velocipod-add book.m4b` (auto-applies `-movflags +faststart`, extracts metadata/chapters/cover, uploads to R2) | **Yes** (instant rich catalog from Worker/DO/CloudKit) | **Best**: rock-solid `URLSession` background downloads, instant local offload, AND supports HTTP `Range` streaming if wanted | **Free up to 10 GB** ($0.015/GB/mo after, **$0 egress**); 1 tiny Worker |
| **C. Arbitrary picked iCloud Drive folder** | Pick any existing iCloud folder in Files | **No** (metadata trap + broken cross-device bookmarks) | Most fragile (`evict`/stub quirks) | **$0**, not recommended |

**Pushback verdict**: Avoid **Option C** (arbitrary picked folder). Choose **Option A** (App's public iCloud Drive folder `iCloud Drive/Velocipod/Audiobooks/` + Mac-indexed lightweight catalog) if you want zero backend on day 1, **or Option B (Cloudflare R2)** if you want rock-solid large-file downloads/streaming AND want the exact same storage layer ready for future ad-processed podcasts. Either way, keep an `AudiobookStorage` protocol in `Core` so switching or supporting both is clean.

---

## 5. Future-Proofing: Podcast Ad Extraction (Design Only, Not Yet Implemented)

### 5.1 The Critical DAI Invariant
Because modern podcasts use **Dynamic Ad Insertion (DAI)**, two downloads of the same RSS enclosure URL often contain **different ad lengths at different offsets**.
- If an external script downloads Episode X, detects an ad at `12:04–13:18`, and your phone separately downloads Episode X from the RSS URL, the timestamps may be off by 15–60 seconds and skip actual content.
- **Invariant**: The audio bytes played by Velocipod **must be the exact canonical file** that the ad-extraction pipeline analyzed (verified by SHA-256 or served from the same processed R2 object).

### 5.2 Non-Destructive Skip Ranges vs. Spliced Audio
Because we own the player, **non-destructive skip ranges** are strictly superior to cutting audio destructively with `ffmpeg`:
- The pipeline stores the canonical audio (in R2 or local/iCloud) **plus** a tiny JSON array of `SkipSegment(start, end, kind: .ad, confidence, label)`.
- Velocipod's audio engine smoothly crossfades right over ad ranges during playback, renders subtle markers on the scrubber bar, and lets you **tap to listen back** if the detector ever has a false positive.
- We can also optionally support an `overrideAudioURL` if you ever want to serve pre-spliced audio instead.

### 5.3 Cloudflare Runtime Constraint to Keep in Mind
- Cloudflare Workers have a **128 MB RAM limit** and short CPU budgets (10 ms CPU on Free, up to 30 s/5 min on Paid) — they are great for **orchestrating** (cron RSS polling, calling external transcription/LLM APIs, storing results in R2/DO), not for running local `whisper.cpp` or `ffmpeg` directly.
- Heavy local processing (if your existing script runs local transcription/`ffmpeg`) can run on a Mac cron/daemon or Cloudflare Containers and push `{canonical audio + skip-segments JSON}` to R2/Worker (or CloudKit).

### 5.4 Minimal Design Seams to Include Now
Without building ad extraction yet, include two tiny fields in `Core` models from day 1:
- `SkipSegment` (`startSeconds`, `endSeconds`, `kind: intro | outro | ad | manual`, `enabled`) supported natively by the playback engine's scheduler.
- `Episode.audioSourceOverrideURL: URL?` and `Episode.contentHash: String?` so a future pipeline can either swap the canonical audio URL or attach verified skip segments cleanly.

---

## 6. Infrastructure Overview & Trade-Offs

For a single private user, **simplicity beats scale**. Here are the three clean infrastructure shapes:

### Option 1 — Pure Apple / iCloud (Zero Backend)
- **State sync** (subscriptions, episode/book progress, playback settings, playlists, bookmarks, audiobook metadata index): **CloudKit Private Database** via `CKSyncEngine` + local SQLite (or SwiftData + CloudKit).
  - *Note on `CKSyncEngine` vs. SwiftData CloudKit*: SwiftData's automatic CloudKit sync is fastest to ship for a single user, but imposes rigid schema rules (all properties optional/defaulted, no `.unique`, opaque debugging). `CKSyncEngine` + local SQLite (e.g., GRDB or raw SQLite) keeps `Core` pure Swift with deterministic conflict resolution (e.g., "furthest or most-recently-updated playback position wins") and trivial debugging.
- **Audiobooks**: App's public iCloud Drive container (`iCloud Drive/Velocipod/Audiobooks/`) + Mac-side/first-download metadata indexing into CloudKit.
- **Podcast RSS refresh**: On-device (`BGAppRefreshTask` + foreground conditional GET).
- **Trade-offs**:
  - `+` $0/month, zero servers, zero secrets/auth, Apple manages sync.
  - `-` `BGAppRefreshTask` scheduling is opportunistic (iOS decides when to wake the app — no instant new-episode push alerts); iCloud Drive 1 GB audiobook downloads can occasionally stall and can't stream; when ad extraction arrives, you still need a place to host canonical audio + skip data.

### Option 2 — Hybrid: Apple App + Thin Cloudflare Backend (Best All-Around)
- **Sync & Catalog API**: One **Cloudflare Worker** + one **SQLite-backed Durable Object** (a single DO is a personal SQLite database with sub-50 ms writes, WebSocket/JSON sync, and built-in alarms).
  - *Cloudflare Free Tier*: 100k Worker req/day, 100k DO req/day, 5M row reads/day, 100k row writes/day, 5 GB DO storage — massively more than 1 user will ever touch.
- **Audiobooks & Canonical Podcast Audio**: **Cloudflare R2** (10 GB free forever, $0.015/GB-month above that, **$0 egress**). Supports HTTP `Range` requests (make sure `.m4b` files have `-movflags +faststart` and R2 custom domain respects strong ETags for `AVURLAsset` if streaming).
- **RSS Polling & Future Ad Extraction**: Worker Cron Trigger polls your feeds every 15–30 minutes using conditional GETs, records new episodes in the DO, and (later) triggers your ad-extraction workflow on configured shows and stores canonical audio + skip JSON in R2 before your phone even wakes up.
- **Auth**: A single static bearer token managed via `env-manager` (plus optional Cloudflare Access / mTLS if exposed publicly).
- **Trade-offs**:
  - `+` Solves audiobook metadata + reliable downloads + optional streaming; gives Overcast-grade background RSS polling; provides the exact home your future ad-extraction pipeline needs; effectively $0–$2/month.
  - `-` Adds one small TypeScript/Bun Worker directory + R2 bucket to deploy/maintain; adding audiobooks uses a CLI/Mac app uploader (or watched Mac folder script) rather than raw iCloud Drive.

### Option 3 — Phased Hybrid (Start Pure iCloud, Add Cloudflare When Needed)
- **Phase 1 (MVP)**: Pure Apple — local SQLite/`CKSyncEngine` (or SwiftData) + App iCloud Drive Container for audiobooks + on-device RSS polling. Zero ops while building the hard part (player, DSP, UI).
- **Phase 2 (Ad Extraction & Upgraded Audiobook Storage)**: Introduce the Cloudflare Worker + R2 + DO only when adding the ad-extraction pipeline (or earlier if iCloud Drive proves annoying for large `.m4b` files), plugging cleanly into `Core`'s storage/feed protocols.

### Recommendation
- If you want to get listening **as fast as possible with zero server setup**: pick **Option 3** (start with Pure iCloud + App Ubiquity Container `iCloud Drive/Velocipod/Audiobooks/`, behind clean protocols in `Core`), and bring in Cloudflare Worker + R2 when we wire up ad extraction.
- If you **already know** you want instant/rock-solid audiobook downloads (or streaming) and will wire up ad extraction soon: **Option 2** (Cloudflare R2 + single SQLite Durable Object + Worker) is genuinely simple for one user and avoids building iCloud Drive stub/eviction/indexer machinery twice.

---

## 7. Suggested Implementation Roadmap

1. **Milestone 1 — Core Models & Audio Engine (`Core` + `App`)**:
   - Unified media domain models (`Podcast`, `Episode`, `Audiobook`, `Chapter`, `Bookmark`, `SkipSegment`, `PlaybackSettings`, `RetentionPolicy`) in `Core` with unit tests (`swift test`).
   - `AVAudioEngine` playback engine with `AVAudioSourceNode`, `AVAudioUnitTimePitch`, `AVAudioSession (.spokenAudio)`, `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`, Smart Resume, Undo Large Seek, and Sleep Timer.
   - Pure-Swift `.m4b` Nero `chpl` + QuickTime chapter extractor and ID3 `CHAP` parser.
2. **Milestone 2 — Podcasts (Overcast Core)**:
   - RSS/Atom + Podcasting 2.0 parser in `Core` + Overcast Extended OPML importer.
   - `URLSession` background download manager enforcing global & per-podcast auto-download, episode keep-limits, auto-delete, and manual/in-progress protection.
   - Smart Playlists + Queue logic in `Core`.
3. **Milestone 3 — Audiobooks & Storage Backend**:
   - Chosen audiobook backend (App iCloud Drive Container + Mac indexer, OR Cloudflare R2 + Worker), selective download/offload UI, multi-file MP3 folder merging, bookmarks, chapter remaining-time display.
4. **Milestone 4 — Overcast-Grade DSP (Smart Speed & Voice Boost)**:
   - `vDSP` adaptive noise floor + smooth silence compression (Smart Speed) with music guard and cumulative time-saved counter.
   - ITU-R BS.1770-4 LUFS loudness normalization (-14 LUFS) + gentle compressor + vocal presence + true-peak limiter (Voice Boost).
5. **Milestone 5 — Liquid Glass Polish & Cross-Device Sync**:
   - Full Liquid Glass UI pass on iOS 27 & macOS 27 (`.tabViewBottomAccessory`, `.tabBarMinimizeBehavior(.onScrollDown)`, glass Now Playing sheets & effects drawer).
   - Cross-device state sync (CloudKit `CKSyncEngine` or Cloudflare DO), optional CarPlay entitlement request.
6. **Milestone 6 (Later) — Podcast Ad Extraction Integration**:
   - Connect existing ad-extraction script via canonical audio + non-destructive `SkipSegment` pipeline.
