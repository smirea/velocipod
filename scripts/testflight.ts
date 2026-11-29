#!/usr/bin/env bun
/**
 * Runs `app-ios/scripts/archive` with the App Store Connect key from the environment, which
 * `bun run testflight [--export-only]` fills from env-manager prod. The key file lives outside the repository
 * and is deleted afterwards.
 */
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const key = process.env.ASC_PRIVATE_KEY_B64;
if (!key) {
  console.error("ASC_PRIVATE_KEY_B64 is not in the environment. Run bun run testflight.");
  process.exit(1);
}
const directory = mkdtempSync(join(tmpdir(), "velocipod-asc-"));
const path = join(directory, "AuthKey.p8");
let status: number | null;
try {
  writeFileSync(path, Buffer.from(key, "base64"), { mode: 0o600 });
  status = spawnSync(
    new URL("../app-ios/scripts/archive", import.meta.url).pathname,
    process.argv.slice(2),
    { stdio: "inherit", env: { ...process.env, ASC_KEY_PATH: path } },
  ).status;
} finally {
  rmSync(directory, { recursive: true, force: true });
}
process.exit(status ?? 1);
