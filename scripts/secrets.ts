/**
 * The one bridge from env-manager project `velocipod` to Cloudflare Worker secrets, GitHub Actions secrets,
 * Release iOS build settings (`app-ios/Config/Env.xcconfig`), and TestFlight uploads. Never prints secret values.
 *
 *   bun scripts/secrets.ts push                     push Worker secrets from env-manager prod
 *   bun scripts/secrets.ts deploy                   wrangler deploy with prod's Cloudflare credentials
 *   bun scripts/secrets.ts github                   sync deploy, TestFlight, and Release iOS secrets to GitHub Actions
 *   bun scripts/secrets.ts check                    detect drift between env-manager prod, Worker, and GitHub
 *   bun scripts/secrets.ts verify                   CI pre-deploy check: Worker has every required secret (no AWS)
 *   bun scripts/secrets.ts ios                      write prod PRODUCTION_API_URL & PRODUCTION_OWNER_TOKEN to app-ios/Config/Env.xcconfig
 *   bun scripts/secrets.ts testflight [--export-only]
 *                                                   run app-ios/scripts/archive with prod's App Store Connect key
 */
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { OPTIONAL_WORKER_SECRETS, REQUIRED_IN_PRODUCTION } from "../server/src/config";
import { readEnv, type Values } from "./lib";

const REPO = "smirea/velocipod";
const WORKER_SECRETS = REQUIRED_IN_PRODUCTION;
const CLOUDFLARE_SECRETS = ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID"] as const;
const IOS_SETTINGS = ["API_URL", "OWNER_TOKEN", "SENTRY_DSN_IOS"] as const;
/** Build-phase only: `app-ios/scripts/upload-dsyms` reads it; Info.plist never exposes it, so it stays off the phone. */
const IOS_BUILD_SECRETS = ["SENTRY_AUTH_TOKEN"] as const;
const TESTFLIGHT_SECRETS = ["ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_PRIVATE_KEY_B64"] as const;
const GITHUB_SECRETS = [
  ...CLOUDFLARE_SECRETS,
  ...TESTFLIGHT_SECRETS,
  ...IOS_SETTINGS,
  ...IOS_BUILD_SECRETS,
] as const;
const IOS_CONFIG_PATH = new URL("../app-ios/Config/Env.xcconfig", import.meta.url).pathname;

function requireValues(values: Values, names: readonly string[], env: string): Values {
  const missing = names.filter((name) => !values[name]);
  if (missing.length) throw new Error(`Not set in env-manager ${env}: ${missing.join(", ")}`);
  return Object.fromEntries(names.map((name) => [name, values[name]!]));
}

function run(
  command: string[],
  options: { stdin?: string; env?: Values; inherit?: boolean } = {},
): string {
  const result = spawnSync(command[0]!, command.slice(1), {
    input: options.stdin,
    encoding: "utf8",
    stdio: options.inherit ? "inherit" : ["pipe", "pipe", "inherit"],
    env: { ...process.env, ...options.env },
  });
  if (result.status !== 0) throw new Error(`${command.slice(0, 3).join(" ")} failed`);
  return result.stdout ?? "";
}

function workerSecretNames(cloudflare: Values): Set<string> {
  const output = run(["bunx", "wrangler", "secret", "list", "--format", "json"], {
    env: cloudflare,
  });
  const start = output.indexOf("[");
  if (start < 0) return new Set();
  return new Set((JSON.parse(output.slice(start)) as { name: string }[]).map((s) => s.name));
}

function push() {
  const values = readEnv("prod");
  const secrets: Values = { ...requireValues(values, WORKER_SECRETS, "prod") };
  for (const name of OPTIONAL_WORKER_SECRETS) {
    if (values[name]) secrets[name] = values[name]!;
  }
  run(["bunx", "wrangler", "secret", "bulk"], {
    stdin: JSON.stringify(secrets),
    env: requireValues(values, CLOUDFLARE_SECRETS, "prod"),
  });
  console.log(`Pushed to Worker: ${Object.keys(secrets).join(", ")}`);
}

function deploy() {
  run(["bunx", "wrangler", "deploy"], {
    env: requireValues(readEnv("prod"), CLOUDFLARE_SECRETS, "prod"),
    inherit: true,
  });
}

function github() {
  const secrets = requireValues(readEnv("prod"), GITHUB_SECRETS, "prod");
  for (const [name, value] of Object.entries(secrets)) {
    run(["gh", "secret", "set", name, "--repo", REPO], { stdin: value });
    console.log(`Set GitHub secret ${name}`);
  }
}

function check() {
  const values = readEnv("prod");
  const onWorker = workerSecretNames(requireValues(values, CLOUDFLARE_SECRETS, "prod"));
  const onGithub = new Set(
    (
      JSON.parse(run(["gh", "secret", "list", "--repo", REPO, "--json", "name"])) as {
        name: string;
      }[]
    ).map((s) => s.name),
  );
  const rows = [
    ...WORKER_SECRETS.map((name) => ({
      name,
      where: "Worker",
      ok: Boolean(values[name]) && onWorker.has(name),
    })),
    ...GITHUB_SECRETS.map((name) => ({
      name,
      where: "GitHub",
      ok: Boolean(values[name]) && onGithub.has(name),
    })),
  ];
  for (const row of rows) console.log(`${row.ok ? "ok   " : "DRIFT"} ${row.where} ${row.name}`);
  if (rows.some((row) => !row.ok)) process.exit(1);
}

function verify() {
  const missing = WORKER_SECRETS.filter((name) => !workerSecretNames({}).has(name));
  if (missing.length) {
    console.error(
      `The Worker lacks ${missing.join(", ")}. Set them in env-manager prod, then run bun run secrets:push.`,
    );
    process.exit(1);
  }
  console.log(`The Worker has every required secret: ${WORKER_SECRETS.join(", ")}`);
}

function ios() {
  // Bun loads the schema's development API_URL from `.env` into local processes, so only CI's environment counts.
  const source = process.env.GITHUB_ACTIONS ? (process.env as Values) : readEnv("prod");
  const label = process.env.GITHUB_ACTIONS ? "the workflow" : "prod";
  const settings = requireValues(source, IOS_SETTINGS, label);
  const buildSecrets = requireValues(source, IOS_BUILD_SECRETS, label);
  // `$()` keeps an xcconfig from reading `//` as the start of a comment.
  const lines = [
    ...Object.entries(settings).map(
      ([name, value]) => `PRODUCTION_${name} = ${value.replaceAll("//", "/$()/")}`,
    ),
    ...Object.entries(buildSecrets).map(
      ([name, value]) => `${name}[config=Release] = ${value.replaceAll("//", "/$()/")}`,
    ),
  ];
  writeFileSync(
    IOS_CONFIG_PATH,
    `// Generated by bun run env:ios from env-manager prod. Do not edit.\n${lines.join("\n")}\n`,
  );
  chmodSync(IOS_CONFIG_PATH, 0o600);
  console.log(
    `Wrote ${[...Object.keys(settings), ...Object.keys(buildSecrets)].join(", ")} from prod to app-ios/Config/Env.xcconfig`,
  );
}

function testflight() {
  const { ASC_PRIVATE_KEY_B64, ...key } = requireValues(readEnv("prod"), TESTFLIGHT_SECRETS, "prod");
  const directory = mkdtempSync(join(tmpdir(), "velocipod-asc-"));
  const path = join(directory, "AuthKey.p8");
  try {
    writeFileSync(path, Buffer.from(ASC_PRIVATE_KEY_B64!, "base64"), { mode: 0o600 });
    run([new URL("../app-ios/scripts/archive", import.meta.url).pathname, ...process.argv.slice(3)], {
      env: { ...key, ASC_KEY_PATH: path },
      inherit: true,
    });
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

const commands: Record<string, () => unknown> = {
  push,
  deploy,
  github,
  check,
  verify,
  ios,
  testflight,
};
const cmd = commands[process.argv[2] ?? ""];
if (!cmd) {
  console.error(`Usage: bun scripts/secrets.ts <${Object.keys(commands).join("|")}>`);
  process.exit(1);
}
await cmd();
