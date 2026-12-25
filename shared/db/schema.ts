import { integer, real, sqliteTable, text } from "drizzle-orm/sqlite-core";
import { defineSchema } from "sync-engine/core";
import { z } from "zod";

/**
 * Single source of truth for Velocipod's synced SQLite tables across the Cloudflare Durable Object,
 * local Bun server, and iOS GRDB client.
 *
 * Ownership split prevents `put` overwrites:
 * - `audiobooks` and `episodes` are catalog tables written only by the import script and RSS poller.
 * - `media_state`, `podcasts` (user overrides), `playlists`, `bookmarks`, and `settings` are user-owned.
 * - Server RSS poll bookkeeping (`_podcast_polls`) and device downloads (`local_media`) stay outside sync.
 */

const json = (name: string) => text(name, { mode: "json" });
const bool = (name: string) => integer(name, { mode: "boolean" });

export const SETTINGS_ID = "settings";
export const QUEUE_PLAYLIST_ID = "queue";
export const HOST_STATUS_ID = "primary";

export const MEDIA_KINDS = ["audiobook", "episode"] as const;
export const PLAYLIST_KINDS = ["queue", "smart"] as const;
export const PLAYLIST_SORTS = ["newest", "oldest", "manual", "shortest", "longest"] as const;
export const MIRROR_STATUSES = ["pending", "processing", "ready", "evicted", "failed"] as const;
export const SKIP_SEGMENT_KINDS = ["intro", "outro", "ad", "sponsor", "manual"] as const;

export const audiobooks = sqliteTable("audiobooks", {
  /** ASIN for Audible exports, or deterministic UUIDv8 for other sources. */
  id: text("id").primaryKey(),
  title: text("title").notNull(),
  subtitle: text("subtitle").notNull().default(""),
  authors: json("authors").notNull().default([]),
  narrators: json("narrators").notNull().default([]),
  series: json("series").notNull().default([]),
  genres: json("genres").notNull().default([]),
  description: text("description").notNull().default(""),
  publisher: text("publisher").notNull().default(""),
  publishedYear: text("published_year").notNull().default(""),
  asin: text("asin"),
  isbn: text("isbn"),
  durationSeconds: real("duration_seconds").notNull().default(0),
  /** Immutable content-addressed R2 object key: `audiobooks/<id>/<sha256>.m4b`. */
  audioKey: text("audio_key").notNull(),
  audioSizeBytes: integer("audio_size_bytes").notNull().default(0),
  audioHash: text("audio_hash").notNull().default(""),
  sampleRateHz: integer("sample_rate_hz").notNull().default(44100),
  /** Integrated loudness in LUFS measured once via ffmpeg ebur128 at ingestion time. */
  integratedLufs: real("integrated_lufs"),
  coverKey: text("cover_key"),
  pdfKey: text("pdf_key"),
  /** Immutable `audiobooks/<id>/<sha256>.json` written by `scripts/transcripts.ts`; see `Transcript.swift` for the format. */
  transcriptKey: text("transcript_key"),
  /** `[{ id, title, startSeconds, endSeconds }]` */
  chapters: json("chapters").notNull().default([]),
  createdAt: text("created_at").notNull(),
  updatedAt: text("updated_at").notNull(),
});

export const podcasts = sqliteTable("podcasts", {
  /** Random UUID so feed URL redirects never change the podcast identity. */
  id: text("id").primaryKey(),
  feedUrl: text("feed_url").notNull(),
  title: text("title").notNull(),
  author: text("author").notNull().default(""),
  description: text("description").notNull().default(""),
  artworkUrl: text("artwork_url"),
  isSubscribed: bool("is_subscribed").notNull().default(true),
  /** Pinned shows sort first on the Podcasts tab. A column, not an override, so "Reset to Defaults" keeps it. */
  isPinned: bool("is_pinned").notNull().default(false),
  /** When the user last opened this show's page; recent unfinished episodes newer than this highlight its badge. */
  lastViewedAt: text("last_viewed_at"),
  /** `PodcastOverrides`: playback, ad skipping, retention, auto-download, cellular, intro/outro skip, priority. */
  overrides: json("overrides").notNull().default({}),
  createdAt: text("created_at").notNull(),
  updatedAt: text("updated_at").notNull(),
});

export const episodes = sqliteTable("episodes", {
  /** Deterministic UUIDv8 hashed from `(podcastId, guid)` by the server poller. */
  id: text("id").primaryKey(),
  podcastId: text("podcast_id").notNull(),
  guid: text("guid").notNull(),
  title: text("title").notNull(),
  /** Sanitized show notes capped at 16 KB. */
  summary: text("summary").notNull().default(""),
  publishedAt: text("published_at").notNull(),
  durationSeconds: real("duration_seconds").notNull().default(0),
  audioUrl: text("audio_url").notNull(),
  audioSizeBytes: integer("audio_size_bytes").notNull().default(0),
  artworkUrl: text("artwork_url"),
  chaptersUrl: text("chapters_url"),
  transcriptUrl: text("transcript_url"),
  createdAt: text("created_at").notNull(),
});

/** Keyed by `audiobook.id` or `episode.id` so catalog refreshes never clobber user progress or overrides. */
export const mediaState = sqliteTable("media_state", {
  id: text("id").primaryKey(),
  mediaKind: text("media_kind", { enum: MEDIA_KINDS }).notNull(),
  positionSeconds: real("position_seconds").notNull().default(0),
  isFinished: bool("is_finished").notNull().default(false),
  finishedAt: text("finished_at"),
  lastHeardAt: text("last_heard_at"),
  timeListenedSeconds: real("time_listened_seconds").notNull().default(0),
  rating: integer("rating"),
  isFavorite: bool("is_favorite").notNull().default(false),
  isArchived: bool("is_archived").notNull().default(false),
  isManuallyAdded: bool("is_manually_added").notNull().default(false),
  /** `MediaOverrides`: per-item speed, smartSpeed, voiceBoost, cellularOverride, priority. */
  overrides: json("overrides").notNull().default({}),
  updatedAt: text("updated_at").notNull(),
});

export const playlists = sqliteTable("playlists", {
  id: text("id").primaryKey(),
  name: text("name").notNull(),
  kind: text("kind", { enum: PLAYLIST_KINDS }).notNull().default("smart"),
  color: text("color").notNull().default("orange"),
  icon: text("icon").notNull().default("list.bullet"),
  sortOrder: text("sort_order", { enum: PLAYLIST_SORTS }).notNull().default("newest"),
  position: integer("position").notNull().default(0),
  /** `PlaylistRules` for smart playlists. */
  rules: json("rules").notNull().default({}),
  /** Ordered media IDs for manual queue (`["<mediaId>", ...]`). */
  itemIds: json("item_ids").notNull().default([]),
  createdAt: text("created_at").notNull(),
  updatedAt: text("updated_at").notNull(),
});

export const bookmarks = sqliteTable("bookmarks", {
  id: text("id").primaryKey(),
  mediaKind: text("media_kind", { enum: MEDIA_KINDS }).notNull(),
  mediaId: text("media_id").notNull(),
  positionSeconds: real("position_seconds").notNull().default(0),
  endPositionSeconds: real("end_position_seconds"),
  title: text("title").notNull().default(""),
  note: text("note").notNull().default(""),
  createdAt: text("created_at").notNull(),
  updatedAt: text("updated_at").notNull(),
});

export const settings = sqliteTable("settings", {
  id: text("id").primaryKey(),
  playback: json("playback").notNull().default({}),
  storage: json("storage").notNull().default({}),
  podcasts: json("podcasts").notNull().default({}),
  host: json("host").notNull().default({}),
  stats: json("stats").notNull().default({}),
  updatedAt: text("updated_at").notNull().default(""),
});

/** Per-episode mirror & ad-detection state written by the home Mac host so RSS polls never overwrite it. */
export const episodeMirrors = sqliteTable("episode_mirrors", {
  /** Matches `episodes.id`. */
  id: text("id").primaryKey(),
  status: text("status", { enum: MIRROR_STATUSES }).notNull().default("pending"),
  audioSizeBytes: integer("audio_size_bytes").notNull().default(0),
  /** SHA-256 hex of the canonical archived audio bytes on the host's external drive. */
  audioHash: text("audio_hash").notNull().default(""),
  durationSeconds: real("duration_seconds").notNull().default(0),
  integratedLufs: real("integrated_lufs"),
  /** `[{ startSeconds, endSeconds, kind, confidence?, label?, enabled }]` matching Swift's `SkipSegment`. */
  skipSegments: json("skip_segments").notNull().default([]),
  hasTranscript: bool("has_transcript").notNull().default(false),
  /** Harness/model/effort label used to produce `skipSegments`, e.g. `grok/grok-4.7/medium`. */
  processedWith: text("processed_with").notNull().default(""),
  processedAt: text("processed_at"),
  error: text("error"),
  updatedAt: text("updated_at").notNull(),
});

/** Singleton row (`id = "primary"`) published by the home Mac host: Tailscale endpoint, drive stats, harness catalog. */
export const hostStatus = sqliteTable("host_status", {
  id: text("id").primaryKey(),
  endpointUrl: text("endpoint_url").notNull().default(""),
  hostName: text("host_name").notNull().default(""),
  driveName: text("drive_name").notNull().default(""),
  driveMounted: bool("drive_mounted").notNull().default(false),
  driveTotalBytes: integer("drive_total_bytes").notNull().default(0),
  driveFreeBytes: integer("drive_free_bytes").notNull().default(0),
  archiveUsedBytes: integer("archive_used_bytes").notNull().default(0),
  archiveEpisodeCount: integer("archive_episode_count").notNull().default(0),
  queueDepth: integer("queue_depth").notNull().default(0),
  processingEpisodeId: text("processing_episode_id"),
  /** `[{ id, label, available, detail?, defaultModel?, models: [{ id, label, reasoningEfforts, defaultEffort? }] }]` */
  harnesses: json("harnesses").notNull().default([]),
  lastSeenAt: text("last_seen_at").notNull(),
  lastError: text("last_error"),
  updatedAt: text("updated_at").notNull(),
});

export const SYNCED_TABLES = {
  audiobooks,
  podcasts,
  episodes,
  media_state: mediaState,
  playlists,
  bookmarks,
  settings,
  episode_mirrors: episodeMirrors,
  host_status: hostStatus,
} as const;

export type SyncedTable = keyof typeof SYNCED_TABLES;

const stringArray = z.array(z.string());
const objectRecord = z.record(z.string(), z.unknown());
export const chapterSchema = z.object({
  id: z.number().int().nonnegative(),
  title: z.string(),
  startSeconds: z.number().nonnegative(),
  endSeconds: z.number().nonnegative(),
});
const skipSegmentSchema = z.object({
  startSeconds: z.number().nonnegative(),
  endSeconds: z.number().nonnegative(),
  kind: z.enum(SKIP_SEGMENT_KINDS),
  confidence: z.number().min(0).max(1).nullable().optional(),
  label: z.string().nullable().optional(),
  enabled: z.boolean(),
});
const harnessModelSchema = z.object({
  id: z.string().min(1),
  label: z.string().min(1),
  reasoningEfforts: z.array(z.string()),
  defaultEffort: z.string().nullable().optional(),
});
const harnessInfoSchema = z.object({
  id: z.string().min(1),
  label: z.string().min(1),
  available: z.boolean(),
  detail: z.string().nullable().optional(),
  defaultModel: z.string().nullable().optional(),
  models: z.array(harnessModelSchema),
});
const nonNegativeNumber = z.number().nonnegative();
const nonNegativeInt = z.number().int().nonnegative();

export const schema = defineSchema({
  tables: SYNCED_TABLES,
  values: {
    audiobooks: {
      authors: stringArray,
      narrators: stringArray,
      series: stringArray,
      genres: stringArray,
      durationSeconds: nonNegativeNumber,
      audioSizeBytes: nonNegativeInt,
      sampleRateHz: z.number().int().positive(),
      chapters: z.array(chapterSchema),
    },
    podcasts: {
      overrides: objectRecord,
    },
    episodes: {
      durationSeconds: nonNegativeNumber,
      audioSizeBytes: nonNegativeInt,
    },
    media_state: {
      mediaKind: z.enum(MEDIA_KINDS),
      positionSeconds: nonNegativeNumber,
      timeListenedSeconds: nonNegativeNumber,
      rating: z.number().int().min(1).max(5).nullable(),
      overrides: objectRecord,
    },
    playlists: {
      kind: z.enum(PLAYLIST_KINDS),
      sortOrder: z.enum(PLAYLIST_SORTS),
      position: nonNegativeInt,
      rules: objectRecord,
      itemIds: stringArray,
    },
    bookmarks: {
      mediaKind: z.enum(MEDIA_KINDS),
      positionSeconds: nonNegativeNumber,
      endPositionSeconds: nonNegativeNumber.nullable(),
    },
    settings: {
      playback: objectRecord,
      storage: objectRecord,
      podcasts: objectRecord,
      host: objectRecord,
      stats: objectRecord,
    },
    episode_mirrors: {
      status: z.enum(MIRROR_STATUSES),
      audioSizeBytes: nonNegativeInt,
      durationSeconds: nonNegativeNumber,
      skipSegments: z.array(skipSegmentSchema),
    },
    host_status: {
      driveTotalBytes: nonNegativeInt,
      driveFreeBytes: nonNegativeInt,
      archiveUsedBytes: nonNegativeInt,
      archiveEpisodeCount: nonNegativeInt,
      queueDepth: nonNegativeInt,
      harnesses: z.array(harnessInfoSchema),
    },
  },
});
