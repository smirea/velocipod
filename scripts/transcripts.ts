#!/usr/bin/env bun
/**
 * Transcribes audiobooks on this Mac with FluidAudio (Parakeet TDT "ultra" on the Neural Engine) and attaches
 * each transcript to its book, so the app's Transcript pane can show it.
 *
 *   bun scripts/transcripts.ts <dir|book-folder|file.m4b> [--env local|prod] [--only <asin-or-title>] [--jobs 2] [--force] [--dry-run]
 *
 * The first run builds the pinned FluidAudio CLI into `.data/fluidaudio/<tag>` and downloads its CoreML models.
 * Transcripts are cached in `.data/transcripts/`, so a re-run (or a second `--env`) only uploads.
 */
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { addSource, type BookSource, importSources, ingestFile, localTarget, prodTarget, type Target } from "./audiobooks";

const REPO = resolve(import.meta.dir, "..");
const FLUIDAUDIO_TAG = "v0.18.5";
const MODEL_VERSION = "ultra";
const ENGINE = `fluidaudio-${FLUIDAUDIO_TAG}/parakeet-${MODEL_VERSION}`;
const FLUIDAUDIO_DIR = join(REPO, ".data", "fluidaudio", FLUIDAUDIO_TAG);
const CLI = join(FLUIDAUDIO_DIR, ".build", "release", "fluidaudiocli");
const CACHE_DIR = join(REPO, ".data", "transcripts");

// MARK: - Transcript format (decoded by `Transcript` in app-ios/Sources/Core/Models/Transcript.swift)

export type TranscriptWord = { word: string; startTime: number; endTime: number };
/** `[startSeconds, endSeconds, text, startsParagraph]`, one per sentence. Arrays keep a 60-hour book near 8 MB. */
export type TranscriptSegment = [number, number, string, 0 | 1];
export type TranscriptFile = { version: 1; engine: string; segments: TranscriptSegment[] };

const SENTENCE_END = /[.!?…]["'”’)\]]*$/;
const ABBREVIATIONS = new Set(["mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "vs.", "mt.", "prof.", "gen.", "col.", "capt.", "lt.", "sgt.", "no."]);
const MAX_SENTENCE_SECONDS = 30;
/** Parakeet's word timings have no gaps: a pause is absorbed into the word before it, so a long final word marks a pause. */
const PAUSE_WORD_SECONDS = 1;
const PARAGRAPH_MIN_CHARS = 250;
const PARAGRAPH_MAX_CHARS = 700;

const round2 = (n: number) => Math.round(n * 100) / 100;

/**
 * Sentences end at terminal punctuation (not after a title abbreviation) or after 30 s without one. A paragraph
 * ends at a sentence followed by a pause once it holds 250 characters, and always by 700.
 */
export function segmentWords(words: TranscriptWord[]): TranscriptSegment[] {
  const segments: TranscriptSegment[] = [];
  let sentence: TranscriptWord[] = [];
  let paragraphChars = 0;
  let startsParagraph = true;

  const flush = () => {
    const first = sentence[0];
    const last = sentence.at(-1);
    if (!first || !last) return;
    const text = sentence.map((w) => w.word).join(" ");
    segments.push([round2(first.startTime), round2(last.endTime), text, startsParagraph ? 1 : 0]);
    paragraphChars += text.length;
    const paused = last.endTime - last.startTime >= PAUSE_WORD_SECONDS;
    startsParagraph = paragraphChars >= PARAGRAPH_MAX_CHARS || (paused && paragraphChars >= PARAGRAPH_MIN_CHARS);
    if (startsParagraph) paragraphChars = 0;
    sentence = [];
  };

  for (const raw of words) {
    const word = raw.word.trim();
    if (!word) continue;
    if (sentence[0] && raw.startTime - sentence[0].startTime >= MAX_SENTENCE_SECONDS) flush();
    sentence.push({ ...raw, word });
    if (SENTENCE_END.test(word) && !ABBREVIATIONS.has(word.toLowerCase())) flush();
  }
  flush();
  return segments;
}

// MARK: - FluidAudio

async function exec(cmd: string[], opts: { cwd?: string; log?: string } = {}) {
  const proc = Bun.spawn(cmd, {
    cwd: opts.cwd,
    stdout: opts.log ? Bun.file(opts.log) : "inherit",
    stderr: opts.log ? Bun.file(`${opts.log}.err`) : "inherit",
  });
  const code = await proc.exited;
  if (code !== 0) throw new Error(`\`${cmd.join(" ")}\` exited ${code}${opts.log ? ` (see ${opts.log}.err)` : ""}`);
}

export async function ensureCli() {
  if (existsSync(CLI)) return;
  if (!Bun.which("swift")) throw new Error("swift is required to build FluidAudio (install Xcode)");
  console.log(`Building FluidAudio ${FLUIDAUDIO_TAG} into ${FLUIDAUDIO_DIR} (one time, ~2 min)…`);
  if (!existsSync(FLUIDAUDIO_DIR)) {
    mkdirSync(join(FLUIDAUDIO_DIR, ".."), { recursive: true });
    await exec(["git", "clone", "-q", "--depth", "1", "--branch", FLUIDAUDIO_TAG, "https://github.com/FluidInference/FluidAudio.git", FLUIDAUDIO_DIR]);
  }
  await exec(["swift", "build", "-c", "release", "--product", "fluidaudiocli"], { cwd: FLUIDAUDIO_DIR });
  if (!existsSync(CLI)) throw new Error(`swift build finished without ${CLI}`);
}

/** Runs FluidAudio on any local audio file and returns both word-level timings and sentence segments. */
export async function transcribeAudioFile(
  audioPath: string,
  workDir: string,
  id: string,
): Promise<{ transcript: TranscriptFile; words: TranscriptWord[] }> {
  mkdirSync(workDir, { recursive: true });
  const raw = join(workDir, `${id}.words.json`);
  const log = join(workDir, `${id}.log`);
  rmSync(raw, { force: true });
  await exec([CLI, "transcribe", audioPath, "--model-version", MODEL_VERSION, "--output-json", raw], { log });
  if (!existsSync(raw)) throw new Error(`FluidAudio wrote no transcript (see ${log}.err)`);
  const { wordTimings } = JSON.parse(readFileSync(raw, "utf8")) as { wordTimings: TranscriptWord[] };
  for (const path of [raw, log, `${log}.err`]) rmSync(path, { force: true });
  if (!wordTimings.length) throw new Error("FluidAudio returned no words");
  return {
    transcript: { version: 1, engine: ENGINE, segments: segmentWords(wordTimings) },
    words: wordTimings,
  };
}

/** The CLI logs a failure and still exits 0, so a missing output file is the failure signal. */
async function transcribe(source: BookSource): Promise<TranscriptFile> {
  const { transcript } = await transcribeAudioFile(source.audioPath, CACHE_DIR, source.meta.id);
  return transcript;
}

// MARK: - Run

type Options = { force: boolean; dryRun: boolean };

async function processBook(source: BookSource, target: Target, opts: Options): Promise<string> {
  const cachePath = join(CACHE_DIR, `${source.meta.id}.${MODEL_VERSION}-${FLUIDAUDIO_TAG}.json`);
  let note = "cached";
  if (opts.force || !existsSync(cachePath)) {
    if (opts.dryRun) return `would transcribe ${(source.meta.durationSeconds / 3600).toFixed(1)} h`;
    const started = performance.now();
    const transcript = await transcribe(source);
    await Bun.write(cachePath, JSON.stringify(transcript));
    const seconds = (performance.now() - started) / 1000;
    note = `transcribed in ${seconds.toFixed(0)} s (${Math.round(source.meta.durationSeconds / seconds)}× realtime), ${transcript.segments.length} sentences`;
  }
  const file = await ingestFile(target, source.meta.id, cachePath, opts);
  if (opts.dryRun) return `${note}; would attach ${file.key}`;
  await target.postTranscripts([{ id: source.meta.id, transcriptKey: file.key }]);
  return `${note}; ${file.uploaded ? "uploaded" : "exists"} → ${file.key}`;
}

function sourcesFor(path: string, only: string | undefined, tempDir: string): BookSource[] {
  const isBook = !existsSync(join(path, "library.json")) && (existsSync(join(path, "metadata.json")) || /\.(m4b|m4a|mp3)$/i.test(path));
  return isBook ? [addSource(path, tempDir)] : importSources(path, only);
}

const USAGE = "Usage: bun scripts/transcripts.ts <dir|book-folder|file.m4b> [--env local|prod] [--only <asin-or-title>] [--jobs 2] [--force] [--dry-run]";

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      env: { type: "string", default: "local" },
      only: { type: "string" },
      jobs: { type: "string", default: "2" },
      force: { type: "boolean", default: false },
      "dry-run": { type: "boolean", default: false },
      help: { type: "boolean", short: "h" },
    },
  });
  const [rawPath] = positionals;
  if (values.help || !rawPath) {
    console.log(USAGE);
    process.exit(values.help ? 0 : 1);
  }
  if (values.env !== "local" && values.env !== "prod") throw new Error(`--env must be local or prod, not ${values.env}`);
  const jobs = Number(values.jobs);
  if (!Number.isInteger(jobs) || jobs < 1) throw new Error(`--jobs must be a positive integer, not ${values.jobs}`);
  const path = resolve(rawPath.replace(/^~(?=$|\/)/, process.env.HOME ?? "~"));
  if (!existsSync(path)) throw new Error(`${path} does not exist`);
  const opts: Options = { force: values.force, dryRun: values["dry-run"] };

  mkdirSync(CACHE_DIR, { recursive: true });
  const target = values.env === "prod" ? await prodTarget() : localTarget();
  const tempDir = mkdtempSync(join(tmpdir(), "velocipod-transcripts-"));
  let sources: BookSource[];
  try {
    sources = sourcesFor(path, values.only, tempDir);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
  if (!opts.dryRun) await ensureCli();
  const hours = sources.reduce((sum, s) => sum + s.meta.durationSeconds, 0) / 3600;
  console.log(`${opts.dryRun ? "Dry run: " : ""}${sources.length} book(s), ${hours.toFixed(0)} h → ${target.name}, ${jobs} at a time\n`);

  const failures: string[] = [];
  let next = 0;
  let done = 0;
  const worker = async () => {
    while (next < sources.length) {
      const source = sources[next++]!;
      try {
        const result = await processBook(source, target, opts);
        console.log(`[${++done}/${sources.length}] ${source.label}: ${result}`);
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        failures.push(`${source.label}: ${message}`);
        console.error(`[${++done}/${sources.length}] ${source.label}: FAILED ${message}`);
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(jobs, sources.length) }, worker));

  const verb = opts.dryRun ? "would have" : "have";
  console.log(`\n${sources.length - failures.length} of ${sources.length} book(s) ${verb} transcripts on ${target.name}.`);
  if (failures.length) {
    console.error(`${failures.length} failed:\n${failures.map((f) => `  - ${f}`).join("\n")}`);
    process.exit(1);
  }
}

if (import.meta.main) {
  main().catch((error) => {
    console.error(error instanceof Error ? error.message : error);
    process.exit(1);
  });
}

