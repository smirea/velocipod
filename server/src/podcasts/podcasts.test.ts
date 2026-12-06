import { describe, expect, test } from "bun:test";
import { bunSqlite } from "sync-engine/bun-sqlite";
import { createSpace } from "sync-engine/core";
import { schema } from "../../../shared/db/schema";
import { openDb, VELOCIPOD_SERVER_MIGRATION } from "../db";
import { createSpaceApi } from "../space-api";
import { readFeed, SUMMARY_LIMIT_BYTES } from "./rss";
import { createPodcastHandler, getPoll } from "./service";

type FakeItem = { guid: string; title: string; day: number; audio?: string; notes?: string; art?: string };

const dayIso = (day: number) => new Date(Date.UTC(2026, 0, 1) + day * 86_400_000).toUTCString();

function rss(items: FakeItem[], { title = "Show", movedTo = "", showArt = true } = {}) {
  const body = items
    .map(
      (item) => `
    <item>
      <title><![CDATA[${item.title}]]></title>
      <guid isPermaLink="false">${item.guid}</guid>
      <pubDate>${dayIso(item.day)}</pubDate>
      <itunes:duration>01:02:03</itunes:duration>
      <enclosure url="${item.audio ?? `https://cdn.example.com/${item.guid}.mp3`}" length="1234" type="audio/mpeg"/>
      <description>${item.notes ?? "Notes &amp; more"}</description>
      ${item.art ? `<itunes:image href="${item.art}"/>` : ""}
    </item>`,
    )
    .join("");
  return `<?xml version="1.0"?><rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
    <title>${title}</title><itunes:author>Host</itunes:author>
    ${movedTo ? `<itunes:new-feed-url>${movedTo}</itunes:new-feed-url>` : ""}
    ${showArt ? `<itunes:image href="https://cdn.example.com/art.jpg"/>` : ""}${body}
  </channel></rss>`;
}

/** Newest first, like nearly every real feed. */
const episodes = (count: number, prefix = "ep") =>
  Array.from({ length: count }, (_, i) => ({ guid: `${prefix}-${count - i}`, title: `Episode ${count - i}`, day: count - i }));

function chunked(text: string, size: number) {
  const bytes = new TextEncoder().encode(text);
  let offset = 0;
  const stats = { pulled: 0, cancelled: false, total: bytes.length };
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (offset >= bytes.length) return controller.close();
      stats.pulled += 1;
      controller.enqueue(bytes.slice(offset, offset + size));
      offset += size;
    },
    cancel() {
      stats.cancelled = true;
    },
  });
  return { stream, stats };
}

function harness() {
  const driver = bunSqlite(":memory:");
  const space = createSpace(driver, schema, { serverMigration: VELOCIPOD_SERVER_MIGRATION });
  space.migrate();
  const feeds = new Map<string, { xml: string; etag?: string }>();
  const requests: { url: string; headers: Record<string, string> }[] = [];
  const fetch = async (url: string, init?: RequestInit) => {
    const headers = (init?.headers ?? {}) as Record<string, string>;
    requests.push({ url, headers });
    const feed = feeds.get(url);
    if (!feed) return new Response("missing", { status: 404 });
    if (feed.etag && headers["If-None-Match"] === feed.etag) return new Response(null, { status: 304 });
    return new Response(feed.xml, { headers: feed.etag ? { ETag: feed.etag } : {} });
  };
  const api = createSpaceApi({ space, driver, publish: () => {}, podcasts: createPodcastHandler({ fetch }) });
  const db = openDb(space, driver);
  const call = async (method: string, path: string, body?: unknown) => {
    const response = await api(
      new Request(`http://space${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body) }),
    );
    return { status: response.status, body: (await response.json()) as Record<string, any> };
  };
  return { db, feeds, requests, call, space };
}

describe("streaming RSS reader", () => {
  test("stops reading and cancels the body once maxItems are collected", async () => {
    const { stream, stats } = chunked(rss(episodes(400)), 2048);
    const feed = await readFeed(stream, { maxItems: 5 });
    expect(feed.items.map((i) => i.guid)).toEqual(["ep-400", "ep-399", "ep-398", "ep-397", "ep-396"]);
    expect(feed.stoppedBy).toBe("maxItems");
    expect(stats.cancelled).toBe(true);
    expect(feed.bytesRead).toBeLessThan(stats.total / 10);
  });

  test("stops at the first already-stored guid of a newest-first feed", async () => {
    const { stream, stats } = chunked(rss(episodes(300)), 1024);
    const feed = await readFeed(stream, { maxItems: 25, isKnownGuid: (guid) => guid === "ep-297" });
    expect(feed.items.map((i) => i.guid)).toEqual(["ep-300", "ep-299", "ep-298"]);
    expect(feed.stoppedBy).toBe("knownGuid");
    expect(stats.cancelled).toBe(true);
  });

  test("items split across arbitrary chunk boundaries parse the same as one chunk", async () => {
    const xml = rss([{ guid: "a", title: "Ünïcode <b>&amp;</b> ]]", day: 3, notes: "<![CDATA[<p>Hi </item> there</p>]]>" }, ...episodes(3)]);
    const whole = await readFeed(chunked(xml, xml.length).stream);
    const tiny = await readFeed(chunked(xml, 7).stream);
    expect(tiny).toEqual({ ...whole, bytesRead: tiny.bytesRead });
    expect(whole.items[0]!.title).toBe("Ünïcode &amp; ]]");
    expect(whole.items[0]!.summary).toBe("<p>Hi </item> there</p>");
    expect(whole.items[0]!.durationSeconds).toBe(3723);
    expect(whole.channel).toMatchObject({ title: "Show", author: "Host", artworkUrl: "https://cdn.example.com/art.jpg" });
  });

  test("show notes are capped at 16 KB on a character boundary with active content removed", async () => {
    const notes = `<![CDATA[<script>alert(1)</script><p onclick="x()">${"é".repeat(20_000)}</p>]]>`;
    const feed = await readFeed(chunked(rss([{ guid: "a", title: "A", day: 1, notes }]), 4096).stream);
    const summary = feed.items[0]!.summary;
    expect(new TextEncoder().encode(summary).length).toBeLessThanOrEqual(SUMMARY_LIMIT_BYTES);
    expect(summary.length).toBeGreaterThan(SUMMARY_LIMIT_BYTES / 2 - 32);
    expect(summary).not.toContain("script");
    expect(summary).not.toContain("onclick");
    expect(summary.endsWith("é")).toBe(true);
  });

  test("oldest-first feeds yield their newest maxItems, newest first", async () => {
    const ascending = episodes(40).toReversed();
    const feed = await readFeed(chunked(rss(ascending), 512).stream, { maxItems: 3, isKnownGuid: () => true });
    expect(feed.items.map((i) => i.guid)).toEqual(["ep-40", "ep-39", "ep-38"]);
  });

  test("equal launch dates in an oldest-first serial and pinned old items at the top still ingest new episodes", async () => {
    const serial = [
      { guid: "s-1", title: "Part 1", day: 1 },
      { guid: "s-2", title: "Part 2", day: 1 },
      { guid: "s-3", title: "Part 3", day: 2 },
      { guid: "s-4", title: "Part 4", day: 3 },
      { guid: "s-5", title: "Part 5", day: 4 },
    ];
    const serialFeed = await readFeed(chunked(rss(serial), 512).stream, {
      maxItems: 2,
      isKnownGuid: (g) => g === "s-1",
    });
    expect(serialFeed.items.map((i) => i.guid)).toEqual(["s-5", "s-4"]);

    const pinnedTop = [
      { guid: "trailer", title: "Trailer", day: 1 },
      { guid: "ep-10", title: "x &lt; y and y &gt; z", day: 10 },
      { guid: "ep-9", title: "Episode 9", day: 9 },
      { guid: "ep-8", title: "Episode 8", day: 8 },
    ];
    const pinnedFeed = await readFeed(
      chunked(rss(pinnedTop).replace("<![CDATA[x &lt; y and y &gt; z]]>", "x &lt; y and y &gt; z"), 512).stream,
      { maxItems: 25, isKnownGuid: (g) => g === "trailer" || g === "ep-8" },
    );
    expect(pinnedFeed.items.map((i) => i.guid)).toEqual(["ep-10", "ep-9"]);
    expect(pinnedFeed.items[0]!.title).toBe("x < y and y > z");
  });
});

describe("podcast ingestion", () => {
  const FEED = "https://feeds.example.com/show.xml";

  test("guid churn and tracking-prefix changes update episodes in place instead of duplicating", async () => {
    const { feeds, call, db } = harness();
    feeds.set(FEED, { xml: rss(episodes(5)) });
    const added = await call("POST", "/api/podcasts", { feedUrl: FEED });
    expect(added.body.addedEpisodes).toBe(5);
    const podcastId = added.body.podcast.id as string;
    const before = db.all("episodes").map((e) => e.id).toSorted();

    const migrated = episodes(5).map((item, index) => ({
      ...item,
      guid: `new-host-${item.guid}`,
      // Even rows keep their enclosure behind a new tracker; odd rows get a new file but the same title and day.
      audio:
        index % 2 === 0
          ? `https://dts.podtrac.com/redirect.mp3/cdn.example.com/${item.guid}.mp3?ref=rss`
          : `https://newcdn.example.org/${index}.mp3`,
    }));
    feeds.set(FEED, { xml: rss([{ guid: "brand-new", title: "Episode 6", day: 6 }, ...migrated]) });
    const refreshed = await call("POST", "/api/podcasts/refresh", { podcastId });
    expect(refreshed.body.polled[0]).toMatchObject({ status: "updated", added: 1 });

    const after = db.all("episodes");
    expect(after).toHaveLength(6);
    expect(after.filter((e) => e.guid !== "brand-new").map((e) => e.id).toSorted()).toEqual(before);
    expect(after.filter((e) => e.guid.startsWith("new-host-"))).toHaveLength(5);
  });

  test("episodes beyond the latest 25 are pruned unless they have listening state or a playlist lists them", async () => {
    const { feeds, call, db } = harness();
    feeds.set(FEED, { xml: rss(episodes(25)) });
    const { body } = await call("POST", "/api/podcasts", { feedUrl: FEED });
    const byGuid = (guid: string) => db.all("episodes", "guid = ?", [guid])[0]!;
    const listened = byGuid("ep-1");
    const queued = byGuid("ep-2");
    const now = new Date().toISOString();
    db.commit(
      db.put("media_state", {
        id: listened.id,
        mediaKind: "episode",
        positionSeconds: 120,
        isFinished: false,
        finishedAt: null,
        lastHeardAt: now,
        timeListenedSeconds: 120,
        rating: null,
        isFavorite: false,
        isArchived: false,
        isManuallyAdded: false,
        overrides: {},
        updatedAt: now,
      }),
      db.put("playlists", {
        id: "queue",
        name: "Queue",
        kind: "queue",
        color: "orange",
        icon: "list.bullet",
        sortOrder: "manual",
        position: 0,
        rules: {},
        itemIds: [queued.id],
        createdAt: now,
        updatedAt: now,
      }),
    );

    feeds.set(FEED, { xml: rss(episodes(30)) });
    await call("POST", "/api/podcasts/refresh", { podcastId: body.podcast.id });

    const guids = new Set(db.all("episodes").map((e) => e.guid));
    expect(guids.size).toBe(27);
    for (let n = 6; n <= 30; n++) expect(guids.has(`ep-${n}`)).toBe(true);
    expect(guids.has("ep-1")).toBe(true);
    expect(guids.has("ep-2")).toBe(true);
    expect(guids.has("ep-3")).toBe(false);
  });

  test("a feed that moved via itunes:new-feed-url is still the same podcast under its old URL", async () => {
    const { feeds, call, db } = harness();
    const MOVED = "https://new-host.example.com/show.xml";
    feeds.set(FEED, { xml: rss(episodes(2), { movedTo: MOVED }) });
    feeds.set(MOVED, { xml: rss(episodes(2)) });
    const first = await call("POST", "/api/podcasts", { feedUrl: FEED });
    expect(db.get("podcasts", first.body.podcast.id)?.feedUrl).toBe(MOVED);

    const again = await call("POST", "/api/podcasts", { feedUrl: FEED });
    expect(again.body.podcast.id).toBe(first.body.podcast.id);
    expect(db.count("podcasts")).toBe(1);
  });

  test("a feed without show artwork takes the Apple artwork it was subscribed with, else its newest episode's", async () => {
    const { feeds, call, db } = harness();
    const APPLE = "https://is1-ssl.mzstatic.com/show.jpg";
    const trailer = { guid: "trailer", title: "Trailer", day: 0, art: "https://cdn.example.com/trailer.jpg" };
    const withArt = (n: number) => [
      trailer,
      ...episodes(n).map((e) => ({ ...e, art: `https://cdn.example.com/${e.guid}.jpg` })),
    ];
    feeds.set(FEED, { xml: rss(withArt(2), { showArt: false }) });

    const plain = await call("POST", "/api/podcasts", { feedUrl: FEED });
    expect(db.get("podcasts", plain.body.podcast.id)?.artworkUrl).toBe("https://cdn.example.com/ep-2.jpg");

    feeds.set(FEED, { xml: rss(withArt(3), { showArt: false }) });
    await call("POST", "/api/podcasts/refresh", { podcastId: plain.body.podcast.id });
    expect(db.get("podcasts", plain.body.podcast.id)?.artworkUrl).toBe("https://cdn.example.com/ep-2.jpg");

    await call("POST", "/api/podcasts", { feedUrl: FEED, artworkUrl: APPLE });
    expect(db.get("podcasts", plain.body.podcast.id)?.artworkUrl).toBe(APPLE);
  });

  test("previewing a feed before subscribing writes nothing synced", async () => {
    const { feeds, call, space } = harness();
    feeds.set(FEED, { xml: rss(episodes(30)) });
    const before = space.head();

    const { status, body } = await call("GET", `/api/podcasts/preview?feedUrl=${encodeURIComponent(FEED)}`);
    expect(status).toBe(200);
    expect(body).toMatchObject({ title: "Show", author: "Host", artworkUrl: "https://cdn.example.com/art.jpg" });
    expect(body.episodes).toHaveLength(30);
    expect(space.head()).toBe(before);
  });

  test("a show stored without artwork gets its newest stored episode's artwork on the next poll", async () => {
    const { feeds, call, db } = harness();
    feeds.set(FEED, { xml: rss([{ guid: "ep-1", title: "One", day: 1, art: "https://cdn.example.com/1.jpg" }], { showArt: false }) });
    const { body } = await call("POST", "/api/podcasts", { feedUrl: FEED });
    db.commit(db.patch("podcasts", body.podcast.id, { artworkUrl: null }));

    await call("POST", "/api/podcasts/refresh", { podcastId: body.podcast.id });
    expect(db.get("podcasts", body.podcast.id)?.artworkUrl).toBe("https://cdn.example.com/1.jpg");
  });

  test("polls send conditional GET headers from _podcast_polls and a 304 writes nothing synced", async () => {
    const { feeds, call, db, requests, space } = harness();
    feeds.set(FEED, { xml: rss(episodes(3)), etag: '"v1"' });
    const { body } = await call("POST", "/api/podcasts", { feedUrl: FEED });
    expect(getPoll(db, body.podcast.id)?.etag).toBe('"v1"');

    const head = space.head();
    const polled = await call("POST", "/api/podcasts/refresh", { podcastId: body.podcast.id });
    expect(requests.at(-1)!.headers["If-None-Match"]).toBe('"v1"');
    expect(polled.body.polled[0].status).toBe("not-modified");
    expect(space.head()).toBe(head);
    expect(db.get("podcasts", body.podcast.id)).not.toHaveProperty("etag");

    feeds.delete(FEED);
    const failed = await call("POST", "/api/podcasts/refresh", { podcastId: body.podcast.id });
    expect(failed.body.polled[0].status).toBe("error");
    expect(getPoll(db, body.podcast.id)).toMatchObject({ consecutive_errors: 1, etag: '"v1"' });
  });

  test("poll-cron fetches at most 8 subscribed feeds per run, stalest and never-polled first", async () => {
    const { feeds, call, requests, db } = harness();
    const urls = Array.from({ length: 11 }, (_, i) => `https://feeds.example.com/${i}.xml`);
    for (const url of urls) feeds.set(url, { xml: rss(episodes(1)) });
    const opml = `<opml version="1.0"><body>${urls.map((u) => `<outline type="rss" text="x" xmlUrl="${u}"/>`).join("")}</body></opml>`;
    const imported = await call("POST", "/api/podcasts/import-opml", { xml: opml });
    expect(imported.body.polled).toHaveLength(8);
    expect(imported.body.pending).toBe(3);

    const polledIds = new Set(imported.body.polled.map((p: { podcastId: string }) => p.podcastId));
    const neverPolled = db.all("podcasts").filter((p) => !polledIds.has(p.id)).map((p) => p.feedUrl);
    expect(neverPolled).toHaveLength(3);

    requests.length = 0;
    await call("POST", "/api/podcasts/poll-cron");
    expect(requests).toHaveLength(8);
    for (const url of neverPolled) expect(requests.map((r) => r.url)).toContain(url);
  });

  test("OPML import seeds played and progress state only where no media_state exists yet", async () => {
    const { feeds, call, db } = harness();
    feeds.set(FEED, { xml: rss(episodes(3)) });
    const opml = `<?xml version="1.0"?><opml version="1.0"><body><outline text="feeds">
      <outline type="rss" overcastId="111" text="Show" xmlUrl="${FEED}">
        <outline type="podcast-episode" played="1" enclosureUrl="https://cdn.example.com/ep-1.mp3" title="Episode 1"/>
        <outline type="podcast-episode" progress="300" enclosureUrl="https://cdn.example.com/ep-2.mp3" title="Episode 2"/>
      </outline></outline>
      <outline text="playlists"><outline type="podcast-playlist" title="Morning" smart="1" sorting="chronological" includePodcastIds="111"/></outline>
    </body></opml>`;
    const first = await call("POST", "/api/podcasts/import-opml", { xml: opml });
    expect(first.status).toBe(200);
    const id = (guid: string) => db.all("episodes", "guid = ?", [guid])[0]!.id;
    expect(db.get("media_state", id("ep-1"))).toMatchObject({ isFinished: true });
    expect(db.get("media_state", id("ep-2"))).toMatchObject({ positionSeconds: 300, isFinished: false });

    db.commit(db.patch("media_state", id("ep-2"), { positionSeconds: 999 }));
    const again = await call("POST", "/api/podcasts/import-opml", { xml: opml });
    expect(again.body.seededStates).toBe(0);
    expect(again.body.seededPlaylists).toBe(0);
    expect(db.get("media_state", id("ep-2"))?.positionSeconds).toBe(999);

    const playlist = db.all("playlists").find((p) => p.name === "Morning")!;
    expect(playlist).toMatchObject({ name: "Morning", sortOrder: "oldest" });
    expect((playlist.rules as { includedPodcastIds: string[] }).includedPodcastIds).toEqual([db.all("podcasts")[0]!.id]);
  });
});
