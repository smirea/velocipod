import { getTableColumns } from "drizzle-orm";
import type { ServerMigration, ServerWrite, ServerWriter, Space, SqlDriver, SqlValue, Values } from "sync-engine/core";
import { SYNCED_TABLES, type SyncedTable } from "../../shared/db/schema";
import { ApiError } from "./http";

export type RowOf<T extends SyncedTable> = (typeof SYNCED_TABLES)[T]["$inferSelect"];

type Change = { table: SyncedTable; id: string } & (
  | { op: "put" | "patch"; values: Values }
  | { op: "delete" }
);

/** Sorted-key compact JSON matching Swift's `RowJSON` so unchanged re-saves fire no update triggers. */
export function stableJson(value: unknown): string {
  return JSON.stringify(value, (_key, inner) =>
    inner && typeof inner === "object" && !Array.isArray(inner)
      ? Object.fromEntries(
          Object.keys(inner)
            .toSorted()
            .map((key) => [key, inner[key]]),
        )
      : inner,
  );
}

/** Ensures server-only internal tables and query indexes exist outside the synced schema. */
export function ensureServerTables(driver: SqlDriver) {
  driver.exec(`
    CREATE TABLE IF NOT EXISTS _podcast_polls (
      podcast_id TEXT PRIMARY KEY,
      etag TEXT,
      last_modified TEXT,
      last_polled_at TEXT,
      last_error TEXT,
      consecutive_errors INTEGER NOT NULL DEFAULT 0
    )
  `);
  driver.exec(`
    CREATE TABLE IF NOT EXISTS _podcast_seed_blobs (
      podcast_id TEXT PRIMARY KEY,
      seeds_json TEXT NOT NULL
    )
  `);
  driver.exec(`
    CREATE TABLE IF NOT EXISTS _podcast_feed_aliases (
      feed_url TEXT PRIMARY KEY,
      podcast_id TEXT NOT NULL
    )
  `);
  driver.exec("CREATE INDEX IF NOT EXISTS idx_episodes_podcast_id ON episodes(podcast_id)");
  driver.exec("CREATE INDEX IF NOT EXISTS idx_media_state_kind ON media_state(media_kind)");
  driver.exec("CREATE INDEX IF NOT EXISTS idx_podcasts_feed_url ON podcasts(feed_url)");
  driver.exec(
    "CREATE INDEX IF NOT EXISTS idx_podcasts_subscribed ON podcasts(is_subscribed, id) WHERE is_subscribed = 1",
  );
  driver.exec("CREATE INDEX IF NOT EXISTS idx_bookmarks_media_id ON bookmarks(media_id)");
}

/** Seeds singleton defaults once during server migration so fresh installs never clobber synced Queue or settings. */
function seedDefaultRows(driver: SqlDriver, server: ServerWriter) {
  const now = new Date().toISOString();
  if (!driver.exec("SELECT 1 FROM playlists WHERE id = 'queue'").length) {
    server.put("playlists", "queue", {
      name: "Queue",
      kind: "queue",
      color: "orange",
      icon: "text.line.first.and.arrowtriangle.forward",
      sort_order: "manual",
      position: 0,
      rules: stableJson({}),
      item_ids: stableJson([]),
      created_at: now,
      updated_at: now,
    });
  }
  if (!driver.exec("SELECT 1 FROM playlists WHERE id = 'smart-recent'").length) {
    server.put("playlists", "smart-recent", {
      name: "Recent Episodes",
      kind: "smart",
      color: "blue",
      icon: "clock",
      sort_order: "newest",
      position: 1,
      rules: stableJson({
        includedPodcastIds: [],
        excludedPodcastIds: [],
        priorityPodcastIds: [],
        includeAudiobooks: false,
        downloadedOnly: false,
        unplayedOnly: true,
      }),
      item_ids: stableJson([]),
      created_at: now,
      updated_at: now,
    });
  }
  if (!driver.exec("SELECT 1 FROM settings WHERE id = 'settings'").length) {
    server.put("settings", "settings", {
      playback: stableJson({}),
      storage: stableJson({}),
      podcasts: stableJson({}),
      host: stableJson({}),
      stats: stableJson({}),
      updated_at: now,
    });
  }
}

export const VELOCIPOD_SERVER_MIGRATION: ServerMigration = {
  descriptor: "velocipod-server-v1",
  apply(driver, server) {
    ensureServerTables(driver);
    seedDefaultRows(driver, server);
  },
};

export function openDb(space: Space, driver: SqlDriver) {
  const columnsOf = (table: SyncedTable) => Object.entries(getTableColumns(SYNCED_TABLES[table]));

  function decode<T extends SyncedTable>(table: T, row: Record<string, SqlValue>): RowOf<T> {
    const columns = columnsOf(table).map(([key, column]) => {
      const value = row[column.name];
      return [key, value === null || value === undefined ? null : column.mapFromDriverValue(value)];
    });
    return Object.fromEntries(columns) as RowOf<T>;
  }

  function encode(table: SyncedTable, values: Record<string, unknown>): Values {
    const encoded: Values = {};
    for (const [key, column] of columnsOf(table)) {
      const value = values[key];
      if (value === undefined || key === "id") continue;
      encoded[column.name] =
        value === null
          ? null
          : column.columnType === "SQLiteTextJson"
            ? stableJson(value)
            : column.mapToDriverValue(value);
    }
    return encoded;
  }

  function all<T extends SyncedTable>(
    table: T,
    where?: string,
    params: SqlValue[] = [],
  ): RowOf<T>[] {
    return driver
      .exec(`SELECT * FROM ${table}${where ? ` WHERE ${where}` : ""}`, params)
      .map((row) => decode(table, row));
  }

  return {
    driver,
    space,
    all,
    count: (table: SyncedTable, where?: string, params: SqlValue[] = []) =>
      Number(
        driver.exec(
          `SELECT COUNT(*) AS n FROM ${table}${where ? ` WHERE ${where}` : ""}`,
          params,
        )[0]!.n,
      ),
    get: <T extends SyncedTable>(table: T, id: string): RowOf<T> | undefined =>
      all(table, "id = ?", [id])[0],
    put: <T extends SyncedTable>(table: T, row: RowOf<T>): Change => ({
      table,
      id: row.id,
      op: "put",
      values: encode(table, row),
    }),
    patch: <T extends SyncedTable>(table: T, id: string, values: Partial<RowOf<T>>): Change => ({
      table,
      id,
      op: "patch",
      values: encode(table, values),
    }),
    delete: (table: SyncedTable, id: string): Change => ({ table, id, op: "delete" }),
    /** Applies writes atomically through `space.write` so they validate, log, and replicate to devices. */
    commit(...changes: Change[]): number {
      if (!changes.length) return space.head();
      const writes: ServerWrite[] = changes.map((c) =>
        c.op === "delete"
          ? { table: c.table, id: c.id, op: "delete" }
          : { table: c.table, id: c.id, op: c.op, values: c.values },
      );
      const { rejected, head } = space.write(writes, undefined, { atomic: true });
      if (rejected.length) {
        throw new ApiError(422, rejected.map((r) => `${r.table} ${r.id}: ${r.reason}`).join("; "));
      }
      return head;
    },
  };
}

export type Db = ReturnType<typeof openDb>;
