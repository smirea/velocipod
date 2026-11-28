import { basename, join } from "node:path";

/** One local SQLite database per checkout so worktrees stay isolated. */
export const DATA_FILE = (() => {
  const root = join(import.meta.dir, "../..");
  return join(root, ".data", `${basename(root)}.sqlite`);
})();
