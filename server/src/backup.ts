import type { R2Bucket } from "@cloudflare/workers-types";

export const BACKUP_CRON = "0 9 * * *";
const BACKUP_PREFIX = "sqlite/";
const BACKUPS_KEPT = 30;

const backupKey = (at: Date) => `${BACKUP_PREFIX}${at.toISOString().slice(0, 10)}.json`;

export async function backup(
  tables: Record<string, unknown[]>,
  bucket: R2Bucket,
  at: Date,
): Promise<string> {
  const key = backupKey(at);
  await bucket.put(key, JSON.stringify({ at: at.toISOString(), tables }), {
    httpMetadata: { contentType: "application/json" },
  });
  const keys: string[] = [];
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix: BACKUP_PREFIX, cursor });
    keys.push(...page.objects.map((object) => object.key));
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  const stale = keys.sort().slice(0, -BACKUPS_KEPT);
  if (stale.length) await bucket.delete(stale);
  return key;
}
