import type { Db, RowOf } from "../db";
import type { FeedItem } from "./rss";

export const LATEST_EPISODES = 25;

type Change = ReturnType<Db["put"]>;
type EpisodeRow = RowOf<"episodes">;
type PodcastRow = RowOf<"podcasts">;

/** Overcast progress carried over from an OPML import until the feed is first fetched. */
export type EpisodeSeed = {
  enclosureUrl: string;
  title: string;
  publishedAt: string | null;
  played: boolean;
  progressSeconds: number;
  userUpdatedAt: string | null;
};

const encoder = new TextEncoder();

/** RFC 9562 UUIDv8 over `JSON.stringify(parts)`, the same scheme as `scripts/lib.ts#hashedId`. */
export async function hashedId(...parts: (string | number)[]): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(JSON.stringify(parts))));
  const hex = Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
  const variant = ((Number.parseInt(hex[16]!, 16) & 3) | 8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

const AUDIO_EXTENSION = /\.(mp3|m4a|m4b|aac|ogg|oga|opus|wav|mp4|flac)$/i;
const HOST_SEGMENT = /^[a-z0-9-]+(\.[a-z0-9-]+)+$/i;

/**
 * Identity of an enclosure across tracking prefixes and scheme or query changes:
 * `https://dts.podtrac.com/redirect.mp3/traffic.megaphone.fm/ABC.mp3?updated=1` and
 * `http://traffic.megaphone.fm/ABC.mp3` share `traffic.megaphone.fm/abc.mp3`.
 */
export function audioIdentity(raw: string): string {
  let rest = raw.trim().replace(/^[a-z]+:\/\//i, "").split(/[?#]/)[0]!;
  const segments = rest.split("/");
  for (let index = segments.length - 2; index >= 1; index--) {
    const segment = segments[index]!;
    if (HOST_SEGMENT.test(segment) && !AUDIO_EXTENSION.test(segment)) {
      rest = segments.slice(index).join("/");
      break;
    }
  }
  return rest.toLowerCase();
}

export function titleDayKey(title: string, publishedAt: string | null): string | null {
  if (!publishedAt) return null;
  const normalized = title.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");
  return normalized ? `${normalized}@${publishedAt.slice(0, 10)}` : null;
}

/**
 * Finds the stored episode a feed item refers to: by guid, then by enclosure, then by `(title, day)`, so a
 * host migration that rewrites every guid updates rows in place instead of duplicating the back catalog.
 */
class EpisodeMatcher {
  private readonly byGuid = new Map<string, EpisodeRow>();
  private readonly byAudio = new Map<string, EpisodeRow>();
  private readonly byTitleDay = new Map<string, EpisodeRow>();
  private readonly claimed = new Set<string>();

  constructor(rows: EpisodeRow[]) {
    for (const row of rows) this.add(row);
  }

  add(row: EpisodeRow) {
    this.byGuid.set(row.guid, row);
    this.byAudio.set(audioIdentity(row.audioUrl), row);
    const key = titleDayKey(row.title, row.publishedAt);
    if (key) this.byTitleDay.set(key, row);
  }

  claim(item: { guid?: string; audioUrl: string; title: string; publishedAt: string | null }): EpisodeRow | undefined {
    const titleKey = titleDayKey(item.title, item.publishedAt);
    const candidates = [
      item.guid === undefined ? undefined : this.byGuid.get(item.guid),
      this.byAudio.get(audioIdentity(item.audioUrl)),
      titleKey ? this.byTitleDay.get(titleKey) : undefined,
    ];
    const hit = candidates.find((row) => row && !this.claimed.has(row.id));
    if (hit) this.claimed.add(hit.id);
    return hit;
  }
}

const EPISODE_FIELDS = [
  "guid",
  "title",
  "summary",
  "publishedAt",
  "durationSeconds",
  "audioUrl",
  "audioSizeBytes",
  "artworkUrl",
  "chaptersUrl",
  "transcriptUrl",
] as const satisfies readonly (keyof EpisodeRow)[];

export type UpsertResult = {
  changes: Change[];
  /** Every episode row of the podcast as it will be after `changes` commit. */
  rows: EpisodeRow[];
  /** Stored row id per input item, in input order. */
  ids: string[];
  added: number;
  updated: number;
};

/** Upserts feed items (newest first) into `episodes`, writing only rows whose fields actually changed. */
export function upsertEpisodes(
  db: Db,
  podcastId: string,
  items: FeedItem[],
  newIds: string[],
  now: string,
): UpsertResult {
  const existing = db.all("episodes", "podcast_id = ?", [podcastId]);
  const matcher = new EpisodeMatcher(existing);
  const rows = new Map(existing.map((row) => [row.id, row]));
  const changes: Change[] = [];
  const ids: string[] = [];
  let added = 0;
  let updated = 0;

  items.forEach((item, index) => {
    const match = matcher.claim(item);
    if (match) {
      const next: EpisodeRow = {
        ...match,
        guid: item.guid,
        title: item.title,
        summary: item.summary,
        publishedAt: item.publishedAt ?? match.publishedAt,
        durationSeconds: item.durationSeconds || match.durationSeconds,
        audioUrl: item.audioUrl,
        audioSizeBytes: item.audioSizeBytes || match.audioSizeBytes,
        artworkUrl: item.artworkUrl,
        chaptersUrl: item.chaptersUrl,
        transcriptUrl: item.transcriptUrl,
      };
      const diff = Object.fromEntries(
        EPISODE_FIELDS.filter((key) => next[key] !== match[key]).map((key) => [key, next[key]]),
      ) as Partial<EpisodeRow>;
      if (Object.keys(diff).length) {
        changes.push(db.patch("episodes", match.id, diff));
        rows.set(match.id, next);
        updated += 1;
      }
      ids.push(match.id);
      return;
    }
    const row: EpisodeRow = {
      id: newIds[index]!,
      podcastId,
      guid: item.guid,
      title: item.title,
      summary: item.summary,
      publishedAt: item.publishedAt ?? now,
      durationSeconds: item.durationSeconds,
      audioUrl: item.audioUrl,
      audioSizeBytes: item.audioSizeBytes,
      artworkUrl: item.artworkUrl,
      chaptersUrl: item.chaptersUrl,
      transcriptUrl: item.transcriptUrl,
      createdAt: now,
    };
    if (rows.has(row.id)) {
      ids.push(row.id);
      return;
    }
    matcher.add(row);
    matcher.claim(row);
    rows.set(row.id, row);
    changes.push(db.put("episodes", row));
    ids.push(row.id);
    added += 1;
  });

  return { changes, rows: [...rows.values()], ids, added, updated };
}

/** Items to store from a feed read: the latest 25, plus older ones an import says are mid-listen. */
export function selectIngestItems(items: FeedItem[], seeds: EpisodeSeed[]): FeedItem[] {
  const latest = items.slice(0, LATEST_EPISODES);
  const resumable = seeds.filter((seed) => !seed.played && seed.progressSeconds > 0);
  if (!resumable.length || items.length <= LATEST_EPISODES) return latest;
  const audio = new Set(resumable.map((seed) => audioIdentity(seed.enclosureUrl)));
  const titles = new Set(resumable.map((seed) => titleDayKey(seed.title, seed.publishedAt)).filter(Boolean));
  const older = items
    .slice(LATEST_EPISODES)
    .filter((item) => audio.has(audioIdentity(item.audioUrl)) || titles.has(titleDayKey(item.title, item.publishedAt)));
  return [...latest, ...older];
}

/** Insert-if-absent `media_state` rows for imported played/progress state of stored episodes. */
export function seedStates(db: Db, rows: EpisodeRow[], seeds: EpisodeSeed[], now: string): Change[] {
  if (!seeds.length) return [];
  const matcher = new EpisodeMatcher(rows);
  const changes: Change[] = [];
  for (const seed of seeds) {
    if (!seed.played && seed.progressSeconds <= 0) continue;
    const row = matcher.claim({ audioUrl: seed.enclosureUrl, title: seed.title, publishedAt: seed.publishedAt });
    if (!row || db.get("media_state", row.id)) continue;
    changes.push(
      db.put("media_state", {
        id: row.id,
        mediaKind: "episode",
        positionSeconds: seed.played ? 0 : seed.progressSeconds,
        isFinished: seed.played,
        finishedAt: seed.played ? (seed.userUpdatedAt ?? now) : null,
        lastHeardAt: seed.userUpdatedAt,
        timeListenedSeconds: 0,
        rating: null,
        isFavorite: false,
        isArchived: false,
        isManuallyAdded: false,
        overrides: {},
        updatedAt: now,
      }),
    );
  }
  return changes;
}

/** Ids of every media item any playlist (Queue included) lists by hand. */
export function playlistItemIds(db: Db): Set<string> {
  return new Set(db.all("playlists").flatMap((playlist) => playlist.itemIds as string[]));
}

/**
 * Episode bounds: a podcast keeps its latest 25 episodes, any episode with listening state, and any
 * episode a playlist references. Every other row is deleted so the synced catalog stays small.
 */
export function pruneEpisodes(db: Db, rows: EpisodeRow[], keep: Iterable<string> = []): Change[] {
  if (rows.length <= LATEST_EPISODES) return [];
  const podcastId = rows[0]!.podcastId;
  const kept = new Set(keep);
  for (const row of db.driver.exec(
    "SELECT ms.id AS id FROM media_state ms JOIN episodes e ON e.id = ms.id WHERE e.podcast_id = ?",
    [podcastId],
  )) {
    kept.add(String(row.id));
  }
  for (const id of playlistItemIds(db)) kept.add(id);
  return rows
    .toSorted((a, b) => (a.publishedAt < b.publishedAt ? 1 : a.publishedAt > b.publishedAt ? -1 : 0))
    .slice(LATEST_EPISODES)
    .filter((row) => !kept.has(row.id))
    .map((row) => db.delete("episodes", row.id));
}

/**
 * Channel metadata to patch onto a podcast row, or `null` when nothing visible changed. Some feeds (Substack's,
 * for one) carry artwork only per item, so a show with no artwork at all takes `fallbackArtworkUrl` instead.
 */
export function podcastMetadataPatch(
  podcast: PodcastRow,
  channel: { title: string; author: string; description: string; artworkUrl: string | null },
  fallbackArtworkUrl: string | null = null,
): Partial<PodcastRow> | null {
  const patch: Partial<PodcastRow> = {};
  if (channel.title && channel.title !== podcast.title) patch.title = channel.title;
  if (channel.author && channel.author !== podcast.author) patch.author = channel.author;
  if (channel.description && channel.description !== podcast.description) patch.description = channel.description;
  const artworkUrl = channel.artworkUrl || (podcast.artworkUrl ? null : fallbackArtworkUrl);
  if (artworkUrl && artworkUrl !== podcast.artworkUrl) patch.artworkUrl = artworkUrl;
  return Object.keys(patch).length ? patch : null;
}
