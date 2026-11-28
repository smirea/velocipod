import { readFileSync } from "node:fs";
import { join } from "node:path";
import { generate } from "sync-engine/schema";
import { schema } from "../shared/db/schema";
import { SWIFT_SCHEMA } from "./generate";

const root = join(import.meta.dir, "..");
const current = readFileSync(join(root, SWIFT_SCHEMA), "utf8");
const expected = generate({ schema }).swift;

if (current !== expected) {
  console.error(`${SWIFT_SCHEMA} is stale. Run bun run generate.`);
  process.exit(1);
}
