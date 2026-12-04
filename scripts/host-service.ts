#!/usr/bin/env bun
/**
 * Installs, inspects, or tears down the Velocipod Mac host LaunchAgent and Tailscale Serve HTTPS proxy.
 *
 *   bun scripts/host-service.ts setup [--port 6165] [--env prod|dev]
 *   bun scripts/host-service.ts status
 *   bun scripts/host-service.ts teardown
 */
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";

const LABEL = "lol.stf.velocipod-host";
const REPO = resolve(import.meta.dir, "..");
const PLIST_PATH = join(homedir(), "Library", "LaunchAgents", `${LABEL}.plist`);
const LOG_DIR = join(homedir(), "Library", "Logs", "velocipod-host");
const DEFAULT_PORT = 6165;

async function run(cmd: string[], opts: { allowFailure?: boolean } = {}): Promise<{ code: number; stdout: string; stderr: string }> {
  const proc = Bun.spawn(cmd, { stdout: "pipe", stderr: "pipe" });
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  if (code !== 0 && !opts.allowFailure) {
    throw new Error(`\`${cmd.join(" ")}\` failed (${code}): ${(stderr || stdout).trim()}`);
  }
  return { code, stdout, stderr };
}

function xmlEscape(text: string): string {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function buildPlist(opts: { envManagerPath: string; bunDir: string; envName: string; port: number }): string {
  const home = homedir();
  const pathEntries = [
    join(home, ".grok", "bin"),
    join(home, ".local", "bin"),
    join(home, ".bun", "bin"),
    opts.bunDir,
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
  ].filter((v, i, arr) => Boolean(v) && arr.indexOf(v) === i);

  const args = [
    opts.envManagerPath,
    "run",
    "--env",
    opts.envName,
    "--",
    "bun",
    "run",
    "host/src/index.ts",
  ];

  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>WorkingDirectory</key>
  <string>${xmlEscape(REPO)}</string>
  <key>ProgramArguments</key>
  <array>
${args.map((a) => `    <string>${xmlEscape(a)}</string>`).join("\n")}
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${xmlEscape(pathEntries.join(":"))}</string>
    <key>HOME</key>
    <string>${xmlEscape(home)}</string>
    <key>HOST_PORT</key>
    <string>${opts.port}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>15</integer>
  <key>StandardOutPath</key>
  <string>${xmlEscape(join(LOG_DIR, "stdout.log"))}</string>
  <key>StandardErrorPath</key>
  <string>${xmlEscape(join(LOG_DIR, "stderr.log"))}</string>
</dict>
</plist>
`;
}

async function setup(port: number, envName: string) {
  const envManagerPath = Bun.which("env-manager");
  const bunPath = Bun.which("bun");
  if (!envManagerPath) throw new Error("env-manager not found on PATH");
  if (!bunPath) throw new Error("bun not found on PATH");

  mkdirSync(join(homedir(), "Library", "LaunchAgents"), { recursive: true });
  mkdirSync(LOG_DIR, { recursive: true });

  // Configure tailnet-only HTTPS reverse proxy via Tailscale Serve.
  if (Bun.which("tailscale")) {
    await run(["tailscale", "serve", "--bg", `--https=${port}`, `http://127.0.0.1:${port}`]);
    console.log(`Configured Tailscale Serve HTTPS :${port} → http://127.0.0.1:${port}`);
  } else {
    console.warn("tailscale CLI not found; skipping Tailscale Serve configuration.");
  }

  const uid = process.getuid?.() ?? Number((await run(["id", "-u"])).stdout.trim());
  await run(["launchctl", "bootout", `gui/${uid}/${LABEL}`], { allowFailure: true });
  for (let i = 0; i < 20; i++) {
    const check = await run(["launchctl", "print", `gui/${uid}/${LABEL}`], { allowFailure: true });
    if (check.code !== 0) break;
    await Bun.sleep(150);
  }

  const bunDir = resolve(bunPath, "..");
  writeFileSync(PLIST_PATH, buildPlist({ envManagerPath, bunDir, envName, port }));
  await run(["launchctl", "bootstrap", `gui/${uid}`, PLIST_PATH]);
  console.log(`Installed and started LaunchAgent ${LABEL} (${PLIST_PATH}, env=${envName})`);
  console.log(`Logs: ${LOG_DIR}/stdout.log and ${LOG_DIR}/stderr.log`);
}

async function status() {
  const uid = process.getuid?.() ?? Number((await run(["id", "-u"])).stdout.trim());
  const launch = await run(["launchctl", "print", `gui/${uid}/${LABEL}`], { allowFailure: true });
  console.log(`Plist: ${existsSync(PLIST_PATH) ? PLIST_PATH : "not installed"}`);
  if (launch.code === 0) {
    const state = launch.stdout.match(/state = (.+)/)?.[1] ?? "loaded";
    const pid = launch.stdout.match(/pid = (\d+)/)?.[1] ?? "none";
    console.log(`LaunchAgent: ${state} (pid ${pid})`);
  } else {
    console.log("LaunchAgent: not loaded");
  }
  if (Bun.which("tailscale")) {
    const serve = await run(["tailscale", "serve", "status"], { allowFailure: true });
    console.log("\nTailscale Serve:\n" + (serve.stdout.trim() || "(none)"));
  }
}

async function teardown(port: number) {
  const uid = process.getuid?.() ?? Number((await run(["id", "-u"])).stdout.trim());
  await run(["launchctl", "bootout", `gui/${uid}/${LABEL}`], { allowFailure: true });
  if (existsSync(PLIST_PATH)) rmSync(PLIST_PATH, { force: true });
  if (Bun.which("tailscale")) {
    await run(["tailscale", "serve", `--https=${port}`, "off"], { allowFailure: true });
  }
  console.log(`Removed LaunchAgent ${LABEL} and turned off Tailscale Serve :${port}.`);
}

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      port: { type: "string", default: String(DEFAULT_PORT) },
      env: { type: "string", default: "prod" },
    },
  });
  const port = Number(values.port);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid port: ${values.port}`);
  }
  const command = positionals[0] ?? "status";
  switch (command) {
    case "setup":
      await setup(port, values.env);
      break;
    case "status":
      await status();
      break;
    case "teardown":
      await teardown(port);
      break;
    default:
      throw new Error(`Usage: bun scripts/host-service.ts <setup|status|teardown> [--port ${DEFAULT_PORT}] [--env prod|dev]`);
  }
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : error);
  process.exit(1);
});
