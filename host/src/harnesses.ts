import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { z } from "zod";
import type { TranscriptSegment } from "../../scripts/transcripts";
import type { CandidateAdSpan, HarnessInfo, HarnessModelInfo } from "./types";

const AD_DETECTION_JSON_SCHEMA = {
  type: "object",
  additionalProperties: false,
  properties: {
    segments: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        properties: {
          startIndex: { type: "integer", minimum: 0 },
          endIndex: { type: "integer", minimum: 0 },
          kind: { type: "string", enum: ["ad", "sponsor"] },
          label: { type: "string" },
          confidence: { type: "number", minimum: 0, maximum: 1 },
        },
        required: ["startIndex", "endIndex", "kind", "label", "confidence"],
      },
    },
  },
  required: ["segments"],
};

const adDetectionResultSchema = z.object({
  segments: z.array(
    z.object({
      startIndex: z.number().int().nonnegative(),
      endIndex: z.number().int().nonnegative(),
      kind: z.enum(["ad", "sponsor"]),
      label: z.string().nullable().optional(),
      confidence: z.number().min(0).max(1).nullable().optional(),
    }),
  ),
});

const GROK_EFFORTS = ["low", "medium", "high", "xhigh"];
const CLAUDE_EFFORTS = ["low", "medium", "high", "xhigh", "max"];
const MAX_CHUNK_CHARS = 110_000;
const CHUNK_OVERLAP_SENTENCES = 20;

async function runText(cmd: string[], opts: { stdin?: string; timeoutMs?: number } = {}): Promise<{ code: number; stdout: string; stderr: string }> {
  const proc = Bun.spawn(cmd, {
    stdin: opts.stdin !== undefined ? new Response(opts.stdin) : "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  let timer: ReturnType<typeof setTimeout> | undefined;
  if (opts.timeoutMs) {
    timer = setTimeout(() => {
      try {
        proc.kill();
      } catch {
        // Already exited.
      }
    }, opts.timeoutMs);
  }
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  if (timer) clearTimeout(timer);
  return { code, stdout, stderr };
}

export function parseGrokModels(output: string): { loggedIn: boolean; defaultModel: string | null; models: HarnessModelInfo[] } {
  const loggedIn = /logged in/i.test(output) && !/not logged in/i.test(output);
  const defaultMatch = output.match(/Default model:\s*(\S+)/i);
  const defaultModel = defaultMatch?.[1] ?? null;
  const models: HarnessModelInfo[] = [];
  for (const line of output.split(/\r?\n/)) {
    const match = line.match(/^\s*[*-]\s+(\S+)/);
    if (!match) continue;
    const id = match[1]!;
    models.push({
      id,
      label: id,
      reasoningEfforts: GROK_EFFORTS,
      defaultEffort: "medium",
    });
  }
  return { loggedIn, defaultModel: defaultModel ?? models[0]?.id ?? null, models };
}

export function parseAgyModels(output: string): HarnessModelInfo[] {
  const grouped = new Map<string, { label: string; efforts: string[] }>();
  const order: string[] = [];
  for (const line of output.split(/\r?\n/)) {
    const [rawId, rawLabel] = line.split("\t");
    if (!rawId || !rawLabel || rawId.includes(" ")) continue;
    const id = rawId.trim();
    const label = rawLabel.trim();
    const effortMatch = id.match(/^(.*)-(low|medium|high|xhigh|max)$/);
    if (effortMatch) {
      const baseId = effortMatch[1]!;
      const effort = effortMatch[2]!;
      const baseLabel = label.replace(/\s*\((Low|Medium|High|XHigh|Max)\)\s*$/i, "");
      if (!grouped.has(baseId)) {
        grouped.set(baseId, { label: baseLabel, efforts: [] });
        order.push(baseId);
      }
      const entry = grouped.get(baseId)!;
      if (!entry.efforts.includes(effort)) entry.efforts.push(effort);
    } else {
      if (!grouped.has(id)) {
        grouped.set(id, { label, efforts: ["default"] });
        order.push(id);
      }
    }
  }
  const effortRank = (e: string) => ["low", "medium", "high", "xhigh", "max", "default"].indexOf(e);
  return order.map((id) => {
    const entry = grouped.get(id)!;
    const efforts = [...entry.efforts].sort((a, b) => effortRank(a) - effortRank(b));
    return {
      id,
      label: entry.label,
      reasoningEfforts: efforts,
      defaultEffort: efforts.includes("medium") ? "medium" : efforts[0] ?? null,
    };
  });
}

export function parseCodexModelsCache(rawJson: string): HarnessModelInfo[] {
  const parsed = JSON.parse(rawJson) as {
    models?: Array<{
      slug?: string;
      display_name?: string;
      default_reasoning_level?: string;
      supported_reasoning_levels?: Array<{ effort?: string }>;
    }>;
  };
  const models: HarnessModelInfo[] = [];
  for (const item of parsed.models ?? []) {
    if (!item.slug) continue;
    const efforts = (item.supported_reasoning_levels ?? [])
      .map((l) => l.effort)
      .filter((e): e is string => Boolean(e));
    models.push({
      id: item.slug,
      label: item.display_name || item.slug,
      reasoningEfforts: efforts.length ? efforts : ["low", "medium", "high"],
      defaultEffort: item.default_reasoning_level ?? (efforts.includes("medium") ? "medium" : efforts[0] ?? null),
    });
  }
  return models.slice(0, 12);
}

export async function probeHarnesses(): Promise<HarnessInfo[]> {
  const [grok, claude, codex, agy, opencode] = await Promise.all([
    probeGrok(),
    probeClaude(),
    probeCodex(),
    probeAgy(),
    probeOpencode(),
  ]);
  return [grok, claude, codex, agy, opencode];
}

async function probeGrok(): Promise<HarnessInfo> {
  if (!Bun.which("grok")) {
    return { id: "grok", label: "Grok", available: false, detail: "grok CLI not installed", defaultModel: null, models: [] };
  }
  const { code, stdout, stderr } = await runText(["grok", "models"], { timeoutMs: 10_000 });
  if (code !== 0) {
    return { id: "grok", label: "Grok", available: false, detail: (stderr || stdout).trim() || `grok exited ${code}`, defaultModel: null, models: [] };
  }
  const parsed = parseGrokModels(stdout);
  if (!parsed.models.length) {
    return { id: "grok", label: "Grok", available: false, detail: "Sign in with `grok login`", defaultModel: null, models: [] };
  }
  return {
    id: "grok",
    label: "Grok",
    available: parsed.loggedIn,
    detail: parsed.loggedIn ? null : "Sign in with `grok login`",
    defaultModel: parsed.defaultModel,
    models: parsed.models,
  };
}

async function probeClaude(): Promise<HarnessInfo> {
  if (!Bun.which("claude")) {
    return { id: "claude", label: "Claude Code", available: false, detail: "claude CLI not installed", defaultModel: null, models: [] };
  }
  const { code, stdout, stderr } = await runText(["claude", "--version"], { timeoutMs: 5_000 });
  if (code !== 0) {
    return { id: "claude", label: "Claude Code", available: false, detail: (stderr || stdout).trim() || `claude exited ${code}`, defaultModel: null, models: [] };
  }
  const models: HarnessModelInfo[] = [
    { id: "sonnet", label: "Claude Sonnet (latest)", reasoningEfforts: CLAUDE_EFFORTS, defaultEffort: "medium" },
    { id: "opus", label: "Claude Opus (latest)", reasoningEfforts: CLAUDE_EFFORTS, defaultEffort: "medium" },
    { id: "haiku", label: "Claude Haiku (latest)", reasoningEfforts: ["low", "medium", "high"], defaultEffort: "medium" },
  ];
  return {
    id: "claude",
    label: "Claude Code",
    available: true,
    detail: stdout.trim() || null,
    defaultModel: "sonnet",
    models,
  };
}

async function probeCodex(): Promise<HarnessInfo> {
  if (!Bun.which("codex")) {
    return { id: "codex", label: "Codex", available: false, detail: "codex CLI not installed", defaultModel: null, models: [] };
  }
  const login = await runText(["codex", "login", "status"], { timeoutMs: 5_000 });
  const cachePath = join(homedir(), ".codex", "models_cache.json");
  let models: HarnessModelInfo[] = [];
  if (existsSync(cachePath)) {
    try {
      models = parseCodexModelsCache(readFileSync(cachePath, "utf8"));
    } catch {
      models = [];
    }
  }
  if (!models.length) {
    models = [{ id: "gpt-6.2-sol", label: "GPT-6.2-Sol", reasoningEfforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium" }];
  }
  const loggedIn = login.code === 0;
  return {
    id: "codex",
    label: "Codex",
    available: loggedIn,
    detail: loggedIn ? null : (login.stderr || login.stdout).trim() || "Sign in with `codex login`",
    defaultModel: models[0]?.id ?? null,
    models,
  };
}

async function probeAgy(): Promise<HarnessInfo> {
  if (!Bun.which("agy")) {
    return { id: "agy", label: "Antigravity", available: false, detail: "agy CLI not installed", defaultModel: null, models: [] };
  }
  const { code, stdout, stderr } = await runText(["agy", "models"], { timeoutMs: 10_000 });
  if (code !== 0) {
    return { id: "agy", label: "Antigravity", available: false, detail: (stderr || stdout).trim() || `agy exited ${code}`, defaultModel: null, models: [] };
  }
  const models = parseAgyModels(stdout);
  return {
    id: "agy",
    label: "Antigravity",
    available: models.length > 0,
    detail: models.length > 0 ? null : "No models returned by `agy models`",
    defaultModel: models[0]?.id ?? null,
    models,
  };
}

async function probeOpencode(): Promise<HarnessInfo> {
  if (!Bun.which("opencode")) {
    return { id: "opencode", label: "OpenCode", available: false, detail: "opencode CLI not installed", defaultModel: null, models: [] };
  }
  const { code, stdout, stderr } = await runText(["opencode", "models"], { timeoutMs: 10_000 });
  if (code !== 0) {
    return { id: "opencode", label: "OpenCode", available: false, detail: (stderr || stdout).trim() || `opencode exited ${code}`, defaultModel: null, models: [] };
  }
  const models: HarnessModelInfo[] = stdout
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.includes("/") && !line.includes(" "))
    .slice(0, 15)
    .map((id) => ({ id, label: id, reasoningEfforts: ["default"], defaultEffort: "default" }));
  return {
    id: "opencode",
    label: "OpenCode",
    available: models.length > 0,
    detail: models.length > 0 ? null : "No models returned by `opencode models`",
    defaultModel: models[0]?.id ?? null,
    models,
  };
}

function formatTime(sec: number): string {
  const total = Math.max(0, Math.floor(sec));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  return h > 0
    ? `${h}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`
    : `${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
}

export function formatNumberedTranscript(segments: TranscriptSegment[], startIdx: number, endIdx: number): string {
  const lines: string[] = [];
  for (let i = startIdx; i <= endIdx; i++) {
    const seg = segments[i];
    if (!seg) continue;
    lines.push(`[${i}] (${formatTime(seg[0])}-${formatTime(seg[1])}) ${seg[2]}`);
  }
  return lines.join("\n");
}

function buildAdPrompt(meta: { podcastTitle: string; podcastAuthor: string; episodeTitle: string; summary: string }, transcriptBlock: string): string {
  const cleanSummary = meta.summary.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim().slice(0, 600);
  return [
    "You are an expert podcast ad detector. Analyze the numbered podcast transcript below and identify EVERY paid advertisement, dynamically inserted ad, and sponsor read (pre-roll, mid-roll, or post-roll).",
    "",
    "Rules:",
    "- Mark ONLY advertisements, paid sponsor reads, podcast network cross-promotions for other shows, and inserted public-service or charity appeals (e.g. \"give at feedingamerica.org\") (`kind: \"ad\"` for dynamic/third-party ads, show promos, and PSAs, `kind: \"sponsor\"` for host-read sponsor spots).",
    "- Post-roll: once the episode has signed off, every ad, promo, or PSA that follows through the end of the transcript is one ad break. Mark it all, up to and including the last line.",
    "- Include the sponsor transition sentence ONLY when it clearly starts the ad break (e.g. \"This episode is brought to you by...\", \"Quick word from our sponsors...\") and the return cue ONLY if it belongs to the ad break (e.g. \"Use code X at checkout.\").",
    "- NEVER mark real episode discussion, interviews, guest company mentions relevant to the episode topic, or normal podcast intro/outro credits as ads.",
    "- Be conservative on boundaries: never cut into actual show content before or after an ad.",
    "- Return exact `startIndex` and `endIndex` (inclusive) matching the `[index]` numbers in the transcript. Return `{\"segments\": []}` if there are no ads.",
    `- Reply with ONLY a JSON object matching this JSON Schema, with no prose and no tool calls: ${JSON.stringify(AD_DETECTION_JSON_SCHEMA)}`,
    "",
    `Podcast: ${meta.podcastTitle}${meta.podcastAuthor ? ` by ${meta.podcastAuthor}` : ""}`,
    `Episode: ${meta.episodeTitle}`,
    cleanSummary ? `Episode summary: ${cleanSummary}` : "",
    "",
    "Transcript:",
    transcriptBlock,
  ]
    .filter(Boolean)
    .join("\n");
}

/** Extracts the structured `{ segments: [...] }` payload from any harness's JSON wrapper or raw output. */
export function parseAdDetectionOutput(raw: string): CandidateAdSpan[] {
  const tryParse = (input: unknown): CandidateAdSpan[] | null => {
    if (!input) return null;
    if (typeof input === "string") {
      const trimmed = input.trim();
      const fenced = trimmed.match(/```(?:json)?\s*([\s\S]*?)```/i)?.[1]?.trim() ?? trimmed;
      try {
        return tryParse(JSON.parse(fenced));
      } catch {
        const firstBrace = fenced.indexOf("{");
        const lastBrace = fenced.lastIndexOf("}");
        if (firstBrace >= 0 && lastBrace > firstBrace) {
          try {
            return tryParse(JSON.parse(fenced.slice(firstBrace, lastBrace + 1)));
          } catch {
            return null;
          }
        }
        return null;
      }
    }
    const direct = adDetectionResultSchema.safeParse(input);
    if (direct.success) return direct.data.segments;
    if (typeof input === "object" && input !== null) {
      const obj = input as Record<string, unknown>;
      for (const key of ["structured_output", "result", "output", "response", "text", "content", "message"]) {
        if (key in obj) {
          const inner = tryParse(obj[key]);
          if (inner) return inner;
        }
      }
      if (Array.isArray(obj.messages)) {
        for (let i = obj.messages.length - 1; i >= 0; i--) {
          const inner = tryParse(obj.messages[i]);
          if (inner) return inner;
        }
      }
    }
    return null;
  };

  const parsed = tryParse(raw);
  if (parsed) return parsed;
  // Also handle NDJSON lines (e.g. stream-json / opencode json format).
  const lines = raw.split(/\r?\n/).filter((l) => l.trim().startsWith("{"));
  for (let i = lines.length - 1; i >= 0; i--) {
    const inner = tryParse(lines[i]!);
    if (inner) return inner;
  }
  throw new Error(`Could not parse ad detection JSON from harness output: ${raw.slice(0, 300)}`);
}

async function runHarnessOnPrompt(opts: {
  harness: string;
  model: string;
  reasoningEffort: string;
  prompt: string;
  workDir: string;
  runId: string;
}): Promise<CandidateAdSpan[]> {
  mkdirSync(opts.workDir, { recursive: true });
  const schemaStr = JSON.stringify(AD_DETECTION_JSON_SCHEMA);
  const promptFile = join(opts.workDir, `${opts.runId}.prompt.txt`);
  const schemaFile = join(opts.workDir, `${opts.runId}.schema.json`);
  const outFile = join(opts.workDir, `${opts.runId}.out.json`);
  writeFileSync(promptFile, opts.prompt);
  writeFileSync(schemaFile, schemaStr);

  try {
    let res: { code: number; stdout: string; stderr: string };
    switch (opts.harness) {
      case "grok": {
        const args = [
          "grok",
          "--prompt-file",
          promptFile,
          "--model",
          opts.model,
          "--output-format",
          "json",
          "--no-memory",
          "--no-plan",
          "--no-subagents",
          "--disable-web-search",
          "--tools",
          "",
          "--max-turns",
          "4",
        ];
        if (opts.reasoningEffort && opts.reasoningEffort !== "default") {
          args.push("--reasoning-effort", opts.reasoningEffort);
        }
        res = await runText(args, { timeoutMs: 240_000 });
        break;
      }
      case "claude": {
        const args = [
          "claude",
          "--bare",
          "-p",
          "--model",
          opts.model,
          "--output-format",
          "json",
          "--json-schema",
          schemaStr,
          "--tools",
          "",
        ];
        if (opts.reasoningEffort && opts.reasoningEffort !== "default") {
          args.push("--effort", opts.reasoningEffort);
        }
        res = await runText(args, { stdin: opts.prompt, timeoutMs: 240_000 });
        break;
      }
      case "codex": {
        const args = [
          "codex",
          "exec",
          "-m",
          opts.model,
          "--output-schema",
          schemaFile,
          "-o",
          outFile,
          "--sandbox",
          "read-only",
          "--skip-git-repo-check",
        ];
        if (opts.reasoningEffort && opts.reasoningEffort !== "default") {
          args.push("-c", `model_reasoning_effort=${opts.reasoningEffort}`);
        }
        args.push("-");
        res = await runText(args, { stdin: opts.prompt, timeoutMs: 240_000 });
        if (res.code === 0 && existsSync(outFile)) {
          return parseAdDetectionOutput(readFileSync(outFile, "utf8"));
        }
        break;
      }
      case "agy": {
        const args = [
          "agy",
          "-p",
          "--model",
          opts.model,
          "--output-format",
          "json",
          "--json-schema",
          schemaStr,
          "--disable-slash-commands",
        ];
        if (opts.reasoningEffort && opts.reasoningEffort !== "default") {
          args.push("--effort", opts.reasoningEffort);
        }
        res = await runText(args, { stdin: opts.prompt, timeoutMs: 240_000 });
        break;
      }
      case "opencode": {
        const args = ["opencode", "run", "--model", opts.model, "--format", "json"];
        res = await runText(args, { stdin: opts.prompt, timeoutMs: 240_000 });
        break;
      }
      default:
        throw new Error(`Unsupported harness: ${opts.harness}`);
    }

    if (res.code !== 0) {
      throw new Error(`${opts.harness} exited ${res.code}: ${(res.stderr || res.stdout).trim().slice(0, 400)}`);
    }
    return parseAdDetectionOutput(res.stdout);
  } finally {
    rmSync(promptFile, { force: true });
    rmSync(schemaFile, { force: true });
    rmSync(outFile, { force: true });
  }
}

/** Splits long transcripts into overlapping chunks and runs the configured harness over each chunk. */
export async function detectAdsWithHarness(opts: {
  harness: string;
  model: string;
  reasoningEffort: string;
  segments: TranscriptSegment[];
  meta: { podcastTitle: string; podcastAuthor: string; episodeTitle: string; summary: string };
  workDir: string;
  episodeId: string;
}): Promise<CandidateAdSpan[]> {
  if (!opts.segments.length) return [];

  const chunks: Array<{ start: number; end: number }> = [];
  let cursor = 0;
  while (cursor < opts.segments.length) {
    let chars = 0;
    let end = cursor;
    while (end < opts.segments.length) {
      const len = opts.segments[end]![2].length + 28;
      if (end > cursor && chars + len > MAX_CHUNK_CHARS) break;
      chars += len;
      end += 1;
    }
    chunks.push({ start: cursor, end: end - 1 });
    if (end >= opts.segments.length) break;
    cursor = Math.max(cursor + 1, end - CHUNK_OVERLAP_SENTENCES);
  }

  const all: CandidateAdSpan[] = [];
  for (let i = 0; i < chunks.length; i++) {
    const chunk = chunks[i]!;
    const text = formatNumberedTranscript(opts.segments, chunk.start, chunk.end);
    const prompt = buildAdPrompt(opts.meta, text);
    const spans = await runHarnessOnPrompt({
      harness: opts.harness,
      model: opts.model,
      reasoningEffort: opts.reasoningEffort,
      prompt,
      workDir: opts.workDir,
      runId: `${opts.episodeId}-c${i}`,
    });
    for (const span of spans) {
      if (span.startIndex < chunk.start || span.startIndex > chunk.end || span.endIndex < span.startIndex) {
        console.warn(`[host] Dropped ad span outside chunk ${chunk.start}-${chunk.end}: ${JSON.stringify(span)}`);
        continue;
      }
      // Models answering "through the last line" often overshoot the final index by one.
      all.push({ ...span, endIndex: Math.min(span.endIndex, chunk.end) });
    }
  }
  return all;
}
