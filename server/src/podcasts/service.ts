import { z } from "zod";
import type { SqlValue } from "sync-engine/core";
import type { Db, RowOf } from "../db";
import { ApiError } from "../http";
import {
  hashedId,
  LATEST_EPISODES,
  podcastMetadataPatch,
  pruneEpisodes,
  seedStates,
  selectIngestItems,
  upsertEpisodes,
  type EpisodeSeed,
} from "./ingest";
import { normalizeFeedUrl, parseOpml } from "./opml";
import { FeedError, readFeed, type FeedItem, type ParsedFeed } from "./rss";

/** Feeds per cron/refresh invocation: 8 fetches stay far inside Workers Free's 50-subrequest cap. */
export const POLL_BATCH = 8;
export const ARCHIVE_LIMIT = 200;
const FETCH_TIMEOUT_MS = 20_000;
const USER_AGENT = "Velocipod/1.0 (private podcast client)";
const PLAYLIST_COLORS = ["blue", "green", "purple", "pink", "teal", "yellow", "red", "indigo", "orange"];

type Change = ReturnType<Db["put"]>;
type PodcastRow = RowOf<"podcasts">;
type Fetcher = (input: string, init?: RequestInit) => Promise<Response>;

export type PodcastDeps = {
  fetch?: Fetcher;
  now?: () => Date;
};

export type PollStatus = "updated" | "not-modified" | "error";
export type PollResult = {
  podcastId: string;
  title: string;
  status: PollStatus;
  added: number;
  error?: string;
};

export type PollRow = {
  podcast_id: string;
  etag: string | null;
  last_modified: string | null;
  last_polled_at: string | null;
  last_error: string | null;
  consecutive_errors: number;
};

/** `artworkUrl` is the Apple Podcasts artwork of the search result, for feeds with no show artwork. */
const subscribeSchema = z.object({ feedUrl: z.string().min(1), artworkUrl: z.url().optional() });
const refreshSchema = z.object({ podcastId: z.string().min(1).optional() });
const importSchema = z.object({ xml: z.string().min(1) });
const archiveItemSchema = z.object({
  guid: z.string().min(1),
  title: z.string(),
  summary: z.string().max(64 * 1024).default(""),
  publishedAt: z.string().nullable(),
  durationSeconds: z.number().nonnegative().default(0),
  audioUrl: z.url(),
  audioSizeBytes: z.number().int().nonnegative().default(0),
  audioType: z.string().nullable().default(null),
  artworkUrl: z.string().nullable().default(null),
  chaptersUrl: z.string().nullable().default(null),
  transcriptUrl: z.string().nullable().default(null),
});
const materializeSchema = z.object({ items: z.array(archiveItemSchema).min(1).max(ARCHIVE_LIMIT) });

const initialized = new WeakSet<object>();

/**
 * Server-only, never-synced tables: import seeds wait in `_podcast_seeds` until their feed is first
 * fetched, and `_podcast_feed_aliases` remembers URLs a feed moved away from so re-adding or re-importing
 * the old URL finds the same podcast.
 */
function ensurePodcastTables(db: Db) {
  if (initialized.has(db.driver)) return;
  db.driver.exec(`
    CREATE TABLE IF NOT EXISTS _podcast_seed_blobs (
      podcast_id TEXT PRIMARY KEY,
      seeds_json TEXT NOT NULL
    )
  `);
  db.driver.exec(`
    CREATE TABLE IF NOT EXISTS _podcast_feed_aliases (
      feed_url TEXT PRIMARY KEY,
      podcast_id TEXT NOT NULL
    )
  `);
  initialized.add(db.driver);
}

async function json<T>(request: Request, schema: z.ZodType<T>): Promise<T> {
  let body: unknown;
  try {
    const text = await request.text();
    body = text.trim() ? JSON.parse(text) : {};
  } catch {
    throw new ApiError(400, "Body is not JSON");
  }
  const parsed = schema.safeParse(body);
  if (!parsed.success) {
    throw new ApiError(400, parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; "));
  }
  return parsed.data;
}

export function getPoll(db: Db, podcastId: string): PollRow | undefined {
  return db.driver.exec("SELECT * FROM _podcast_polls WHERE podcast_id = ?", [podcastId])[0] as
    | PollRow
    | undefined;
}

function recordPoll(
  db: Db,
  podcastId: string,
  now: string,
  outcome: { etag?: string | null; lastModified?: string | null } | { error: string },
) {
  if ("error" in outcome) {
    db.driver.exec(
      `INSERT INTO _podcast_polls (podcast_id, last_polled_at, last_error, consecutive_errors)
       VALUES (?, ?, ?, 1)
       ON CONFLICT(podcast_id) DO UPDATE SET
         last_polled_at = excluded.last_polled_at,
         last_error = excluded.last_error,
         consecutive_errors = _podcast_polls.consecutive_errors + 1`,
      [podcastId, now, outcome.error.slice(0, 500)],
    );
    return;
  }
  const values: SqlValue[] = [podcastId, outcome.etag ?? null, outcome.lastModified ?? null, now];
  db.driver.exec(
    `INSERT INTO _podcast_polls (podcast_id, etag, last_modified, last_polled_at, last_error, consecutive_errors)
     VALUES (?, ?, ?, ?, NULL, 0)
     ON CONFLICT(podcast_id) DO UPDATE SET
       etag = COALESCE(excluded.etag, _podcast_polls.etag),
       last_modified = COALESCE(excluded.last_modified, _podcast_polls.last_modified),
       last_polled_at = excluded.last_polled_at,
       last_error = NULL,
       consecutive_errors = 0`,
    values,
  );
}

export function podcastByFeedUrl(db: Db, feedUrl: string): PodcastRow | undefined {
  const direct = db.all("podcasts", "feed_url = ?", [feedUrl])[0];
  if (direct) return direct;
  const alias = db.driver.exec("SELECT podcast_id FROM _podcast_feed_aliases WHERE feed_url = ?", [feedUrl])[0];
  return alias ? db.get("podcasts", String(alias.podcast_id)) : undefined;
}

/** Subscribed podcasts ordered by staleness, never-polled first (round-robin across invocations). */
export function stalestPodcastIds(db: Db, limit: number): string[] {
  return db.driver
    .exec(
      `SELECT p.id AS id FROM podcasts p
       LEFT JOIN _podcast_polls pp ON pp.podcast_id = p.id
       WHERE p.is_subscribed = 1
       ORDER BY pp.last_polled_at ASC NULLS FIRST, p.id ASC
       LIMIT ?`,
      [limit],
    )
    .map((row) => String(row.id));
}

function neverPolledCount(db: Db): number {
  return Number(
    db.driver.exec(
      `SELECT COUNT(*) AS n FROM podcasts p
       LEFT JOIN _podcast_polls pp ON pp.podcast_id = p.id
       WHERE p.is_subscribed = 1 AND pp.last_polled_at IS NULL`,
    )[0]!.n,
  );
}

function seedsFor(db: Db, podcastId: string): EpisodeSeed[] {
  const row = db.driver.exec("SELECT seeds_json FROM _podcast_seed_blobs WHERE podcast_id = ?", [podcastId])[0];
  if (!row || typeof row.seeds_json !== "string") return [];
  try {
    return JSON.parse(row.seeds_json) as EpisodeSeed[];
  } catch {
    return [];
  }
}

function describe(error: unknown): string {
  if (error instanceof Error) return error.name === "TimeoutError" ? "Feed timed out" : error.message;
  return String(error);
}

/**
 * Newest dated episode artwork across the fetched feed and stored episodes (feeds may pin an old trailer
 * first), looked up only for a show that has none from its channel or from Apple.
 */
function newestArtwork(db: Db, podcast: PodcastRow, feed: ParsedFeed): string | null {
  if (podcast.artworkUrl || feed.channel.artworkUrl) return null;
  const candidates = [
    ...feed.items.map((item) => ({ publishedAt: item.publishedAt ?? "", artworkUrl: item.artworkUrl })),
    ...db.all("episodes", "podcast_id = ? AND artwork_url IS NOT NULL", [podcast.id]),
  ].filter((episode) => episode.artworkUrl);
  return candidates.toSorted((a, b) => (a.publishedAt < b.publishedAt ? 1 : -1))[0]?.artworkUrl ?? null;
}

export function createPodcastHandler(deps: PodcastDeps = {}) {
  const fetcher: Fetcher = deps.fetch ?? ((input, init) => fetch(input, init));
  const clock = deps.now ?? (() => new Date());

  async function fetchFeed(url: string, poll?: PollRow): Promise<Response> {
    const headers: Record<string, string> = {
      "User-Agent": USER_AGENT,
      Accept: "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5",
    };
    if (poll?.etag) headers["If-None-Match"] = poll.etag;
    if (poll?.last_modified) headers["If-Modified-Since"] = poll.last_modified;
    const response = await fetcher(url, { headers, redirect: "follow", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
    if (response.status === 304) return response;
    if (!response.ok || !response.body) {
      await response.body?.cancel().catch(() => {});
      throw new FeedError(`Feed answered HTTP ${response.status}`);
    }
    return response;
  }

  /**
   * Writes one fetched feed: channel metadata, new/changed episodes (matched across guid churn), imported
   * progress seeds, and the episode-bound prune. Hashing is the only await, done before any read, so the
   * read-diff-commit section cannot interleave with another request inside the Durable Object.
   */
  async function applyFeed(
    db: Db,
    podcast: PodcastRow,
    feed: ParsedFeed,
    extra: Change[] = [],
  ): Promise<{ head: number; added: number }> {
    const seeds = seedsFor(db, podcast.id);
    const items = selectIngestItems(feed.items, seeds);
    const newIds = await Promise.all(items.map((item) => hashedId(podcast.id, item.guid)));

    const now = clock().toISOString();
    const changes: Change[] = [...extra];
    const metadata = podcastMetadataPatch(podcast, feed.channel, newestArtwork(db, podcast, feed));
    const movedTo = feed.channel.newFeedUrl ? normalizeFeedUrl(feed.channel.newFeedUrl) : null;
    const moved =
      movedTo && movedTo !== podcast.feedUrl && db.count("podcasts", "feed_url = ?", [movedTo]) === 0
        ? { feedUrl: movedTo }
        : null;
    if (metadata || moved) {
      changes.push(db.patch("podcasts", podcast.id, { ...metadata, ...moved, updatedAt: now }));
    }

    const upsert = upsertEpisodes(db, podcast.id, items, newIds, now);
    changes.push(...upsert.changes);
    const seeded = seedStates(db, upsert.rows, seeds, now);
    changes.push(...seeded);
    const seededIds = seeded.map((change) => change.id);
    changes.push(...pruneEpisodes(db, upsert.rows, seededIds));

    const head = db.commit(...changes);
    if (moved) {
      db.driver.exec("INSERT OR REPLACE INTO _podcast_feed_aliases (feed_url, podcast_id) VALUES (?, ?)", [
        podcast.feedUrl,
        podcast.id,
      ]);
    }
    if (seeds.length) db.driver.exec("DELETE FROM _podcast_seed_blobs WHERE podcast_id = ?", [podcast.id]);
    return { head, added: upsert.added };
  }

  async function pollPodcast(db: Db, podcast: PodcastRow): Promise<PollResult & { head?: number }> {
    const base = { podcastId: podcast.id, title: podcast.title };
    const poll = getPoll(db, podcast.id);
    const hasSeeds = seedsFor(db, podcast.id).length > 0;
    try {
      const response = await fetchFeed(podcast.feedUrl, hasSeeds ? undefined : poll);
      if (response.status === 304) {
        if (db.get("podcasts", podcast.id)) {
          recordPoll(db, podcast.id, clock().toISOString(), {});
        }
        return { ...base, status: "not-modified", added: 0 };
      }
      const known = new Set(db.all("episodes", "podcast_id = ?", [podcast.id]).map((row) => row.guid));
      const feed = await readFeed(response.body!, {
        maxItems: hasSeeds ? ARCHIVE_LIMIT : LATEST_EPISODES,
        isKnownGuid: hasSeeds ? undefined : (guid) => known.has(guid),
      });
      const current = db.get("podcasts", podcast.id);
      if (!current) {
        return { ...base, status: "not-modified", added: 0 };
      }
      const { head, added } = await applyFeed(db, current, feed);
      recordPoll(db, podcast.id, clock().toISOString(), {
        etag: response.headers.get("etag"),
        lastModified: response.headers.get("last-modified"),
      });
      return { ...base, status: "updated", added, head };
    } catch (error) {
      recordPoll(db, podcast.id, clock().toISOString(), { error: describe(error) });
      return { ...base, status: "error", added: 0, error: describe(error) };
    }
  }

  async function pollMany(db: Db, ids: string[], publish: (head: number) => void) {
    const before = db.space.head();
    const podcasts = ids.map((id) => db.get("podcasts", id)).filter((p): p is PodcastRow => !!p);
    const results = await Promise.all(podcasts.map((podcast) => pollPodcast(db, podcast)));
    const head = db.space.head();
    if (head > before) publish(head);
    return {
      ok: true,
      polled: results.map(({ head: _head, ...result }) => result),
      pending: neverPolledCount(db),
      head,
    };
  }

  async function subscribe(
    db: Db,
    { feedUrl: feedUrlInput, artworkUrl: appleArtworkUrl }: z.infer<typeof subscribeSchema>,
    publish: (head: number) => void,
  ) {
    const feedUrl = normalizeFeedUrl(feedUrlInput);
    if (!feedUrl) throw new ApiError(400, "feedUrl must be an http(s) URL");
    const existing = podcastByFeedUrl(db, feedUrl);
    let response: Response;
    let feed: ParsedFeed;
    try {
      response = await fetchFeed(feedUrl);
      feed = await readFeed(response.body!, { maxItems: LATEST_EPISODES });
    } catch (error) {
      throw new ApiError(422, `Could not read ${feedUrl}: ${describe(error)}`);
    }
    if (!feed.channel.title && !feed.items.length) throw new ApiError(422, `${feedUrl} has no podcast in it`);

    const now = clock().toISOString();
    const before = db.space.head();
    let podcast: PodcastRow;
    const extra: Change[] = [];
    const artworkUrl = feed.channel.artworkUrl || appleArtworkUrl || null;
    if (existing) {
      podcast = existing;
      const patch = {
        ...(existing.isSubscribed ? {} : { isSubscribed: true }),
        ...(artworkUrl && artworkUrl !== existing.artworkUrl ? { artworkUrl } : {}),
      };
      if (Object.keys(patch).length) {
        podcast = { ...existing, ...patch };
        extra.push(db.patch("podcasts", existing.id, { ...patch, updatedAt: now }));
      }
    } else {
      podcast = {
        id: crypto.randomUUID(),
        feedUrl,
        title: feed.channel.title || feedUrl,
        author: feed.channel.author,
        description: feed.channel.description,
        artworkUrl,
        isSubscribed: true,
        isPinned: false,
        lastViewedAt: null,
        overrides: {},
        createdAt: now,
        updatedAt: now,
      };
      extra.push(db.put("podcasts", podcast));
    }
    const { head, added } = await applyFeed(db, podcast, feed, extra);
    recordPoll(db, podcast.id, now, {
      etag: response.headers.get("etag"),
      lastModified: response.headers.get("last-modified"),
    });
    if (head > before) publish(head);
    return { ok: true, podcast: db.get("podcasts", podcast.id), addedEpisodes: added, head };
  }

  function unsubscribe(db: Db, id: string, purge: boolean, publish: (head: number) => void) {
    const podcast = db.get("podcasts", id);
    if (!podcast) throw new ApiError(404, `No podcast ${id}`);
    const now = clock().toISOString();
    const before = db.space.head();
    if (!purge) {
      const head = podcast.isSubscribed
        ? db.commit(db.patch("podcasts", id, { isSubscribed: false, updatedAt: now }))
        : before;
      if (head > before) publish(head);
      return { ok: true, purged: false, head };
    }

    const episodeIds = new Set(db.all("episodes", "podcast_id = ?", [id]).map((row) => row.id));
    const changes: Change[] = [db.delete("podcasts", id)];
    for (const episodeId of episodeIds) {
      changes.push(db.delete("episodes", episodeId));
      if (db.get("media_state", episodeId)) changes.push(db.delete("media_state", episodeId));
      for (const bookmark of db.all("bookmarks", "media_id = ?", [episodeId])) {
        changes.push(db.delete("bookmarks", bookmark.id));
      }
    }
    for (const playlist of db.all("playlists")) {
      const itemIds = playlist.itemIds as string[];
      const rules = playlist.rules as Record<string, unknown>;
      const keptItems = itemIds.filter((itemId) => !episodeIds.has(itemId));
      const nextRules = Object.fromEntries(
        Object.entries(rules).map(([key, value]) => [
          key,
          Array.isArray(value) && key.endsWith("PodcastIds") ? value.filter((v) => v !== id) : value,
        ]),
      );
      if (keptItems.length !== itemIds.length || JSON.stringify(nextRules) !== JSON.stringify(rules)) {
        changes.push(db.patch("playlists", playlist.id, { itemIds: keptItems, rules: nextRules, updatedAt: now }));
      }
    }
    const head = db.commit(...changes);
    db.driver.exec("DELETE FROM _podcast_polls WHERE podcast_id = ?", [id]);
    db.driver.exec("DELETE FROM _podcast_seed_blobs WHERE podcast_id = ?", [id]);
    db.driver.exec("DELETE FROM _podcast_feed_aliases WHERE podcast_id = ?", [id]);
    if (head > before) publish(head);
    return { ok: true, purged: true, head };
  }

  async function archive(db: Db, id: string) {
    const podcast = db.get("podcasts", id);
    if (!podcast) throw new ApiError(404, `No podcast ${id}`);
    let feed: ParsedFeed;
    try {
      feed = await readFeed((await fetchFeed(podcast.feedUrl)).body!, { maxItems: ARCHIVE_LIMIT });
    } catch (error) {
      throw new ApiError(502, `Could not read ${podcast.feedUrl}: ${describe(error)}`);
    }
    const stored = new Map(db.all("episodes", "podcast_id = ?", [id]).map((row) => [row.guid, row.id]));
    const ids = await Promise.all(feed.items.map((item) => hashedId(id, item.guid)));
    return {
      ok: true,
      podcastId: id,
      items: feed.items.map((item, index) => ({
        ...item,
        id: stored.get(item.guid) ?? ids[index]!,
        isStored: stored.has(item.guid),
      })),
    };
  }

  /** Stores archive items the user picked (to play, queue or download), pinned by a manual `media_state`. */
  async function materialize(db: Db, id: string, items: FeedItem[], publish: (head: number) => void) {
    const podcast = db.get("podcasts", id);
    if (!podcast) throw new ApiError(404, `No podcast ${id}`);
    const newIds = await Promise.all(items.map((item) => hashedId(id, item.guid)));
    const now = clock().toISOString();
    const before = db.space.head();
    const upsert = upsertEpisodes(db, id, items, newIds, now);
    const changes = [...upsert.changes];
    for (const episodeId of upsert.ids) {
      if (db.get("media_state", episodeId)) continue;
      changes.push(
        db.put("media_state", {
          id: episodeId,
          mediaKind: "episode",
          positionSeconds: 0,
          isFinished: false,
          finishedAt: null,
          lastHeardAt: null,
          timeListenedSeconds: 0,
          rating: null,
          isFavorite: false,
          isArchived: false,
          isManuallyAdded: true,
          overrides: {},
          updatedAt: now,
        }),
      );
    }
    const head = db.commit(...changes);
    if (head > before) publish(head);
    return { ok: true, ids: upsert.ids, added: upsert.added, head };
  }

  /**
   * A feed as the Add Podcast preview shows it, before any subscribe: read straight from the publisher and
   * never written, so browsing search results leaves no synced row behind.
   */
  async function preview(feedUrlInput: string) {
    const feedUrl = normalizeFeedUrl(feedUrlInput);
    if (!feedUrl) throw new ApiError(400, "feedUrl must be an http(s) URL");
    let feed: ParsedFeed;
    try {
      feed = await readFeed((await fetchFeed(feedUrl)).body!, { maxItems: ARCHIVE_LIMIT });
    } catch (error) {
      throw new ApiError(422, `Could not read ${feedUrl}: ${describe(error)}`);
    }
    const { title, author, description, artworkUrl } = feed.channel;
    return {
      ok: true,
      feedUrl,
      title,
      author,
      description,
      artworkUrl: artworkUrl ?? feed.items.find((item) => item.artworkUrl)?.artworkUrl ?? null,
      episodes: feed.items.map(({ guid, title, publishedAt, durationSeconds }) => ({
        guid,
        title,
        publishedAt,
        durationSeconds,
      })),
    };
  }

  async function search(term: string) {
    if (!term.trim()) return { ok: true, results: [] };
    const url = `https://itunes.apple.com/search?media=podcast&entity=podcast&limit=20&term=${encodeURIComponent(term.trim())}`;
    const response = await fetcher(url, {
      headers: { "User-Agent": USER_AGENT },
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    if (!response.ok) throw new ApiError(502, `Apple Podcasts search answered HTTP ${response.status}`);
    const body = (await response.json()) as { results?: Record<string, unknown>[] };
    const results = (body.results ?? [])
      .filter((r) => typeof r.feedUrl === "string" && r.feedUrl)
      .map((r) => ({
        title: String(r.collectionName ?? r.trackName ?? ""),
        author: String(r.artistName ?? ""),
        feedUrl: String(r.feedUrl),
        artworkUrl: (r.artworkUrl600 ?? r.artworkUrl100 ?? null) as string | null,
        genres: Array.isArray(r.genres) ? r.genres.map(String).filter((g) => g !== "Podcasts") : [],
      }));
    return { ok: true, results };
  }

  async function importOpml(db: Db, xml: string, publish: (head: number) => void) {
    let parsed: ReturnType<typeof parseOpml>;
    try {
      parsed = parseOpml(xml);
    } catch (error) {
      throw new ApiError(400, describe(error));
    }
    const now = clock().toISOString();
    const before = db.space.head();
    const changes: Change[] = [];
    const idByOvercast = new Map<string, string>();
    const seedsByPodcast = new Map<string, EpisodeSeed[]>();
    let subscribed = 0;

    for (const item of parsed.podcasts) {
      const existing = podcastByFeedUrl(db, item.feedUrl);
      const id = existing?.id ?? crypto.randomUUID();
      if (!existing) {
        subscribed += 1;
        changes.push(
          db.put("podcasts", {
            id,
            feedUrl: item.feedUrl,
            title: item.title,
            author: "",
            description: "",
            artworkUrl: null,
            isSubscribed: true,
            isPinned: false,
            lastViewedAt: null,
            overrides: {},
            createdAt: now,
            updatedAt: now,
          }),
        );
      } else if (!existing.isSubscribed) {
        subscribed += 1;
        changes.push(db.patch("podcasts", id, { isSubscribed: true, updatedAt: now }));
      }
      if (item.overcastId) idByOvercast.set(item.overcastId, id);
      const seeds = item.episodes
        .filter((episode) => episode.played || episode.progressSeconds > 0)
        .map((episode) => ({
          enclosureUrl: episode.enclosureUrl,
          title: episode.title,
          publishedAt: episode.publishedAt,
          played: episode.played,
          progressSeconds: episode.progressSeconds,
          userUpdatedAt: episode.userUpdatedAt,
        }));
      if (seeds.length) seedsByPodcast.set(id, seeds);
    }

    let seededStates = 0;
    for (const [podcastId, seeds] of seedsByPodcast) {
      const rows = db.all("episodes", "podcast_id = ?", [podcastId]);
      const immediate = seedStates(db, rows, seeds, now);
      seededStates += immediate.length;
      changes.push(...immediate);
    }

    const playlists = db.all("playlists");
    let position = playlists.reduce((max, p) => Math.max(max, p.position), 0);
    let seededPlaylists = 0;
    for (const [index, playlist] of parsed.playlists.entries()) {
      const id = await hashedId("opml-playlist", playlist.title.toLowerCase());
      if (playlists.some((p) => p.id === id)) continue;
      const map = (ids: string[]) => ids.map((o) => idByOvercast.get(o)).filter((v): v is string => !!v);
      position += 1;
      seededPlaylists += 1;
      changes.push(
        db.put("playlists", {
          id,
          name: playlist.title,
          kind: "smart",
          color: PLAYLIST_COLORS[index % PLAYLIST_COLORS.length]!,
          icon: "list.bullet",
          sortOrder: playlist.sortOrder,
          position,
          rules: {
            includedPodcastIds: map(playlist.includeOvercastIds),
            excludedPodcastIds: map(playlist.excludeOvercastIds),
            priorityPodcastIds: map(playlist.priorityOvercastIds),
            includeAudiobooks: false,
            downloadedOnly: false,
            unplayedOnly: true,
          },
          itemIds: [],
          createdAt: now,
          updatedAt: now,
        }),
      );
    }

    db.commit(...changes);
    for (const [podcastId, seeds] of seedsByPodcast) {
      if (getPoll(db, podcastId)?.last_polled_at || !seeds.length) continue;
      db.driver.exec(
        "INSERT OR REPLACE INTO _podcast_seed_blobs (podcast_id, seeds_json) VALUES (?, ?)",
        [podcastId, JSON.stringify(seeds)],
      );
    }

    const poll = await pollMany(db, stalestPodcastIds(db, POLL_BATCH), () => {});
    const head = db.space.head();
    if (head > before) publish(head);
    return {
      ok: true,
      podcasts: parsed.podcasts.length,
      subscribed,
      seededStates,
      seededPlaylists,
      polled: poll.polled,
      pending: poll.pending,
      head,
    };
  }

  return async function handlePodcasts(
    request: Request,
    db: Db,
    publish: (head: number) => void,
  ): Promise<Response> {
    ensurePodcastTables(db);
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "");
    const method = request.method;

    if (method === "POST" && path === "/api/podcasts") {
      return Response.json(await subscribe(db, await json(request, subscribeSchema), publish));
    }
    if (method === "POST" && path === "/api/podcasts/poll-cron") {
      return Response.json(await pollMany(db, stalestPodcastIds(db, POLL_BATCH), publish));
    }
    if (method === "POST" && path === "/api/podcasts/refresh") {
      const { podcastId } = await json(request, refreshSchema);
      if (podcastId && !db.get("podcasts", podcastId)) throw new ApiError(404, `No podcast ${podcastId}`);
      return Response.json(await pollMany(db, podcastId ? [podcastId] : stalestPodcastIds(db, POLL_BATCH), publish));
    }
    if (method === "POST" && path === "/api/podcasts/import-opml") {
      const { xml } = await json(request, importSchema);
      return Response.json(await importOpml(db, xml, publish));
    }
    if (method === "GET" && path === "/api/podcasts/preview") {
      return Response.json(await preview(url.searchParams.get("feedUrl") ?? ""));
    }
    if (method === "GET" && path === "/api/podcasts/search") {
      return Response.json(await search(url.searchParams.get("q") ?? ""));
    }

    const archiveMatch = /^\/api\/podcasts\/([^/]+)\/archive$/.exec(path);
    if (archiveMatch && method === "GET") {
      return Response.json(await archive(db, decodeURIComponent(archiveMatch[1]!)));
    }
    if (archiveMatch && method === "POST") {
      const { items } = await json(request, materializeSchema);
      return Response.json(await materialize(db, decodeURIComponent(archiveMatch[1]!), items, publish));
    }

    const idMatch = /^\/api\/podcasts\/([^/]+)$/.exec(path);
    if (idMatch && method === "DELETE") {
      const purge = ["1", "true"].includes(url.searchParams.get("purge") ?? "");
      return Response.json(unsubscribe(db, decodeURIComponent(idMatch[1]!), purge, publish));
    }

    throw new ApiError(404, `No podcast route for ${method} ${path}`);
  };
}

/** Route handler plugged into `createSpaceApi({ podcasts: handlePodcasts })`. */
export const handlePodcasts = createPodcastHandler();
