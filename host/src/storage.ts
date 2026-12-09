import { existsSync, mkdirSync, readdirSync, rmSync, statfsSync, statSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import type {
  EpisodeMirrorRecord,
  HostSettings,
  PodcastGlobalSettings,
  SyncedEpisode,
  SyncedMediaState,
  SyncedPodcast,
} from "./types";

const SENTINEL_FILE = ".velocipod-archive";
const ESTIMATED_BYTES_PER_SECOND = 16_000;
const FALLBACK_EPISODE_BYTES = 60 * 1024 * 1024;
const MAX_FAILED_RETRIES = 3;

export type DriveInspection = {
  driveName: string;
  volumeRoot: string;
  mounted: boolean;
  totalBytes: number;
  freeBytes: number;
  error: string | null;
};

export type ArchivePaths = {
  dir: string;
  audio: string;
  transcript: string;
  words: string;
  meta: string;
};

export function volumeInfoForPath(archiveDir: string): { volumeRoot: string; driveName: string; isExternalVolume: boolean } {
  const normalized = resolve(archiveDir);
  const parts = normalized.split("/").filter(Boolean);
  if (parts[0] === "Volumes" && parts[1]) {
    return {
      volumeRoot: `/Volumes/${parts[1]}`,
      driveName: parts[1],
      isExternalVolume: true,
    };
  }
  return {
    volumeRoot: normalized,
    driveName: basename(normalized),
    isExternalVolume: false,
  };
}

/**
 * Verifies the external volume is actually mounted before allowing any write, so an unplugged drive
 * can never silently spill gigabytes of podcast audio onto the internal SSD.
 */
export function inspectDrive(archiveDir: string): DriveInspection {
  const { volumeRoot, driveName, isExternalVolume } = volumeInfoForPath(archiveDir);
  if (isExternalVolume) {
    if (!existsSync(volumeRoot)) {
      return {
        driveName,
        volumeRoot,
        mounted: false,
        totalBytes: 0,
        freeBytes: 0,
        error: `External drive "${driveName}" is not mounted at ${volumeRoot}.`,
      };
    }
    try {
      const volStat = statSync(volumeRoot);
      const parentStat = statSync("/Volumes");
      if (volStat.dev === parentStat.dev) {
        return {
          driveName,
          volumeRoot,
          mounted: false,
          totalBytes: 0,
          freeBytes: 0,
          error: `External drive "${driveName}" is not mounted (${volumeRoot} is on the boot volume).`,
        };
      }
    } catch (error) {
      return {
        driveName,
        volumeRoot,
        mounted: false,
        totalBytes: 0,
        freeBytes: 0,
        error: error instanceof Error ? error.message : String(error),
      };
    }
  } else if (!existsSync(archiveDir)) {
    mkdirSync(archiveDir, { recursive: true });
  }

  try {
    const fs = statfsSync(isExternalVolume ? volumeRoot : archiveDir);
    const blockSize = Number(fs.bsize);
    const totalBytes = Number(fs.blocks) * blockSize;
    const freeBytes = Number(fs.bavail) * blockSize;
    return {
      driveName,
      volumeRoot,
      mounted: true,
      totalBytes: Math.max(0, Math.floor(totalBytes)),
      freeBytes: Math.max(0, Math.floor(freeBytes)),
      error: null,
    };
  } catch (error) {
    return {
      driveName,
      volumeRoot,
      mounted: false,
      totalBytes: 0,
      freeBytes: 0,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

export function ensureArchiveLayout(archiveDir: string): DriveInspection {
  const info = inspectDrive(archiveDir);
  if (!info.mounted) return info;
  mkdirSync(join(archiveDir, "tmp"), { recursive: true });
  mkdirSync(join(archiveDir, "podcasts"), { recursive: true });
  const sentinel = join(archiveDir, SENTINEL_FILE);
  if (!existsSync(sentinel)) {
    writeFileSync(sentinel, `velocipod-host archive created ${new Date().toISOString()}\n`);
  }
  return info;
}

export function safeId(id: string): string {
  return id.replace(/[^a-zA-Z0-9._-]/g, "_");
}

const AUDIO_EXTENSIONS = new Set([".mp3", ".m4a", ".mp4", ".aac", ".wav", ".ogg", ".opus"]);

export function audioExtensionForUrl(audioUrl?: string): string {
  if (!audioUrl) return ".mp3";
  const path = audioUrl.split("?")[0]?.toLowerCase() ?? "";
  for (const ext of AUDIO_EXTENSIONS) {
    if (path.endsWith(ext)) return ext;
  }
  return ".mp3";
}

export function episodeArchivePaths(
  archiveDir: string,
  podcastId: string,
  episodeId: string,
  audioUrl?: string,
): ArchivePaths {
  const dir = join(archiveDir, "podcasts", safeId(podcastId));
  const base = safeId(episodeId);
  const ext = audioExtensionForUrl(audioUrl);
  return {
    dir,
    audio: join(dir, `${base}${ext}`),
    transcript: join(dir, `${base}.transcript.json`),
    words: join(dir, `${base}.words.json`),
    meta: join(dir, `${base}.meta.json`),
  };
}

export function findExistingAudioPath(archiveDir: string, podcastId: string, episodeId: string, audioUrl?: string): string | null {
  const primary = episodeArchivePaths(archiveDir, podcastId, episodeId, audioUrl).audio;
  if (existsSync(primary)) return primary;
  const dir = join(archiveDir, "podcasts", safeId(podcastId));
  const base = safeId(episodeId);
  for (const ext of AUDIO_EXTENSIONS) {
    const candidate = join(dir, `${base}${ext}`);
    if (existsSync(candidate)) return candidate;
  }
  return null;
}

export function measureArchive(archiveDir: string): { usedBytes: number; audioFiles: Map<string, { path: string; sizeBytes: number }> } {
  const podcastsDir = join(archiveDir, "podcasts");
  const audioFiles = new Map<string, { path: string; sizeBytes: number }>();
  let usedBytes = 0;
  if (!existsSync(podcastsDir)) return { usedBytes: 0, audioFiles };

  for (const showEntry of readdirSync(podcastsDir, { withFileTypes: true })) {
    if (!showEntry.isDirectory() || showEntry.name.startsWith(".")) continue;
    const showDir = join(podcastsDir, showEntry.name);
    for (const file of readdirSync(showDir, { withFileTypes: true })) {
      if (!file.isFile() || file.name.startsWith(".")) continue;
      const fullPath = join(showDir, file.name);
      try {
        const size = statSync(fullPath).size;
        usedBytes += size;
        for (const ext of AUDIO_EXTENSIONS) {
          if (file.name.endsWith(ext)) {
            const epId = file.name.slice(0, -ext.length);
            audioFiles.set(epId, { path: fullPath, sizeBytes: size });
            break;
          }
        }
      } catch {
        // Ignore transient files disappearing during cleanup.
      }
    }
  }
  return { usedBytes, audioFiles };
}

export function removeArchivedAudio(archiveDir: string, podcastId: string, episodeId: string, audioUrl?: string): void {
  const existing = findExistingAudioPath(archiveDir, podcastId, episodeId, audioUrl);
  if (existing) rmSync(existing, { force: true });
}

export type HostArchivePlanInput = {
  podcasts: SyncedPodcast[];
  episodes: SyncedEpisode[];
  states: Map<string, SyncedMediaState>;
  queueItemIds: string[];
  mirrors: Map<string, EpisodeMirrorRecord>;
  failedRetries: Map<string, number>;
  requestedIds: Set<string>;
  podcastSettings: PodcastGlobalSettings;
  hostSettings: HostSettings;
  archiveUsedBytes: number;
  driveFreeBytes: number;
  now: Date;
};

export type HostArchivePlan = {
  /** Episode IDs to download & process, highest priority first. */
  toProcess: string[];
  /** Episode IDs whose archived `.audio` should be evicted to respect the external drive cap. */
  toEvict: string[];
  effectiveCapBytes: number | null;
};

type ArchiveRank = {
  protected: number; // 2 = queued/requested, 1 = in-progress, 0 = other
  isDone: boolean;
  isUnsubscribed: boolean;
  priority: number;
  recencyMs: number;
  id: string;
};

function compareRankAsc(a: ArchiveRank, b: ArchiveRank): number {
  // Lower rank = evicted first; higher rank = downloaded first.
  if (a.protected !== b.protected) return a.protected - b.protected;
  if (a.isDone !== b.isDone) return a.isDone ? -1 : 1;
  if (a.isUnsubscribed !== b.isUnsubscribed) return a.isUnsubscribed ? -1 : 1;
  if (a.priority !== b.priority) return a.priority - b.priority;
  if (a.recencyMs !== b.recencyMs) return a.recencyMs - b.recencyMs;
  return b.id.localeCompare(a.id);
}

function isInProgress(state: SyncedMediaState | undefined): boolean {
  return Boolean(state && !state.isFinished && !state.isArchived && state.positionSeconds > 5);
}

function isDone(state: SyncedMediaState | undefined): boolean {
  return Boolean(state && (state.isFinished || state.isArchived));
}

function estimateBytes(episode: SyncedEpisode): number {
  if (episode.audioSizeBytes > 0) return episode.audioSizeBytes;
  if (episode.durationSeconds > 0) return Math.round(episode.durationSeconds * ESTIMATED_BYTES_PER_SECOND);
  return FALLBACK_EPISODE_BYTES;
}

export function isAdSkippingEnabledForPodcast(
  podcast: SyncedPodcast | undefined,
  hostSettings: HostSettings,
): boolean {
  return podcast?.overrides?.adSkipping ?? hostSettings.adSkippingEnabled;
}

/**
 * Mirrors Velocipod's podcast retention & storage budget logic for the home Mac's external drive:
 * - Downloads the same episodes the iPhone wants (keep window for auto-download shows + queue + in-progress + manual/requested)
 *   for podcasts with ad skipping enabled (inheriting the global setting unless overridden per show).
 * - Keeps finished/archived episodes archived on the external drive until the configured drive cap or free-space floor is reached.
 * - When over cap, evicts oldest finished/archived episodes first, then unsubscribed, then oldest low-priority unplayed.
 */
export function planHostArchive(input: HostArchivePlanInput): HostArchivePlan {
  const podcastsById = new Map(input.podcasts.map((p) => [p.id, p]));
  const episodesById = new Map(input.episodes.map((e) => [e.id, e]));
  const episodesByPodcast = new Map<string, SyncedEpisode[]>();
  for (const ep of input.episodes) {
    const list = episodesByPodcast.get(ep.podcastId) ?? [];
    list.push(ep);
    episodesByPodcast.set(ep.podcastId, list);
  }
  const activeQueue = new Set(input.queueItemIds.filter((id) => !isDone(input.states.get(id))));

  const rankOf = (id: string): ArchiveRank => {
    const ep = episodesById.get(id);
    const podcast = ep ? podcastsById.get(ep.podcastId) : undefined;
    const state = input.states.get(id);
    const done = isDone(state);
    const engaged = isInProgress(state);
    const prot = activeQueue.has(id) || input.requestedIds.has(id) ? 2 : engaged ? 1 : 0;
    const itemPriority = state?.overrides?.priority ?? 1;
    const showPriority = podcast?.overrides?.priority ?? 1;
    const priority = itemPriority !== 1 ? itemPriority : showPriority;
    const publishedMs = ep ? Date.parse(ep.publishedAt) || 0 : 0;
    const recencyMs = done
      ? Date.parse(state?.finishedAt ?? state?.updatedAt ?? "") || publishedMs
      : engaged
        ? Date.parse(state?.lastHeardAt ?? "") || publishedMs
        : publishedMs;
    return {
      protected: prot,
      isDone: done,
      isUnsubscribed: podcast ? !podcast.isSubscribed : true,
      priority,
      recencyMs,
      id,
    };
  };

  const skipsAdsForEpisode = (ep: SyncedEpisode | undefined): boolean =>
    Boolean(ep && isAdSkippingEnabledForPodcast(podcastsById.get(ep.podcastId), input.hostSettings));

  // Determine episodes the host wants archived.
  const wantedIds = new Set<string>();
  for (const id of input.requestedIds) {
    if (episodesById.has(id)) wantedIds.add(id);
  }
  for (const id of activeQueue) {
    if (skipsAdsForEpisode(episodesById.get(id))) wantedIds.add(id);
  }
  for (const [id, state] of input.states) {
    const ep = episodesById.get(id);
    if (state.mediaKind !== "episode" || !skipsAdsForEpisode(ep)) continue;
    if (!isDone(state) && (isInProgress(state) || state.isManuallyAdded)) {
      wantedIds.add(id);
    }
  }

  for (const podcast of input.podcasts) {
    const autoDownload =
      podcast.isSubscribed &&
      isAdSkippingEnabledForPodcast(podcast, input.hostSettings) &&
      (podcast.overrides.autoDownload ?? input.podcastSettings.autoDownloadNewEpisodes);
    if (!autoDownload) continue;
    const showEpisodes = [...(episodesByPodcast.get(podcast.id) ?? [])].sort((a, b) => {
      if (a.publishedAt !== b.publishedAt) return b.publishedAt.localeCompare(a.publishedAt);
      return a.id.localeCompare(b.id);
    });
    if (!showEpisodes.length) continue;

    const keepLimit = podcast.overrides.keepLimit ?? input.podcastSettings.defaultKeepLimit;
    const unplayed = showEpisodes.filter((ep) => !isDone(input.states.get(ep.id)));
    const window = keepLimit === 0 ? unplayed : unplayed.slice(0, keepLimit);
    const newestId = showEpisodes[0]!.id;
    const subscribedMs = Date.parse(podcast.createdAt) || 0;

    for (const ep of window) {
      const pubMs = Date.parse(ep.publishedAt) || 0;
      if (pubMs >= subscribedMs || ep.id === newestId) {
        wantedIds.add(ep.id);
      }
    }
  }

  // Cap accounting (same math as StoragePlanner).
  const diskCap = input.archiveUsedBytes + Math.max(0, input.driveFreeBytes - input.hostSettings.freeSpaceFloorBytes);
  const effectiveCap = input.hostSettings.storageCapBytes !== null
    ? Math.min(input.hostSettings.storageCapBytes, diskCap)
    : diskCap;

  const readyMirrors = [...input.mirrors.values()].filter((m) => m.status === "ready");
  const pool = readyMirrors
    .filter((m) => rankOf(m.id).protected === 0)
    .sort((a, b) => compareRankAsc(rankOf(a.id), rankOf(b.id)));

  let committed = input.archiveUsedBytes;
  const toEvict: string[] = [];
  let highestEvicted: ArchiveRank | null = null;

  const evictOne = (mirror: EpisodeMirrorRecord) => {
    toEvict.push(mirror.id);
    committed = Math.max(0, committed - Math.max(0, mirror.audioSizeBytes));
    const r = rankOf(mirror.id);
    if (!highestEvicted || compareRankAsc(r, highestEvicted) > 0) {
      highestEvicted = r;
    }
  };

  while (committed > effectiveCap && pool.length > 0) {
    evictOne(pool.shift()!);
  }

  const candidates = [...wantedIds]
    .filter((id) => {
      const ep = episodesById.get(id);
      if (!ep || !ep.audioUrl) return false;
      const mirror = input.mirrors.get(id);
      if (mirror?.status === "ready" || mirror?.status === "processing") return false;
      const retries = input.failedRetries.get(id) ?? 0;
      if (mirror?.status === "failed" && retries >= MAX_FAILED_RETRIES && !input.requestedIds.has(id)) {
        return false;
      }
      return true;
    })
    .sort((a, b) => compareRankAsc(rankOf(b), rankOf(a)));

  const toProcess: string[] = [];
  for (const id of candidates) {
    const ep = episodesById.get(id)!;
    const rank = rankOf(id);
    if (highestEvicted && compareRankAsc(rank, highestEvicted) <= 0) continue;
    const needed = estimateBytes(ep);
    const overflow = committed + needed - effectiveCap;
    if (overflow <= 0) {
      toProcess.push(id);
      committed += needed;
      continue;
    }
    let freed = 0;
    let count = 0;
    while (count < pool.length && freed < overflow && compareRankAsc(rankOf(pool[count]!.id), rank) < 0) {
      freed += Math.max(0, pool[count]!.audioSizeBytes);
      count += 1;
    }
    if (freed < overflow) continue;
    for (let i = 0; i < count; i++) {
      evictOne(pool.shift()!);
    }
    toProcess.push(id);
    committed += needed;
  }

  return {
    toProcess,
    toEvict,
    effectiveCapBytes: Number.isFinite(effectiveCap) ? effectiveCap : null,
  };
}

export type PendingMirrorSyncPlan = {
  /** Episode IDs waiting behind the active job that should be published as `status: "pending"`. */
  toMarkPending: string[];
  /** Stale `pending` mirror IDs that left the plan with no prior metadata and can be removed. */
  toDeletePending: string[];
  /** Stale `pending` mirror IDs that had prior archived metadata and should revert to `evicted`. */
  toEvictPending: string[];
};

export function planPendingMirrorSync(
  planToProcess: string[],
  processingEpisodeId: string | null,
  mirrors: Map<string, EpisodeMirrorRecord>,
): PendingMirrorSyncPlan {
  const queuedSet = new Set(planToProcess);
  const nextActiveId = processingEpisodeId ?? planToProcess[0] ?? null;
  const toMarkPending: string[] = [];
  for (const id of planToProcess) {
    if (id === nextActiveId) continue;
    const existing = mirrors.get(id);
    if (existing?.status === "pending" || existing?.status === "processing" || existing?.status === "ready") {
      continue;
    }
    toMarkPending.push(id);
  }

  const toDeletePending: string[] = [];
  const toEvictPending: string[] = [];
  for (const mirror of mirrors.values()) {
    if (mirror.status !== "pending") continue;
    if (queuedSet.has(mirror.id) || mirror.id === processingEpisodeId) continue;
    if (!mirror.processedAt && mirror.audioSizeBytes === 0) {
      toDeletePending.push(mirror.id);
    } else {
      toEvictPending.push(mirror.id);
    }
  }

  return { toMarkPending, toDeletePending, toEvictPending };
}
