import { describe, expect, test } from "bun:test";
import { bunSqlite } from "sync-engine/bun-sqlite";
import { createSpace, handleSync } from "sync-engine/core";
import { schema } from "../../shared/db/schema";
import { handle } from "./api";
import { DEV_OWNER_TOKEN, parseConfig } from "./config";
import { VELOCIPOD_SERVER_MIGRATION } from "./db";
import { localBucket } from "./local-bucket";
import { mediaRoute } from "./media";
import { createSpaceApi } from "./space-api";

const noopReport = { captureMessage: () => {}, captureException: () => {} };

function makeHarness() {
  const driver = bunSqlite(":memory:");
  const space = createSpace(driver, schema, { serverMigration: VELOCIPOD_SERVER_MIGRATION });
  space.migrate();
  const bucket = localBucket(null);
  const config = parseConfig({ APP_ENV: "development" });
  const spaceApi = createSpaceApi({ space, driver, publish: () => {} });
  const send = (path: string, init: RequestInit = {}) =>
    handle(new Request(`http://localhost${path}`, init), {
      config,
      report: noopReport,
      media: (req) => mediaRoute(req, bucket),
      spaceApi,
      engine: (req) => handleSync(space, req),
    });
  return { send, bucket, space, driver };
}

const auth = { Authorization: `Bearer ${DEV_OWNER_TOKEN}` };

describe("server api contracts", () => {
  test("unauthenticated requests to sync and media are rejected with 401", async () => {
    const { send } = makeHarness();
    const res1 = await send("/api/sync", { method: "POST", body: "{}" });
    const res2 = await send("/api/media/audiobooks/test.m4b");
    expect(res1.status).toBe(401);
    expect(res2.status).toBe(401);
  });

  test("re-importing an audiobook catalog row never overwrites existing user media_state", async () => {
    const { send } = makeHarness();
    const book = {
      id: "B009PRJ6BS",
      title: "Antifragile",
      authors: ["Nassim Nicholas Taleb"],
      durationSeconds: 58483,
      audioKey: "audiobooks/B009PRJ6BS/abc.m4b",
      audioSizeBytes: 1000,
      audioHash: "abc",
      sampleRateHz: 44100,
      chapters: [{ id: 0, title: "Intro", startSeconds: 0, endSeconds: 100 }],
      seedState: { positionSeconds: 120, isFinished: false },
    };

    const first = await send("/api/admin/audiobooks", {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({ audiobooks: [book] }),
    });
    expect(first.status).toBe(200);
    expect((await first.json()).seededStates).toBe(1);

    // User advances playback position via sync
    const syncRes = await send("/api/sync", {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({
        protocol: 2,
        client: "iphone-1",
        cursor: 0,
        writes: [
          {
            seq: 1,
            table: "media_state",
            id: "B009PRJ6BS",
            op: "patch",
            values: { position_seconds: 9999, rating: 5, updated_at: "2026-11-28T15:00:00.000Z" },
          },
        ],
      }),
    });
    expect(syncRes.status).toBe(200);

    // Re-importing the catalog with seedState does NOT overwrite user's position or rating
    const second = await send("/api/admin/audiobooks", {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({
        audiobooks: [{ ...book, title: "Antifragile (Updated)", seedState: { positionSeconds: 0, isFinished: false } }],
      }),
    });
    expect(second.status).toBe(200);
    expect((await second.json()).seededStates).toBe(0);

    const pull = await send("/api/sync", {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({ protocol: 2, client: "iphone-2", cursor: 0, writes: [] }),
    });
    const body = (await pull.json()) as { rows: { table: string; id: string; values: Record<string, unknown> }[] };
    const bookRow = body.rows.find((r) => r.table === "audiobooks" && r.id === "B009PRJ6BS");
    const stateRow = body.rows.find((r) => r.table === "media_state" && r.id === "B009PRJ6BS");
    expect(bookRow?.values.title).toBe("Antifragile (Updated)");
    expect(stateRow?.values.position_seconds).toBe(9999);
    expect(stateRow?.values.rating).toBe(5);
  });

  test("a catalog re-import keeps the transcript attached to a book", async () => {
    const { send } = makeHarness();
    const post = (path: string, body: unknown) =>
      send(path, { method: "POST", headers: { ...auth, "Content-Type": "application/json" }, body: JSON.stringify(body) });
    const book = { id: "B00TEST", title: "Artemis", durationSeconds: 100, audioKey: "audiobooks/B00TEST/a.m4b", audioSizeBytes: 1 };
    const transcriptKey = "audiobooks/B00TEST/t.json";

    expect((await post("/api/admin/audiobooks", { audiobooks: [book] })).status).toBe(200);
    expect((await post("/api/admin/audiobooks/transcripts", { transcripts: [{ id: "B00TEST", transcriptKey }] })).status).toBe(200);
    expect((await post("/api/admin/audiobooks", { audiobooks: [{ ...book, title: "Artemis (Updated)" }] })).status).toBe(200);
    expect((await post("/api/admin/audiobooks/transcripts", { transcripts: [{ id: "unknown", transcriptKey }] })).status).toBe(404);

    const pull = await post("/api/sync", { protocol: 2, client: "iphone-1", cursor: 0, writes: [] });
    const body = (await pull.json()) as { rows: { table: string; id: string; values: Record<string, unknown> }[] };
    const row = body.rows.find((r) => r.table === "audiobooks" && r.id === "B00TEST");
    expect(row?.values.title).toBe("Artemis (Updated)");
    expect(row?.values.transcript_key).toBe(transcriptKey);
  });

  test("media route supports HTTP Range 206, 416, 304, and refuses DELETE", async () => {
    const { send, bucket } = makeHarness();
    const payload = new TextEncoder().encode("0123456789abcdefghij");
    await bucket.put("audiobooks/test/file.m4b", payload, {
      httpMetadata: { contentType: "audio/mp4" },
    });

    const partial = await send("/api/media/audiobooks/test/file.m4b", {
      headers: { ...auth, Range: "bytes=5-14" },
    });
    expect(partial.status).toBe(206);
    expect(partial.headers.get("content-range")).toBe("bytes 5-14/20");
    expect(await partial.text()).toBe("56789abcde");

    const invalid = await send("/api/media/audiobooks/test/file.m4b", {
      headers: { ...auth, Range: "bytes=100-200" },
    });
    expect(invalid.status).toBe(416);

    const etag = partial.headers.get("etag")!;
    const cached = await send("/api/media/audiobooks/test/file.m4b", {
      headers: { ...auth, "If-None-Match": etag },
    });
    expect(cached.status).toBe(304);

    const del = await send("/api/media/audiobooks/test/file.m4b", {
      method: "DELETE",
      headers: auth,
    });
    expect(del.status).toBe(405);
  });
});
