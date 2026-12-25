import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";

export type Values = Record<string, string>;

type RunOptions = {
  allowFail?: boolean;
  stdio?: "pipe" | "inherit-stderr" | "inherit";
  env?: Values;
  cwd?: string;
};

export function run(
  cmd: string[],
  { allowFail = false, stdio = "pipe", env, cwd }: RunOptions = {},
): string {
  const result = spawnSync(cmd[0]!, cmd.slice(1), {
    encoding: "utf8",
    cwd,
    env: env ? { ...process.env, ...env } : process.env,
    stdio:
      stdio === "pipe" ? "pipe" : stdio === "inherit" ? "inherit" : ["ignore", "pipe", "inherit"],
  });
  if (result.status !== 0) {
    if (allowFail) return "";
    throw new Error(`\`${cmd.join(" ")}\` failed\n${result.stderr ?? ""}${result.stdout ?? ""}`);
  }
  return (result.stdout ?? "").trim();
}

export async function sha256File(path: string): Promise<string> {
  const hasher = new Bun.CryptoHasher("sha256");
  for await (const chunk of Bun.file(path).stream()) hasher.update(chunk);
  return hasher.digest("hex");
}

/** Deterministic RFC 9562 UUIDv8 hashed from source keys so re-imports converge on one row id. */
export function hashedId(...parts: (string | number)[]): string {
  const hex = new Bun.CryptoHasher("sha256").update(JSON.stringify(parts)).digest("hex");
  const variant = ((Number.parseInt(hex[16]!, 16) & 3) | 8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

/**
 * The project's values as env-manager resolves them: the local ones with `.env.override` on top, or a stored
 * environment's when `env` names one. A name in `only` that has no value fails, naming it. Nothing here parses a
 * values file: env-manager does the reading and hands over JSON.
 */
export function envValues(env?: string, only?: readonly string[]): Values {
  const args = [
    "values",
    ...(env ? ["--env", env] : []),
    ...(only ? ["--only", only.join(",")] : []),
  ];
  const result = spawnSync("env-manager", args, {
    encoding: "utf8",
    cwd: join(import.meta.dir, ".."),
  });
  if (result.status !== 0)
    throw new Error(`env-manager ${args.join(" ")} failed: ${(result.stderr || String(result.error)).trim()}`);
  return JSON.parse(result.stdout) as Values;
}

export function agentCommand(name: "agent-t3-worktree" | "agent-simulator"): string {
  const path = join(process.env.HOME ?? "", "bin", name);
  if (!existsSync(path))
    throw new Error(`${path} is missing. Install it: bun ~/code/scripts/src/setup.ts`);
  return path;
}
