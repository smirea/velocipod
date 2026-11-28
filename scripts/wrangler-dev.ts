import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { parseDotenv, readOverride } from "./lib";

const root = join(import.meta.dir, "..");
const base =
  readOverride(root)?.API_PORT ??
  parseDotenv(readFileSync(join(root, ".env"), "utf8")).API_PORT;
const port = String(Number(base) + 2);
const result = spawnSync(
  "bunx",
  [
    "wrangler",
    "dev",
    "--var",
    "APP_ENV:development",
    "--port",
    port,
    "--local-upstream",
    `127.0.0.1:${port}`,
    ...process.argv.slice(2),
  ],
  { stdio: "inherit" },
);
process.exit(result.status ?? 1);
