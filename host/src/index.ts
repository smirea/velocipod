import { createReadStream, existsSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir, hostname } from "node:os";
import { join } from "node:path";
import { ensureCli, transcribeAudioFile, type TranscriptFile, type TranscriptWord } from "../../scripts/transcripts";
import { DEV_OWNER_TOKEN } from "../../server/src/config";
import { HOST_STATUS_ID } from "../../shared/db/schema";
import { decodePcmWindow, downloadAudioToFile, probeAudioMetrics, refineSkipSegments } from "./audio";
import env from "./env";
import { decisionRows, detectAdsWithGemini, GEMINI_MODEL, geminiStatus } from "./gemini";
import { detectAdsWithHarness, probeHarnesses } from "./harnesses";
import { startHostServer } from "./server";
import {
  ensureArchiveLayout,
  episodeArchivePaths,
  findExistingAudioPath,
  inspectDrive,
  isAdSkippingEnabledForPodcast,
  measureArchive,
  planHostArchive,
  planPendingMirrorSync,
  removeArchivedAudio,
  safeId,
} from "./storage";
import { HostSyncStore } from "./sync";
import type { HarnessInfo, HostSettings, HostStatusRecord, SyncedEpisode } from "./types";

function isLoopbackUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    return parsed.hostname === "127.0.0.1" || parsed.hostname === "localhost" || parsed.hostname === "::1";
  } catch {
    return false;
  }
}

async function detectTailscaleEndpoint(port: number): Promise<string | null> {
  if (!Bun.which("tailscale")) return null;
  try {
    const proc = Bun.spawn(["tailscale", "status", "--json"], { stdout: "pipe", stderr: "ignore" });
    const out = await new Response(proc.stdout).text();
    if ((await proc.exited) !== 0) return null;
    const parsed = JSON.parse(out) as { Self?: { DNSName?: string } };
    const dnsName = parsed.Self?.DNSName?.replace(/\.+$/, "");
    return dnsName ? `https://${dnsName}:${port}` : null;
  } catch {
    return null;
  }
}

async function sha256File(filePath: string): Promise<string> {
  const hasher = new Bun.CryptoHasher("sha256");
  const stream = createReadStream(filePath);
  for await (const chunk of stream) {
    hasher.update(chunk as Uint8Array);
  }
  return hasher.digest("hex");
}

function resolveHarnessChoice(
  settings: HostSettings,
  harnesses: HarnessInfo[],
): { harness: string; model: string; reasoningEffort: string } {
  const chosen = harnesses.find((h) => h.id === settings.harness && h.available);
  const active = chosen ?? harnesses.find((h) => h.available);
  if (!active) {
    throw new Error("No AI CLI harness is available and logged in on this Mac (check Settings › Home Server).");
  }
  const matchedModel = active.models.find((m) => m.id === settings.model) ?? active.models.find((m) => m.id === active.defaultModel) ?? active.models[0];
  if (!matchedModel) {
    throw new Error(`Harness "${active.label}" has no available models.`);
  }
  const effort = matchedModel.reasoningEfforts.includes(settings.reasoningEffort)
    ? settings.reasoningEffort
    : matchedModel.defaultEffort ?? matchedModel.reasoningEfforts[0] ?? "medium";
  return { harness: active.id, model: matchedModel.id, reasoningEffort: effort };
}

async function main() {
  // The host has already read its key. Don't pass it on to CLI harnesses.
  delete process.env.GEMINI_API_KEY;
  const isLocalApi = isLoopbackUrl(env.API_URL);
  if (!isLocalApi && (!env.OWNER_TOKEN || env.OWNER_TOKEN === DEV_OWNER_TOKEN)) {
    throw new Error("OWNER_TOKEN is required when running host against a non-local API_URL.");
  }
  const ownerToken = env.OWNER_TOKEN ?? DEV_OWNER_TOKEN;
  const archiveDir = env.HOST_ARCHIVE_DIR;
  const dbPath =
    env.HOST_DB_PATH ??
    join(homedir(), ".local", "share", "velocipod-host", isLocalApi ? "host-dev.sqlite" : "host.sqlite");

  const endpointUrl = (
    env.HOST_ENDPOINT_URL ??
    (isLocalApi ? `http://127.0.0.1:${env.HOST_PORT}` : (await detectTailscaleEndpoint(env.HOST_PORT)) ?? `http://127.0.0.1:${env.HOST_PORT}`)
  ).replace(/\/+$/, "");
  const hostName = hostname().replace(/\.local$/, "");

  const store = new HostSyncStore({ dbPath, apiUrl: env.API_URL, ownerToken });
  let harnesses: HarnessInfo[] = await probeHarnesses();
  let processingEpisodeId: string | null = null;
  let queueDepth = 0;
  let lastError: string | null = null;
  const failedRetries = new Map<string, number>();
  const requestedIds = new Set<string>();

  const buildStatus = (): HostStatusRecord => {
    const drive = inspectDrive(archiveDir);
    const measured = drive.mounted ? measureArchive(archiveDir) : { usedBytes: 0, audioFiles: new Map() };
    const now = new Date().toISOString();
    return {
      id: HOST_STATUS_ID,
      endpointUrl,
      hostName,
      driveName: drive.driveName,
      driveMounted: drive.mounted,
      driveTotalBytes: drive.totalBytes,
      driveFreeBytes: drive.freeBytes,
      archiveUsedBytes: measured.usedBytes,
      archiveEpisodeCount: measured.audioFiles.size,
      queueDepth,
      processingEpisodeId,
      harnesses: [...harnesses, geminiStatus(env.GEMINI_API_KEY)],
      lastSeenAt: now,
      lastError: drive.mounted ? lastError : drive.error,
      updatedAt: now,
    };
  };

  let currentStatus = buildStatus();
  const publishStatus = (force = false) => {
    currentStatus = buildStatus();
    store.upsertHostStatus(currentStatus, force);
  };

  const reconcileArchiveWithMirrors = () => {
    const drive = ensureArchiveLayout(archiveDir);
    if (!drive.mounted) return;
    const podcasts = new Map(store.readPodcasts().map((p) => [p.id, p]));
    const episodes = new Map(store.readEpisodes().map((e) => [e.id, e]));
    const states = store.readMediaStates();
    const mirrors = store.readMirrors();
    const hostSettings = store.readHostSettings();
    const now = new Date().toISOString();
    for (const mirror of mirrors.values()) {
      const ep = episodes.get(mirror.id);
      const state = states.get(mirror.id);
      const done = Boolean(state && (state.isFinished || state.isArchived));
      const adSkippingEnabled = ep ? isAdSkippingEnabledForPodcast(podcasts.get(ep.podcastId), hostSettings) : false;
      if (mirror.status === "processing") {
        // Recover cleanly if a previous host run was killed mid-episode.
        if (ep && !done && adSkippingEnabled) {
          store.upsertMirror({ ...mirror, status: "pending", error: null, updatedAt: now });
          requestedIds.add(mirror.id);
        } else if (!mirror.processedAt && mirror.audioSizeBytes === 0) {
          store.deleteMirror(mirror.id);
        } else {
          store.upsertMirror({ ...mirror, status: "evicted", error: null, updatedAt: now });
        }
      } else if (mirror.status === "pending") {
        if (ep && !done && adSkippingEnabled) requestedIds.add(mirror.id);
      } else if (mirror.status === "ready" && ep) {
        const audioPath = findExistingAudioPath(archiveDir, ep.podcastId, ep.id, ep.audioUrl);
        if (!audioPath) {
          store.upsertMirror({ ...mirror, status: "evicted", audioSizeBytes: 0, updatedAt: now });
        }
      }
    }
  };

  let working = false;
  let rerunRequested = false;

  const scheduleWork = () => {
    if (working) {
      rerunRequested = true;
      return;
    }
    void runWorkLoop();
  };

  async function processEpisode(episode: SyncedEpisode) {
    const drive = ensureArchiveLayout(archiveDir);
    if (!drive.mounted) {
      lastError = drive.error;
      publishStatus();
      return;
    }

    const now = new Date().toISOString();
    const podcasts = new Map(store.readPodcasts().map((p) => [p.id, p]));
    const podcast = podcasts.get(episode.podcastId);
    const existingMirror = store.readMirrors().get(episode.id);
    const paths = episodeArchivePaths(archiveDir, episode.podcastId, episode.id, episode.audioUrl);
    const tmpDir = join(archiveDir, "tmp");

    processingEpisodeId = episode.id;
    store.upsertMirror({
      id: episode.id,
      status: "processing",
      audioSizeBytes: existingMirror?.audioSizeBytes ?? 0,
      audioHash: existingMirror?.audioHash ?? "",
      durationSeconds: existingMirror?.durationSeconds ?? episode.durationSeconds,
      integratedLufs: existingMirror?.integratedLufs ?? null,
      skipSegments: existingMirror?.skipSegments ?? [],
      hasTranscript: existingMirror?.hasTranscript ?? false,
      processedWith: existingMirror?.processedWith ?? "",
      processedAt: existingMirror?.processedAt ?? null,
      error: null,
      updatedAt: now,
    });
    publishStatus();

    const startedMs = performance.now();
    try {
      const settings = store.readHostSettings();
      const gemini = settings.adStrategy === "gemini";
      const key = env.GEMINI_API_KEY;
      if (gemini && !key) throw new Error("Gemini Decision 2 requires GEMINI_API_KEY on the Mac host.");
      // 1. Download canonical audio onto the external drive (or reuse if already present).
      let audioPath = findExistingAudioPath(archiveDir, episode.podcastId, episode.id, episode.audioUrl);
      let sizeBytes: number;
      let sha256: string;
      if (audioPath && statSync(audioPath).size > 0) {
        sizeBytes = statSync(audioPath).size;
        sha256 = existingMirror?.audioHash || (await sha256File(audioPath));
      } else {
        const tempPart = join(tmpDir, `${safeId(episode.id)}.part`);
        const downloaded = await downloadAudioToFile(episode.audioUrl, tempPart, paths.audio);
        audioPath = paths.audio;
        sizeBytes = downloaded.sizeBytes;
        sha256 = downloaded.sha256;
      }

      // 2. Measure duration & loudness once with ffprobe/ffmpeg.
      const metrics = await probeAudioMetrics(audioPath);
      const durationSeconds = metrics.durationSeconds > 0 ? metrics.durationSeconds : episode.durationSeconds;

      // 3. Local transcription with FluidAudio (reuse cached transcript/words if already on disk for this hash).
      let transcript: TranscriptFile;
      let words: TranscriptWord[];
      let cachedOk = false;
      if (existsSync(paths.transcript) && existsSync(paths.words) && existsSync(paths.meta)) {
        try {
          const prevMeta = JSON.parse(readFileSync(paths.meta, "utf8")) as { audioHash?: string };
          if (prevMeta.audioHash === sha256) {
            transcript = JSON.parse(readFileSync(paths.transcript, "utf8")) as TranscriptFile;
            words = JSON.parse(readFileSync(paths.words, "utf8")) as TranscriptWord[];
            cachedOk = true;
          }
        } catch {
          cachedOk = false;
        }
      }

      if (!cachedOk) {
        await ensureCli();
        const result = await transcribeAudioFile(audioPath, join(tmpDir, "transcribe"), safeId(episode.id));
        transcript = result.transcript;
        words = result.words;
        writeFileSync(paths.transcript, JSON.stringify(transcript));
        writeFileSync(paths.words, JSON.stringify(words));
        writeFileSync(paths.meta, JSON.stringify({ id: episode.id, audioHash: sha256 }, null, 2));
      }

      const segments = gemini ? decisionRows(transcript!.segments, words!) : transcript!.segments;
      const podcastTitle = podcast?.title ?? "Podcast";
      let candidates;
      let processedWith: string;
      if (gemini) {
        candidates = await detectAdsWithGemini(key!, `${podcastTitle} — ${episode.title}`, segments);
        processedWith = GEMINI_MODEL;
      } else {
        const choice = resolveHarnessChoice(settings, harnesses);
        candidates = await detectAdsWithHarness({
          ...choice,
          segments,
          meta: { podcastTitle, podcastAuthor: podcast?.author ?? "", episodeTitle: episode.title, summary: episode.summary },
          workDir: join(tmpDir, "harness"),
          episodeId: safeId(episode.id),
        });
        processedWith = `${choice.harness}/${choice.model}/${choice.reasoningEffort}`;
      }

      const skipSegments = await refineSkipSegments(
        candidates,
        segments,
        words!,
        durationSeconds,
        (s, e) => decodePcmWindow(audioPath!, s, e),
        gemini ? "protectSpeech" : "harness",
      );

      const processedAt = new Date().toISOString();
      writeFileSync(
        paths.meta,
        JSON.stringify(
          {
            id: episode.id,
            audioHash: sha256,
            audioSizeBytes: sizeBytes,
            durationSeconds,
            integratedLufs: metrics.integratedLufs,
            skipSegments,
            processedWith,
            processedAt,
          },
          null,
          2,
        ),
      );

      failedRetries.delete(episode.id);
      requestedIds.delete(episode.id);
      lastError = null;
      store.upsertMirror({
        id: episode.id,
        status: "ready",
        audioSizeBytes: sizeBytes,
        audioHash: sha256,
        durationSeconds,
        integratedLufs: metrics.integratedLufs,
        skipSegments,
        hasTranscript: true,
        processedWith,
        processedAt,
        error: null,
        updatedAt: processedAt,
      });

      const elapsed = ((performance.now() - startedMs) / 1000).toFixed(1);
      const adSeconds = skipSegments.reduce((sum, s) => sum + (s.endSeconds - s.startSeconds), 0).toFixed(0);
      console.log(
        `[host] Ready: "${episode.title}" (${skipSegments.length} ad break(s), ${adSeconds}s, ${processedWith}, ${elapsed}s)`,
      );
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const retries = (failedRetries.get(episode.id) ?? 0) + 1;
      failedRetries.set(episode.id, retries);
      requestedIds.delete(episode.id);
      lastError = `Failed "${episode.title}": ${message}`;
      console.error(`[host] ${lastError}`);
      store.upsertMirror({
        id: episode.id,
        status: "failed",
        audioSizeBytes: existingMirror?.audioSizeBytes ?? 0,
        audioHash: existingMirror?.audioHash ?? "",
        durationSeconds: existingMirror?.durationSeconds ?? episode.durationSeconds,
        integratedLufs: existingMirror?.integratedLufs ?? null,
        skipSegments: existingMirror?.skipSegments ?? [],
        hasTranscript: existsSync(paths.transcript),
        processedWith: existingMirror?.processedWith ?? "",
        processedAt: existingMirror?.processedAt ?? null,
        error: message.slice(0, 400),
        updatedAt: new Date().toISOString(),
      });
    } finally {
      processingEpisodeId = null;
      publishStatus();
    }
  }

  async function runWorkLoop() {
    working = true;
    try {
      do {
        rerunRequested = false;
        const drive = ensureArchiveLayout(archiveDir);
        if (!drive.mounted) {
          queueDepth = 0;
          publishStatus();
          return;
        }

        const podcasts = store.readPodcasts();
        const episodes = store.readEpisodes();
        const episodesById = new Map(episodes.map((e) => [e.id, e]));
        const states = store.readMediaStates();
        const queueItemIds = store.readQueueItemIds();
        const mirrors = store.readMirrors();
        const podcastSettings = store.readPodcastSettings();
        const hostSettings = store.readHostSettings();
        const measured = measureArchive(archiveDir);

        const plan = planHostArchive({
          podcasts,
          episodes,
          states,
          queueItemIds,
          mirrors,
          failedRetries,
          requestedIds,
          podcastSettings,
          hostSettings,
          archiveUsedBytes: measured.usedBytes,
          driveFreeBytes: drive.freeBytes,
          now: new Date(),
        });

        // Evict over-cap archived audio first.
        if (plan.toEvict.length > 0) {
          const evictedAt = new Date().toISOString();
          for (const id of plan.toEvict) {
            const ep = episodesById.get(id);
            const mirror = mirrors.get(id);
            if (ep) removeArchivedAudio(archiveDir, ep.podcastId, ep.id, ep.audioUrl);
            if (mirror) {
              store.upsertMirror({ ...mirror, status: "evicted", audioSizeBytes: 0, updatedAt: evictedAt });
            }
          }
          console.log(`[host] Evicted ${plan.toEvict.length} archived episode(s) to respect drive cap.`);
        }

        const pendingSync = planPendingMirrorSync(plan.toProcess, processingEpisodeId, mirrors);
        const pendingAt = new Date().toISOString();
        for (const id of pendingSync.toMarkPending) {
          const ep = episodesById.get(id);
          const existing = mirrors.get(id);
          store.upsertMirror({
            id,
            status: "pending",
            audioSizeBytes: existing?.audioSizeBytes ?? 0,
            audioHash: existing?.audioHash ?? "",
            durationSeconds: existing?.durationSeconds ?? ep?.durationSeconds ?? 0,
            integratedLufs: existing?.integratedLufs ?? null,
            skipSegments: existing?.skipSegments ?? [],
            hasTranscript: existing?.hasTranscript ?? false,
            processedWith: existing?.processedWith ?? "",
            processedAt: existing?.processedAt ?? null,
            error: null,
            updatedAt: pendingAt,
          });
        }
        for (const id of pendingSync.toDeletePending) {
          store.deleteMirror(id);
        }
        for (const id of pendingSync.toEvictPending) {
          const existing = mirrors.get(id);
          if (existing) {
            store.upsertMirror({ ...existing, status: "evicted", audioSizeBytes: 0, updatedAt: pendingAt });
          }
        }

        queueDepth = plan.toProcess.length;
        publishStatus();

        const nextId = plan.toProcess[0];
        if (nextId) {
          const nextEp = episodesById.get(nextId);
          if (nextEp) {
            await processEpisode(nextEp);
            rerunRequested = true; // Re-evaluate plan after each finished episode.
          }
        }
      } while (rerunRequested);
    } finally {
      working = false;
    }
  }

  const server = startHostServer({
    port: env.HOST_PORT,
    ownerToken,
    archiveDir,
    getStatus: () => {
      currentStatus = buildStatus();
      return currentStatus;
    },
    getEpisode: (id) => store.readEpisodes().find((e) => e.id === id),
    getMirror: (id) => store.readMirrors().get(id),
    onRequestProcess: (episodeId) => {
      failedRetries.delete(episodeId);
      requestedIds.add(episodeId);
      const existing = store.readMirrors().get(episodeId);
      const ep = store.readEpisodes().find((e) => e.id === episodeId);
      if (ep && existing?.status !== "ready" && existing?.status !== "processing" && existing?.status !== "pending") {
        store.upsertMirror({
          id: episodeId,
          status: "pending",
          audioSizeBytes: existing?.audioSizeBytes ?? 0,
          audioHash: existing?.audioHash ?? "",
          durationSeconds: existing?.durationSeconds ?? ep.durationSeconds,
          integratedLufs: existing?.integratedLufs ?? null,
          skipSegments: existing?.skipSegments ?? [],
          hasTranscript: existing?.hasTranscript ?? false,
          processedWith: existing?.processedWith ?? "",
          processedAt: existing?.processedAt ?? null,
          error: null,
          updatedAt: new Date().toISOString(),
        });
        if (working) {
          queueDepth = Math.max(queueDepth + 1, requestedIds.size);
          publishStatus();
        }
      }
      scheduleWork();
    },
    onRefreshHarnesses: async () => {
      harnesses = await probeHarnesses();
      publishStatus(true);
      return currentStatus;
    },
  });

  store.onChange((tables) => {
    if (tables.has("podcasts") || tables.has("settings")) {
      const podcasts = new Map(store.readPodcasts().map((p) => [p.id, p]));
      const episodes = new Map(store.readEpisodes().map((e) => [e.id, e]));
      const hostSettings = store.readHostSettings();
      for (const id of requestedIds) {
        const ep = episodes.get(id);
        if (ep && !isAdSkippingEnabledForPodcast(podcasts.get(ep.podcastId), hostSettings)) {
          requestedIds.delete(id);
        }
      }
    }
    if (
      tables.has("episodes") ||
      tables.has("podcasts") ||
      tables.has("media_state") ||
      tables.has("playlists") ||
      tables.has("settings")
    ) {
      scheduleWork();
    }
  });

  // Only check local mount state every 60s when the drive is disconnected (zero network traffic).
  const driveWatch = setInterval(() => {
    if (!currentStatus.driveMounted && inspectDrive(archiveDir).mounted) {
      console.log(`[host] External drive "${currentStatus.driveName}" mounted — resuming.`);
      reconcileArchiveWithMirrors();
      scheduleWork();
    }
  }, 60_000);

  console.log(
    `Velocipod host listening on http://127.0.0.1:${server.port} (endpoint ${endpointUrl}, archive ${archiveDir}, sync ${env.API_URL})`,
  );
  console.log(
    `Harnesses: ${harnesses.map((h) => `${h.id}=${h.available ? `ready(${h.models.length})` : "unavailable"}`).join(", ")}`,
  );

  try {
    await store.sync();
  } catch (error) {
    console.warn(`[host] Initial sync failed (will retry on live reconnect): ${error instanceof Error ? error.message : String(error)}`);
  }
  reconcileArchiveWithMirrors();
  publishStatus(true);
  store.start();
  scheduleWork();

  const shutdown = () => {
    console.log("[host] Shutting down…");
    clearInterval(driveWatch);
    store.stop();
    server.stop(true);
    process.exit(0);
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}

main().catch((error) => {
  console.error(error instanceof Error ? error.stack ?? error.message : error);
  process.exit(1);
});
