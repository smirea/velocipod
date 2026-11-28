import { $ } from "bun";
import { appendFileSync } from "node:fs";
import { extname } from "node:path";
import { env } from "node:process";

const { BASE_SHA: base, HEAD_SHA: head, EVENT_NAME: event, GITHUB_OUTPUT: output } = env;
if (!head || !event || !output) throw new Error("Missing change detection environment");

const missingBase =
  !base ||
  /^0+$/.test(base) ||
  (await $`git cat-file -e ${base}^{commit}`.nothrow().quiet()).exitCode !== 0;
const full = event === "workflow_dispatch" || missingBase;
const comparison = event === "pull_request" ? `${base}...${head}` : `${base}..${head}`;
const paths = (
  full ? [] : (await $`git diff --name-only -z ${comparison}`.text()).split("\0")
).filter(
  (name) =>
    name && ![".md", ".rst"].includes(extname(name).toLowerCase()) && !name.startsWith("docs/"),
);
const common = full || paths.some((name) => name.startsWith(".github/"));
const swift =
  common ||
  paths.some(
    (name) =>
      ["app-ios/", ".env", ".bun-version"].some((prefix) => name.startsWith(prefix)) ||
      ["package.json", "bun.lock", "bun.lockb"].includes(name),
  );

appendFileSync(output, `swift=${swift}\n`);
