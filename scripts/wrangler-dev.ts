import { spawnSync } from "node:child_process";
import { envValues } from "./lib";

const base = envValues(undefined, ["API_PORT"]).API_PORT;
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
