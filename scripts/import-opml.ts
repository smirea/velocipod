#!/usr/bin/env bun
/**
 * Imports a podcast OPML (standard, or Overcast's extended export with played/progress and playlists):
 *
 *   bun scripts/import-opml.ts ~/Downloads/overcast.opml [--env local|prod]
 *
 * The server subscribes every feed and fetches 8 per request (Workers Free's subrequest cap), so this
 * keeps calling `/api/podcasts/refresh` until every new feed has been fetched once.
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { DEV_OWNER_TOKEN } from "../server/src/config";
import env from "./env";
import { parseDotenv, readEnv, readOverride } from "./lib";

type PollResult = { podcastId: string; title: string; status: string; added: number; error?: string };
type PollResponse = { polled: PollResult[]; pending: number };

const { values, positionals } = parseArgs({
  args: process.argv.slice(2),
  options: { env: { type: "string", default: "local" } },
  allowPositionals: true,
});
const [file] = positionals;
if (!file || positionals.length > 1) {
  console.error("Usage: bun scripts/import-opml.ts <path.opml> [--env local|prod]");
  process.exit(2);
}
if (values.env !== "local" && values.env !== "prod") {
  console.error(`--env must be local or prod, not ${values.env}`);
  process.exit(2);
}

function target(): { url: string; token: string } {
  if (values.env === "prod") {
    const token = env.PROD_OWNER_TOKEN ?? readEnv("prod").OWNER_TOKEN;
    if (!token) throw new Error("No prod OWNER_TOKEN in env-manager velocipod prod");
    return { url: env.PROD_API_URL, token };
  }
  const root = join(import.meta.dir, "..");
  const url =
    readOverride(root)?.API_URL ?? parseDotenv(readFileSync(join(root, ".env"), "utf8")).API_URL;
  if (!url) throw new Error("No API_URL in .env.override or .env");
  return { url, token: process.env.OWNER_TOKEN || DEV_OWNER_TOKEN };
}

const { url, token } = target();
const xml = readFileSync(file, "utf8");

async function post<T>(path: string, body: unknown): Promise<T> {
  let response: Response;
  try {
    response = await fetch(new URL(path, url), {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
  } catch (error) {
    throw new Error(`${url} is unreachable (${(error as Error).message}). Is the server running?`);
  }
  const text = await response.text();
  if (!response.ok) throw new Error(`${path} answered ${response.status}: ${text.slice(0, 500)}`);
  return JSON.parse(text) as T;
}

function report(polled: PollResult[]) {
  for (const result of polled) {
    const detail = result.status === "error" ? result.error : `${result.added} new episodes`;
    console.log(`  ${result.status === "error" ? "✗" : "✓"} ${result.title}: ${detail}`);
  }
}

console.log(`Importing ${file} into ${url}`);
const imported = await post<
  PollResponse & { podcasts: number; subscribed: number; seededStates: number; seededPlaylists: number }
>("/api/podcasts/import-opml", { xml });
console.log(
  `${imported.podcasts} feeds in OPML, ${imported.subscribed} newly subscribed, ` +
    `${imported.seededStates} progress rows seeded now, ${imported.seededPlaylists} playlists added`,
);
report(imported.polled);

let pending = imported.pending;
while (pending > 0) {
  console.log(`${pending} feeds not fetched yet…`);
  const next = await post<PollResponse>("/api/podcasts/refresh", {});
  report(next.polled);
  if (next.pending >= pending) {
    console.log("No progress on the remaining feeds; the 30-minute poll will retry them.");
    break;
  }
  pending = next.pending;
}
console.log("Done.");
