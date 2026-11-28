/**
 * Fails on Swift source patterns the design system replaces and on any framework import in `Core` beyond
 * the pure-Swift modules that `swift test` compiles on the Mac without a simulator.
 */
import { Glob } from "bun";
import { existsSync } from "node:fs";
import { join, relative, resolve } from "node:path";

const sources = join(import.meta.dir, "../Sources");

const rules = [
  {
    pattern: /\bbuttonStyle\(\s*(\.glassProminent|GlassProminentButtonStyle)\b/,
    allowedIn: ["App/DesignSystem/Buttons.swift"],
    fix: "use .prominentButton() or .primaryPill() from DesignSystem/Buttons.swift",
  },
  {
    pattern: /\.confirmationDialog\(/,
    allowedIn: [],
    fix: "on iOS 26+ confirmationDialog renders as a popover without a cancel button; use .alert with Button(role: .cancel)",
  },
];

const coreImports = new Set([
  "Foundation",
  "GRDB",
  "SyncEngine",
  "CryptoKit",
  "Synchronization",
  "os",
  "Observation",
  "Accelerate",
]);

async function collectFiles(args: string[]): Promise<{ app: string[]; core: string[] }> {
  if (args.length === 0) {
    const app: string[] = [];
    for await (const path of new Glob("App/**/*.swift").scan(sources)) app.push(path);
    const core: string[] = [];
    for await (const path of new Glob("Core/**/*.swift").scan(sources)) core.push(path);
    return { app, core };
  }

  const app: string[] = [];
  const core: string[] = [];
  for (const arg of args) {
    const absolute = resolve(process.cwd(), arg);
    if (!absolute.endsWith(".swift") || !existsSync(absolute)) continue;
    const rel = relative(sources, absolute).replaceAll("\\", "/");
    if (rel.startsWith("..")) continue;
    if (rel.startsWith("App/")) app.push(rel);
    else if (rel.startsWith("Core/")) core.push(rel);
  }
  return { app, core };
}

const { app: appFiles, core: coreFiles } = await collectFiles(process.argv.slice(2));
const problems: string[] = [];

for (const path of appFiles) {
  const lines = (await Bun.file(join(sources, path)).text()).split("\n");
  for (const rule of rules) {
    if (rule.allowedIn.includes(path)) continue;
    lines.forEach((line, index) => {
      if (rule.pattern.test(line))
        problems.push(`${relative(process.cwd(), join(sources, path))}:${index + 1}: ${rule.fix}`);
    });
  }
}

for (const path of coreFiles) {
  const lines = (await Bun.file(join(sources, path)).text()).split("\n");
  lines.forEach((line, index) => {
    const name =
      /^\s*(?:@\w+\s+)*import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)/.exec(
        line,
      )?.[1];
    if (name && !coreImports.has(name))
      problems.push(
        `${relative(process.cwd(), join(sources, path))}:${index + 1}: Core imports no ${name}; keep UI/device frameworks in Sources/App (allowed: ${[...coreImports].join(", ")})`,
      );
  });
}

if (problems.length) {
  console.error(problems.join("\n"));
  process.exit(1);
}
