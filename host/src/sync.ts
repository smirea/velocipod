import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { bunSqlite } from "sync-engine/bun-sqlite";
import { createSyncClient, type SyncClient, type SyncStatus } from "sync-engine/client";
import type { SqlDriver } from "sync-engine/core";
import { HOST_STATUS_ID, QUEUE_PLAYLIST_ID, schema, SETTINGS_ID } from "../../shared/db/schema";
import {
  DEFAULT_HOST_SETTINGS,
  DEFAULT_PODCAST_SETTINGS,
  type EpisodeMirrorRecord,
  type HarnessInfo,
  type HostSettings,
  type HostStatusRecord,
  type MirrorStatus,
  type PodcastGlobalSettings,
  type PodcastOverrides,
  type SkipSegment,
  type SyncedEpisode,
  type SyncedMediaState,
  type SyncedPodcast,
} from "./types";

const ONE_DAY_MS = 24 * 60 * 60 * 1000;
const DRIVE_FREE_PUBLISH_EPSILON_BYTES = 256 * 1024 * 1024;

function parseJson<T>(raw: unknown, fallback: T): T {
  if (typeof raw !== "string" || !raw) return fallback;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return fallback;
  }
}

export class HostSyncStore {
  readonly driver: SqlDriver;
  readonly client: SyncClient;

  constructor(opts: { dbPath: string; apiUrl: string; ownerToken: string }) {
    if (opts.dbPath !== ":memory:") {
      mkdirSync(dirname(opts.dbPath), { recursive: true });
    }
    this.driver = bunSqlite(opts.dbPath);
    const endpoint = `${opts.apiUrl.replace(/\/+$/, "")}/api`;
    this.client = createSyncClient({
      driver: this.driver,
      schema,
      endpoint,
      token: opts.ownerToken,
      // Hibernated WebSocket pushes wakeups; keepalive ping hits Cloudflare auto-response without waking the DO.
      maxBackoff: 60_000,
      interval: ONE_DAY_MS,
    });
    this.client.migrate();
  }

  start(): void {
    this.client.start();
  }

  stop(): void {
    this.client.stop();
  }

  sync(): Promise<unknown> {
    return this.client.sync();
  }

  status(): SyncStatus {
    return this.client.status();
  }

  onChange(listener: (tables: ReadonlySet<string>) => void): () => void {
    return this.client.onChange(listener);
  }

  onStatus(listener: (status: SyncStatus) => void): () => void {
    return this.client.onStatus(listener);
  }

  readPodcasts(): SyncedPodcast[] {
    return this.driver
      .exec("SELECT id, title, author, is_subscribed, overrides, created_at FROM podcasts")
      .map((row) => ({
        id: String(row.id),
        title: String(row.title ?? ""),
        author: String(row.author ?? ""),
        isSubscribed: Boolean(Number(row.is_subscribed ?? 1)),
        overrides: parseJson<PodcastOverrides>(row.overrides, {}),
        createdAt: String(row.created_at ?? ""),
      }));
  }

  readEpisodes(): SyncedEpisode[] {
    return this.driver
      .exec(
        "SELECT id, podcast_id, title, summary, published_at, duration_seconds, audio_url, audio_size_bytes FROM episodes",
      )
      .map((row) => ({
        id: String(row.id),
        podcastId: String(row.podcast_id ?? ""),
        title: String(row.title ?? ""),
        summary: String(row.summary ?? ""),
        publishedAt: String(row.published_at ?? ""),
        durationSeconds: Number(row.duration_seconds ?? 0),
        audioUrl: String(row.audio_url ?? ""),
        audioSizeBytes: Number(row.audio_size_bytes ?? 0),
      }));
  }

  readMediaStates(): Map<string, SyncedMediaState> {
    const out = new Map<string, SyncedMediaState>();
    for (const row of this.driver.exec(
      "SELECT id, media_kind, position_seconds, is_finished, finished_at, last_heard_at, is_archived, is_manually_added, overrides, updated_at FROM media_state",
    )) {
      const id = String(row.id);
      out.set(id, {
        id,
        mediaKind: row.media_kind === "audiobook" ? "audiobook" : "episode",
        positionSeconds: Number(row.position_seconds ?? 0),
        isFinished: Boolean(Number(row.is_finished ?? 0)),
        finishedAt: row.finished_at ? String(row.finished_at) : null,
        lastHeardAt: row.last_heard_at ? String(row.last_heard_at) : null,
        isArchived: Boolean(Number(row.is_archived ?? 0)),
        isManuallyAdded: Boolean(Number(row.is_manually_added ?? 0)),
        overrides: parseJson<{ priority?: number | null }>(row.overrides, {}),
        updatedAt: String(row.updated_at ?? ""),
      });
    }
    return out;
  }

  readQueueItemIds(): string[] {
    const row = this.driver.exec("SELECT item_ids FROM playlists WHERE id = ?", [QUEUE_PLAYLIST_ID])[0];
    return row ? parseJson<string[]>(row.item_ids, []) : [];
  }

  readPodcastSettings(): PodcastGlobalSettings {
    const row = this.driver.exec("SELECT podcasts FROM settings WHERE id = ?", [SETTINGS_ID])[0];
    const parsed = row ? parseJson<Partial<PodcastGlobalSettings>>(row.podcasts, {}) : {};
    return { ...DEFAULT_PODCAST_SETTINGS, ...parsed };
  }

  readHostSettings(): HostSettings {
    const row = this.driver.exec("SELECT host FROM settings WHERE id = ?", [SETTINGS_ID])[0];
    const parsed = row ? parseJson<Partial<HostSettings>>(row.host, {}) : {};
    return {
      ...DEFAULT_HOST_SETTINGS,
      ...parsed,
      storageCapBytes: parsed.storageCapBytes === undefined ? DEFAULT_HOST_SETTINGS.storageCapBytes : parsed.storageCapBytes,
    };
  }

  readMirrors(): Map<string, EpisodeMirrorRecord> {
    const out = new Map<string, EpisodeMirrorRecord>();
    for (const row of this.driver.exec(
      "SELECT id, status, audio_size_bytes, audio_hash, duration_seconds, integrated_lufs, skip_segments, has_transcript, processed_with, processed_at, error, updated_at FROM episode_mirrors",
    )) {
      const id = String(row.id);
      out.set(id, {
        id,
        status: String(row.status ?? "pending") as MirrorStatus,
        audioSizeBytes: Number(row.audio_size_bytes ?? 0),
        audioHash: String(row.audio_hash ?? ""),
        durationSeconds: Number(row.duration_seconds ?? 0),
        integratedLufs: row.integrated_lufs === null || row.integrated_lufs === undefined ? null : Number(row.integrated_lufs),
        skipSegments: parseJson<SkipSegment[]>(row.skip_segments, []),
        hasTranscript: Boolean(Number(row.has_transcript ?? 0)),
        processedWith: String(row.processed_with ?? ""),
        processedAt: row.processed_at ? String(row.processed_at) : null,
        error: row.error ? String(row.error) : null,
        updatedAt: String(row.updated_at ?? ""),
      });
    }
    return out;
  }

  readHostStatus(): HostStatusRecord | null {
    const row = this.driver.exec(
      "SELECT id, endpoint_url, host_name, drive_name, drive_mounted, drive_total_bytes, drive_free_bytes, archive_used_bytes, archive_episode_count, queue_depth, processing_episode_id, harnesses, last_seen_at, last_error, updated_at FROM host_status WHERE id = ?",
      [HOST_STATUS_ID],
    )[0];
    if (!row) return null;
    return {
      id: String(row.id),
      endpointUrl: String(row.endpoint_url ?? ""),
      hostName: String(row.host_name ?? ""),
      driveName: String(row.drive_name ?? ""),
      driveMounted: Boolean(Number(row.drive_mounted ?? 0)),
      driveTotalBytes: Number(row.drive_total_bytes ?? 0),
      driveFreeBytes: Number(row.drive_free_bytes ?? 0),
      archiveUsedBytes: Number(row.archive_used_bytes ?? 0),
      archiveEpisodeCount: Number(row.archive_episode_count ?? 0),
      queueDepth: Number(row.queue_depth ?? 0),
      processingEpisodeId: row.processing_episode_id ? String(row.processing_episode_id) : null,
      harnesses: parseJson<HarnessInfo[]>(row.harnesses, []),
      lastSeenAt: String(row.last_seen_at ?? ""),
      lastError: row.last_error ? String(row.last_error) : null,
      updatedAt: String(row.updated_at ?? ""),
    };
  }

  upsertMirror(record: EpisodeMirrorRecord): void {
    this.driver.exec(
      `INSERT INTO episode_mirrors (
        id, status, audio_size_bytes, audio_hash, duration_seconds, integrated_lufs,
        skip_segments, has_transcript, processed_with, processed_at, error, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        status = excluded.status,
        audio_size_bytes = excluded.audio_size_bytes,
        audio_hash = excluded.audio_hash,
        duration_seconds = excluded.duration_seconds,
        integrated_lufs = excluded.integrated_lufs,
        skip_segments = excluded.skip_segments,
        has_transcript = excluded.has_transcript,
        processed_with = excluded.processed_with,
        processed_at = excluded.processed_at,
        error = excluded.error,
        updated_at = excluded.updated_at`,
      [
        record.id,
        record.status,
        Math.max(0, Math.round(record.audioSizeBytes)),
        record.audioHash,
        Math.max(0, record.durationSeconds),
        record.integratedLufs,
        JSON.stringify(record.skipSegments),
        record.hasTranscript ? 1 : 0,
        record.processedWith,
        record.processedAt,
        record.error,
        record.updatedAt,
      ],
    );
    this.client.markDirty();
  }

  deleteMirror(id: string): void {
    this.driver.exec("DELETE FROM episode_mirrors WHERE id = ?", [id]);
    this.client.markDirty();
  }

  /**
   * Publishes `host_status` only when a meaningful field changed (or `force` is true), keeping DO sync writes minimal
   * when the host is idle.
   */
  upsertHostStatus(record: HostStatusRecord, force = false): boolean {
    const prev = this.readHostStatus();
    if (!force && prev && !hostStatusChanged(prev, record)) {
      return false;
    }
    this.driver.exec(
      `INSERT INTO host_status (
        id, endpoint_url, host_name, drive_name, drive_mounted, drive_total_bytes, drive_free_bytes,
        archive_used_bytes, archive_episode_count, queue_depth, processing_episode_id,
        harnesses, last_seen_at, last_error, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        endpoint_url = excluded.endpoint_url,
        host_name = excluded.host_name,
        drive_name = excluded.drive_name,
        drive_mounted = excluded.drive_mounted,
        drive_total_bytes = excluded.drive_total_bytes,
        drive_free_bytes = excluded.drive_free_bytes,
        archive_used_bytes = excluded.archive_used_bytes,
        archive_episode_count = excluded.archive_episode_count,
        queue_depth = excluded.queue_depth,
        processing_episode_id = excluded.processing_episode_id,
        harnesses = excluded.harnesses,
        last_seen_at = excluded.last_seen_at,
        last_error = excluded.last_error,
        updated_at = excluded.updated_at`,
      [
        HOST_STATUS_ID,
        record.endpointUrl,
        record.hostName,
        record.driveName,
        record.driveMounted ? 1 : 0,
        Math.max(0, Math.round(record.driveTotalBytes)),
        Math.max(0, Math.round(record.driveFreeBytes)),
        Math.max(0, Math.round(record.archiveUsedBytes)),
        Math.max(0, Math.round(record.archiveEpisodeCount)),
        Math.max(0, Math.round(record.queueDepth)),
        record.processingEpisodeId,
        JSON.stringify(record.harnesses),
        record.lastSeenAt,
        record.lastError,
        record.updatedAt,
      ],
    );
    this.client.markDirty();
    return true;
  }
}

function hostStatusChanged(a: HostStatusRecord, b: HostStatusRecord): boolean {
  if (
    a.endpointUrl !== b.endpointUrl ||
    a.hostName !== b.hostName ||
    a.driveName !== b.driveName ||
    a.driveMounted !== b.driveMounted ||
    a.driveTotalBytes !== b.driveTotalBytes ||
    a.archiveUsedBytes !== b.archiveUsedBytes ||
    a.archiveEpisodeCount !== b.archiveEpisodeCount ||
    a.queueDepth !== b.queueDepth ||
    a.processingEpisodeId !== b.processingEpisodeId ||
    a.lastError !== b.lastError
  ) {
    return true;
  }
  if (Math.abs(a.driveFreeBytes - b.driveFreeBytes) >= DRIVE_FREE_PUBLISH_EPSILON_BYTES) {
    return true;
  }
  return JSON.stringify(a.harnesses) !== JSON.stringify(b.harnesses);
}
