#!/usr/bin/env bun
import { spawnSync } from "node:child_process";
import { dirname } from "node:path";

const git = (...args: string[]) => spawnSync("git", args, { encoding: "utf8" }).stdout.trim();

export function assertNotBare(after?: string) {
  if (git("config", "--type=bool", "--get", "core.bare") !== "true") return;
  const common = git("rev-parse", "--path-format=absolute", "--git-common-dir");
  console.error(
    [
      `core.bare is true in ${common}/config${after ? `, set during ${after}` : ""}.`,
      "Restore the main checkout with:",
      `  git -C ${dirname(common)} config core.bare false`,
    ].join("\n"),
  );
  process.exit(1);
}

if (import.meta.main) assertNotBare();
