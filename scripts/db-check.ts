/**
 * Runs production Velocipod space migrations (fresh + upgraded) and asserts `EXPLAIN QUERY PLAN` uses selective
 * indexes on hot server queries.
 */
import { bunSqlite } from "sync-engine/bun-sqlite";
import { createSpace, type SqlDriver, type SqlValue } from "sync-engine/core";
import { VELOCIPOD_SERVER_MIGRATION } from "../server/src/db";
import { schema } from "../shared/db/schema";

type QueryCheck = {
  name: string;
  sql: string;
  params?: SqlValue[];
  mustInclude: RegExp[];
  forbid?: RegExp[];
};

const FORBID_DEFAULT = [/\bSCAN\b/i, /\bUSE TEMP B-TREE\b/i];

function checkPlans(driver: SqlDriver, label: string, checks: QueryCheck[]) {
  const failures: string[] = [];
  for (const check of checks) {
    const plan = driver
      .exec(`EXPLAIN QUERY PLAN ${check.sql}`, check.params ?? [])
      .map((row) => String(row.detail))
      .join(" | ");
    for (const pattern of check.forbid ?? FORBID_DEFAULT) {
      if (pattern.test(plan)) {
        failures.push(`[${label}] ${check.name}: forbidden ${pattern} in plan "${plan}"\n  SQL: ${check.sql}`);
      }
    }
    for (const pattern of check.mustInclude) {
      if (!pattern.test(plan)) {
        failures.push(`[${label}] ${check.name}: missing ${pattern} in plan "${plan}"\n  SQL: ${check.sql}`);
      }
    }
  }
  if (failures.length) throw new Error(`db:check failed:\n${failures.join("\n")}`);
}

const HOT_QUERIES: QueryCheck[] = [
  {
    name: "hasSubscribedFeeds check",
    sql: "SELECT 1 FROM podcasts WHERE is_subscribed = 1 LIMIT 1",
    mustInclude: [/SEARCH podcasts USING COVERING INDEX idx_podcasts_subscribed/i],
  },
  {
    name: "stalestPodcastIds subscribed join",
    sql: `SELECT p.id AS id FROM podcasts p
          LEFT JOIN _podcast_polls pp ON pp.podcast_id = p.id
          WHERE p.is_subscribed = 1
          ORDER BY pp.last_polled_at ASC NULLS FIRST, p.id ASC
          LIMIT ?`,
    params: [8],
    mustInclude: [
      /SEARCH p USING COVERING INDEX idx_podcasts_subscribed/i,
      /SEARCH pp USING INDEX sqlite_autoindex__podcast_polls_1/i,
    ],
    // Small subscribed-feed set sorted by joined last_polled_at; table scan on podcasts/polls is still forbidden.
    forbid: [/\bSCAN\b/i],
  },
  {
    name: "podcastByFeedUrl lookup",
    sql: "SELECT * FROM podcasts WHERE feed_url = ?",
    params: ["https://example.com/feed.xml"],
    mustInclude: [/SEARCH podcasts USING INDEX idx_podcasts_feed_url/i],
  },
  {
    name: "episodes by podcast_id",
    sql: "SELECT * FROM episodes WHERE podcast_id = ?",
    params: ["pod-1"],
    mustInclude: [/SEARCH episodes USING INDEX idx_episodes_podcast_id/i],
  },
  {
    name: "bookmarks by media_id",
    sql: "SELECT * FROM bookmarks WHERE media_id = ?",
    params: ["ep-1"],
    mustInclude: [/SEARCH bookmarks USING INDEX idx_bookmarks_media_id/i],
  },
];

// Fresh database
{
  const driver = bunSqlite(":memory:");
  const space = createSpace(driver, schema, { serverMigration: VELOCIPOD_SERVER_MIGRATION });
  space.migrate();
  space.migrate();
  checkPlans(driver, "fresh", HOT_QUERIES);
}

// Upgraded database from pre-migration state
{
  const driver = bunSqlite(":memory:");
  createSpace(driver, schema).migrate();
  const upgraded = createSpace(driver, schema, { serverMigration: VELOCIPOD_SERVER_MIGRATION });
  upgraded.migrate();
  checkPlans(driver, "upgraded", HOT_QUERIES);
}

console.log(`db:check passed (${HOT_QUERIES.length} hot queries verified on fresh and upgraded databases)`);
