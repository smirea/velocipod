import { z } from "zod";
import { ensureServerTables, openDb } from "./db";
import { ApiError, errorResponse } from "./http";
import type { Space, SqlDriver } from "sync-engine/core";

const chapterSchema = z.object({
  id: z.number().int().nonnegative(),
  title: z.string(),
  startSeconds: z.number().nonnegative(),
  endSeconds: z.number().nonnegative(),
});

const audiobookUpsertSchema = z.object({
  id: z.string().min(1),
  title: z.string().min(1),
  subtitle: z.string().default(""),
  authors: z.array(z.string()).default([]),
  narrators: z.array(z.string()).default([]),
  series: z.array(z.string()).default([]),
  genres: z.array(z.string()).default([]),
  description: z.string().default(""),
  publisher: z.string().default(""),
  publishedYear: z.string().default(""),
  asin: z.string().nullable().default(null),
  isbn: z.string().nullable().default(null),
  durationSeconds: z.number().nonnegative(),
  audioKey: z.string().min(1),
  audioSizeBytes: z.number().int().nonnegative(),
  audioHash: z.string().default(""),
  sampleRateHz: z.number().int().positive().default(44100),
  integratedLufs: z.number().nullable().default(null),
  coverKey: z.string().nullable().default(null),
  pdfKey: z.string().nullable().default(null),
  chapters: z.array(chapterSchema).default([]),
  /** Optional initial user state — ONLY inserted if no `media_state` row exists yet for this book. */
  seedState: z
    .object({
      positionSeconds: z.number().nonnegative().default(0),
      isFinished: z.boolean().default(false),
      finishedAt: z.string().nullable().default(null),
      lastHeardAt: z.string().nullable().default(null),
      timeListenedSeconds: z.number().nonnegative().default(0),
      rating: z.number().int().min(1).max(5).nullable().default(null),
      isFavorite: z.boolean().default(false),
      isArchived: z.boolean().default(false),
    })
    .optional(),
  /** Optional initial bookmarks — inserted only if their id does not exist yet. */
  seedBookmarks: z
    .array(
      z.object({
        id: z.string().min(1),
        positionSeconds: z.number().nonnegative(),
        endPositionSeconds: z.number().nonnegative().nullable().default(null),
        title: z.string().default(""),
        note: z.string().default(""),
        createdAt: z.string(),
      }),
    )
    .optional(),
});

const batchAudiobooksSchema = z.object({
  audiobooks: z.array(audiobookUpsertSchema).min(1).max(200),
});

const batchTranscriptsSchema = z.object({
  transcripts: z.array(z.object({ id: z.string().min(1), transcriptKey: z.string().min(1) })).min(1).max(200),
});

export type SpaceApiDeps = {
  space: Space;
  driver: SqlDriver;
  publish: (head: number) => void;
  /** Podcast route handler plugged in by `server/src/podcasts/`. */
  podcasts?: (request: Request, db: ReturnType<typeof openDb>, publish: (head: number) => void) => Promise<Response>;
};

/** Seeds singleton defaults once on the server so fresh installs never clobber a synced Queue or settings. */
function ensureDefaultRows(db: ReturnType<typeof openDb>) {
  const now = new Date().toISOString();
  const changes: Parameters<typeof db.commit> = [];
  if (!db.get("playlists", "queue")) {
    changes.push(
      db.put("playlists", {
        id: "queue",
        name: "Queue",
        kind: "queue",
        color: "orange",
        icon: "text.line.first.and.arrowtriangle.forward",
        sortOrder: "manual",
        position: 0,
        rules: {},
        itemIds: [],
        createdAt: now,
        updatedAt: now,
      }),
    );
  }
  if (!db.get("playlists", "smart-recent")) {
    changes.push(
      db.put("playlists", {
        id: "smart-recent",
        name: "Recent Episodes",
        kind: "smart",
        color: "blue",
        icon: "clock",
        sortOrder: "newest",
        position: 1,
        rules: {
          includedPodcastIds: [],
          excludedPodcastIds: [],
          priorityPodcastIds: [],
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
  if (!db.get("settings", "settings")) {
    changes.push(
      db.put("settings", {
        id: "settings",
        playback: {},
        storage: {},
        podcasts: {},
        host: {},
        stats: {},
        updatedAt: now,
      }),
    );
  }
  if (changes.length) db.commit(...changes);
}

export function createSpaceApi({ space, driver, publish, podcasts }: SpaceApiDeps) {
  ensureServerTables(driver);
  const db = openDb(space, driver);
  ensureDefaultRows(db);

  return async function handleSpaceApi(request: Request): Promise<Response> {
    const url = new URL(request.url);
    try {
      if (request.method === "POST" && url.pathname === "/api/admin/audiobooks") {
        const parsed = batchAudiobooksSchema.safeParse(await request.json());
        if (!parsed.success) {
          return errorResponse(400, "Invalid audiobook payload", parsed.error.issues);
        }
        const now = new Date().toISOString();
        const before = space.head();
        const changes: Parameters<typeof db.commit> = [];
        let seededStates = 0;
        let seededBookmarks = 0;

        for (const item of parsed.data.audiobooks) {
          const existing = db.get("audiobooks", item.id);
          changes.push(
            db.put("audiobooks", {
              id: item.id,
              title: item.title,
              subtitle: item.subtitle,
              authors: item.authors,
              narrators: item.narrators,
              series: item.series,
              genres: item.genres,
              description: item.description,
              publisher: item.publisher,
              publishedYear: item.publishedYear,
              asin: item.asin,
              isbn: item.isbn,
              durationSeconds: item.durationSeconds,
              audioKey: item.audioKey,
              audioSizeBytes: item.audioSizeBytes,
              audioHash: item.audioHash,
              sampleRateHz: item.sampleRateHz,
              integratedLufs: item.integratedLufs,
              coverKey: item.coverKey,
              pdfKey: item.pdfKey,
              // Transcripts are attached by `POST /api/admin/audiobooks/transcripts`, so a catalog re-import keeps them.
              transcriptKey: existing?.transcriptKey ?? null,
              chapters: item.chapters,
              createdAt: existing?.createdAt ?? now,
              updatedAt: now,
            }),
          );

          if (item.seedState && !db.get("media_state", item.id)) {
            seededStates += 1;
            changes.push(
              db.put("media_state", {
                id: item.id,
                mediaKind: "audiobook",
                positionSeconds: item.seedState.positionSeconds,
                isFinished: item.seedState.isFinished,
                finishedAt: item.seedState.finishedAt,
                lastHeardAt: item.seedState.lastHeardAt,
                timeListenedSeconds: item.seedState.timeListenedSeconds,
                rating: item.seedState.rating,
                isFavorite: item.seedState.isFavorite,
                isArchived: item.seedState.isArchived,
                isManuallyAdded: false,
                overrides: {},
                updatedAt: now,
              }),
            );
          }

          for (const bm of item.seedBookmarks ?? []) {
            if (!db.get("bookmarks", bm.id)) {
              seededBookmarks += 1;
              changes.push(
                db.put("bookmarks", {
                  id: bm.id,
                  mediaKind: "audiobook",
                  mediaId: item.id,
                  positionSeconds: bm.positionSeconds,
                  endPositionSeconds: bm.endPositionSeconds,
                  title: bm.title,
                  note: bm.note,
                  createdAt: bm.createdAt,
                  updatedAt: bm.createdAt,
                }),
              );
            }
          }
        }

        const head = db.commit(...changes);
        if (head > before) publish(head);
        return Response.json({
          ok: true,
          upserted: parsed.data.audiobooks.length,
          seededStates,
          seededBookmarks,
          head,
        });
      }

      if (request.method === "POST" && url.pathname === "/api/admin/audiobooks/transcripts") {
        const parsed = batchTranscriptsSchema.safeParse(await request.json());
        if (!parsed.success) {
          return errorResponse(400, "Invalid transcript payload", parsed.error.issues);
        }
        const missing = parsed.data.transcripts.filter((t) => !db.get("audiobooks", t.id)).map((t) => t.id);
        if (missing.length) return errorResponse(404, `Unknown audiobook id(s): ${missing.join(", ")}`);
        const before = space.head();
        const changes: Parameters<typeof db.commit> = [];
        for (const { id, transcriptKey } of parsed.data.transcripts) {
          const existing = db.get("audiobooks", id)!;
          if (existing.transcriptKey === transcriptKey) continue;
          changes.push(db.put("audiobooks", { ...existing, transcriptKey, updatedAt: new Date().toISOString() }));
        }
        const head = changes.length ? db.commit(...changes) : before;
        if (head > before) publish(head);
        return Response.json({ ok: true, updated: changes.length, head });
      }

      if (url.pathname.startsWith("/api/podcasts")) {
        if (!podcasts) return errorResponse(501, "Podcast endpoints not yet registered");
        return await podcasts(request, db, publish);
      }

      return errorResponse(404, "Not found");
    } catch (err) {
      if (err instanceof ApiError) return errorResponse(err.status, err.message);
      console.error(err);
      return errorResponse(500, err instanceof Error ? err.message : "Internal error");
    }
  };
}
