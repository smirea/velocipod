#!/usr/bin/env bun
/**
 * Ingests audiobooks into Velocipod's media bucket and sync space.
 *
 *   bun scripts/audiobooks.ts import <dir> [--env local|prod] [--only <asin-or-title>] [--skip-lufs] [--dry-run]
 *   bun scripts/audiobooks.ts add <file.m4b|folder> [--env local|prod] [--skip-lufs] [--dry-run]
 *
 * `import` reads an Audible export (`<dir>/<folder>/metadata.json` + `<dir>/library.json`), `add` ingests one
 * book folder or a bare `.m4b` (metadata, chapters and cover come from ffprobe/ffmpeg when there is no
 * metadata.json). Media goes to immutable content-addressed keys, so re-running only uploads what changed.
 */
import { spawnSync } from "node:child_process";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, readSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, extname, join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { DEV_OWNER_TOKEN } from "../server/src/config";
import { localBucket } from "../server/src/local-bucket";
import { envValues, hashedId } from "./lib";

const REPO = resolve(import.meta.dir, "..");
const DATA_DIR = join(REPO, ".data");
const LUFS_CACHE = join(DATA_DIR, "lufs-cache.json");
const HASH_CACHE = join(DATA_DIR, "audiobook-hash-cache.json");
const R2_BUCKET = "velocipod-media";
const PART_SIZE = 32 * 1024 * 1024;
const FINISHED_PERCENT = 98;
const LUFS_SLICE_SECONDS = 60;
const LUFS_FULL_SCAN_MAX_SECONDS = 3600;

// MARK: - Audible export shapes

type AudibleBookmark = {
  id?: string;
  type?: string;
  positionSeconds: number;
  endPositionSeconds?: number | null;
  text?: string | null;
  createdAt?: string | null;
};

export type AudibleUserStats = {
  isFinished?: boolean;
  finishedAt?: string | null;
  percentComplete?: number | null;
  timeListenedSeconds?: number | null;
  lastPositionSeconds?: number | null;
  lastHeardAt?: string | null;
  isFavorite?: boolean;
  isArchived?: boolean;
  review?: { overallRating?: number | null } | null;
  bookmarks?: AudibleBookmark[];
};

type AudibleMetadata = {
  title: string;
  subtitle?: string;
  authors?: string[];
  narrators?: string[];
  series?: string[];
  genres?: string[];
  description?: string;
  publisher?: string;
  publishedYear?: string;
  asin?: string | null;
  isbn?: string | null;
  durationSeconds?: number;
  files?: { audio?: string; cover?: string | null; pdf?: string | null };
  audio?: { sampleRateHz?: number };
  chapters?: Chapter[];
  userStats?: AudibleUserStats;
};

type LibraryEntry = { folder: string; asin?: string; title: string; userStats?: AudibleUserStats };

// MARK: - Payload (matches `POST /api/admin/audiobooks` in server/src/space-api.ts)

export type Chapter = { id: number; title: string; startSeconds: number; endSeconds: number };

export type SeedState = {
  positionSeconds: number;
  isFinished: boolean;
  finishedAt: string | null;
  lastHeardAt: string | null;
  timeListenedSeconds: number;
  rating: number | null;
  isFavorite: boolean;
  isArchived: boolean;
};

export type SeedBookmark = {
  id: string;
  positionSeconds: number;
  endPositionSeconds: number | null;
  title: string;
  note: string;
  createdAt: string;
};

type AudiobookPayload = {
  id: string;
  title: string;
  subtitle: string;
  authors: string[];
  narrators: string[];
  series: string[];
  genres: string[];
  description: string;
  publisher: string;
  publishedYear: string;
  asin: string | null;
  isbn: string | null;
  durationSeconds: number;
  audioKey: string;
  audioSizeBytes: number;
  audioHash: string;
  sampleRateHz: number;
  integratedLufs: number | null;
  coverKey: string | null;
  pdfKey: string | null;
  chapters: Chapter[];
  seedState?: SeedState;
  seedBookmarks?: SeedBookmark[];
};

/** A book resolved from disk before hashing/uploading. */
export type BookSource = {
  label: string;
  meta: Omit<AudiobookPayload, "audioKey" | "audioSizeBytes" | "audioHash" | "integratedLufs" | "coverKey" | "pdfKey" | "seedState" | "seedBookmarks">;
  audioPath: string;
  coverPath: string | null;
  pdfPath: string | null;
  stats: AudibleUserStats | null;
};

// MARK: - Pure rules (covered by scripts/audiobooks.test.ts)

export function bookId(input: { asin?: string | null; title: string; authors?: string[] }): string {
  const asin = input.asin?.trim();
  if (asin) return asin;
  return hashedId("audiobook", input.title.trim().toLowerCase(), (input.authors ?? []).join(", ").toLowerCase());
}

export function contentKey(id: string, sha256: string, ext: string): string {
  if (!/^[0-9a-f]{64}$/.test(sha256)) throw new Error(`Not a sha256 hex digest: ${sha256}`);
  const clean = ext.replace(/^\./, "").toLowerCase();
  return `audiobooks/${id}/${sha256}.${clean === "jpeg" ? "jpg" : clean}`;
}

/**
 * Audible reports `lastPositionSeconds` near zero for many finished books (Atlas Shrugged: 99%, 3.8 s), so a
 * finished flag or >= 98% wins and resets the position; otherwise trust the last position, then the percentage.
 */
export function normalizeSeedState(stats: AudibleUserStats, durationSeconds: number): SeedState {
  const percent = stats.percentComplete ?? 0;
  const isFinished = Boolean(stats.isFinished) || percent >= FINISHED_PERCENT;
  const last = stats.lastPositionSeconds ?? 0;
  let position = 0;
  if (!isFinished) position = last > 0 ? last : (percent / 100) * durationSeconds;
  if (durationSeconds > 0) position = Math.min(position, durationSeconds);
  const rating = stats.review?.overallRating;
  return {
    positionSeconds: Math.max(0, position),
    isFinished,
    finishedAt: isFinished ? (stats.finishedAt ?? stats.lastHeardAt ?? null) : null,
    lastHeardAt: stats.lastHeardAt ?? null,
    timeListenedSeconds: Math.max(0, stats.timeListenedSeconds ?? 0),
    rating: rating && Number.isInteger(rating) && rating >= 1 && rating <= 5 ? rating : null,
    isFavorite: Boolean(stats.isFavorite),
    isArchived: Boolean(stats.isArchived),
  };
}

export function audibleBookmarks(id: string, bookmarks: AudibleBookmark[], fallbackCreatedAt: string): SeedBookmark[] {
  return bookmarks
    .filter((bm) => Number.isFinite(bm.positionSeconds) && bm.positionSeconds >= 0)
    .map((bm, idx) => {
      const end = bm.endPositionSeconds;
      return {
        id: hashedId("audible-bm", id, idx, bm.positionSeconds),
        positionSeconds: bm.positionSeconds,
        endPositionSeconds: end != null && end >= bm.positionSeconds ? end : null,
        title: bm.type === "audible.clip" ? "Clip" : "",
        note: bm.text?.trim() ?? "",
        createdAt: bm.createdAt ?? fallbackCreatedAt,
      };
    });
}

export type Atom = { type: string; offset: number; size: number };

/** Walks top-level MP4 boxes from a header reader; only box headers are read, never payloads. */
export function topLevelAtoms(fileSize: number, readHeader: (offset: number) => Uint8Array): Atom[] {
  const atoms: Atom[] = [];
  let offset = 0;
  while (offset + 8 <= fileSize) {
    const header = readHeader(offset);
    if (header.length < 8) break;
    const view = new DataView(header.buffer, header.byteOffset, header.byteLength);
    let size = view.getUint32(0);
    const type = String.fromCharCode(header[4]!, header[5]!, header[6]!, header[7]!);
    if (size === 1) {
      if (header.length < 16) break;
      size = Number(view.getBigUint64(8));
    } else if (size === 0) {
      size = fileSize - offset;
    }
    if (size < 8) break;
    atoms.push({ type, offset, size });
    offset += size;
  }
  return atoms;
}

/** Streaming playback needs `moov` before `mdat`; a missing `moov` is a broken file, not a remux case. */
export function needsFaststart(atoms: Atom[]): boolean {
  const moov = atoms.findIndex((a) => a.type === "moov");
  const mdat = atoms.findIndex((a) => a.type === "mdat");
  if (moov < 0) throw new Error("MP4 has no top-level moov atom");
  return mdat >= 0 && moov > mdat;
}

/** Long books measure three 60 s slices (15/50/85%) so a 116-book import stays minutes, not hours. */
export function lufsSlices(durationSeconds: number): { start: number; length: number }[] | null {
  if (durationSeconds <= LUFS_FULL_SCAN_MAX_SECONDS) return null;
  return [0.15, 0.5, 0.85].map((f) => ({ start: Math.floor(durationSeconds * f), length: LUFS_SLICE_SECONDS }));
}

/** Energy-average of per-slice integrated loudness (LUFS is logarithmic). */
export function combineLufs(values: number[]): number | null {
  const finite = values.filter((v) => Number.isFinite(v) && v > -70);
  if (!finite.length) return null;
  const mean = finite.reduce((sum, v) => sum + 10 ** (v / 10), 0) / finite.length;
  return Math.round(10 * Math.log10(mean) * 10) / 10;
}

// MARK: - File helpers

function readAtoms(path: string): Atom[] {
  const fd = openSync(path, "r");
  try {
    return topLevelAtoms(statSync(path).size, (offset) => {
      const buf = new Uint8Array(16);
      const read = readSync(fd, buf, 0, 16, offset);
      return buf.subarray(0, read);
    });
  } finally {
    closeSync(fd);
  }
}

async function sha256File(path: string): Promise<string> {
  const hasher = new Bun.CryptoHasher("sha256");
  for await (const chunk of Bun.file(path).stream()) hasher.update(chunk);
  return hasher.digest("hex");
}

function contentType(path: string): string {
  const ext = extname(path).toLowerCase();
  if (ext === ".m4b" || ext === ".m4a" || ext === ".mp4") return "audio/mp4";
  if (ext === ".mp3") return "audio/mpeg";
  if (ext === ".jpg" || ext === ".jpeg") return "image/jpeg";
  if (ext === ".png") return "image/png";
  if (ext === ".pdf") return "application/pdf";
  if (ext === ".json") return "application/json";
  return "application/octet-stream";
}

function audioExt(path: string): string {
  const ext = extname(path).toLowerCase().replace(".", "");
  return ext === "m4a" || ext === "mp4" ? "m4b" : ext;
}

function exec(cmd: string[]): { ok: boolean; stdout: string; stderr: string } {
  const result = spawnSync(cmd[0]!, cmd.slice(1), { encoding: "utf8", maxBuffer: 256 * 1024 * 1024 });
  return { ok: result.status === 0, stdout: result.stdout ?? "", stderr: result.stderr ?? "" };
}

function requireTool(name: string) {
  if (!Bun.which(name)) throw new Error(`${name} is required (brew install ffmpeg)`);
}

function loadJson<T>(path: string, fallback: T): T {
  if (!existsSync(path)) return fallback;
  return JSON.parse(readFileSync(path, "utf8")) as T;
}

async function saveJson(path: string, value: unknown) {
  mkdirSync(dirname(path), { recursive: true });
  await Bun.write(path, `${JSON.stringify(value, null, 2)}\n`);
}

function cleanChapters(chapters: Chapter[] | undefined, durationSeconds: number): Chapter[] {
  return (chapters ?? [])
    .filter((c) => Number.isFinite(c.startSeconds) && Number.isFinite(c.endSeconds))
    .map((c, idx) => ({
      id: idx,
      title: c.title?.trim() || `Chapter ${idx + 1}`,
      startSeconds: Math.max(0, c.startSeconds),
      endSeconds: Math.max(0, durationSeconds > 0 ? Math.min(c.endSeconds, durationSeconds) : c.endSeconds),
    }));
}

// MARK: - LUFS

function measureLufsRange(path: string, range?: { start: number; length: number }): number | null {
  const args = ["ffmpeg", "-hide_banner", "-nostats", "-vn"];
  if (range) args.push("-ss", String(range.start), "-t", String(range.length));
  args.push("-i", path, "-map", "0:a:0", "-af", "ebur128=framelog=quiet:dualmono=true", "-f", "null", "-");
  const { ok, stderr } = exec(args);
  if (!ok) throw new Error(`ffmpeg ebur128 failed for ${path}\n${stderr.slice(-2000)}`);
  const summary = stderr.slice(stderr.lastIndexOf("Summary:"));
  const match = /I:\s+(-?\d+(?:\.\d+)?) LUFS/.exec(summary);
  return match ? Number(match[1]) : null;
}

function measureLufs(path: string, durationSeconds: number): number | null {
  const slices = lufsSlices(durationSeconds);
  if (!slices) return combineLufs([measureLufsRange(path) ?? Number.NaN]);
  return combineLufs(slices.map((s) => measureLufsRange(path, s) ?? Number.NaN));
}

// MARK: - Storage targets

export type Target = {
  name: string;
  exists(key: string): Promise<boolean>;
  upload(key: string, path: string, sha256: string): Promise<void>;
  postAudiobooks(audiobooks: AudiobookPayload[]): Promise<unknown>;
  postTranscripts(transcripts: { id: string; transcriptKey: string }[]): Promise<unknown>;
};

async function postJson(url: string, token: string, body: unknown) {
  const response = await fetch(url, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`POST ${url} → ${response.status}: ${text.slice(0, 2000)}`);
  return JSON.parse(text) as unknown;
}

export function localTarget(): Target {
  const port = envValues(undefined, ["API_PORT"]).API_PORT!;
  const token = process.env.OWNER_TOKEN?.trim() || DEV_OWNER_TOKEN;
  const root = join(DATA_DIR, `${basename(REPO)}.sqlite.media`);
  const bucket = localBucket(root);
  const api = `http://127.0.0.1:${port}`;
  const postLocal = async (path: string, body: unknown) => {
    try {
      return await postJson(`${api}${path}`, token, body);
    } catch (error) {
      if (error instanceof TypeError || String(error).includes("Unable to connect")) {
        throw new Error(`Local server is not running at ${api}. Start it with: bun run start:server`);
      }
      throw error;
    }
  };
  return {
    name: `local (${api}, ${root})`,
    async exists(key) {
      return (await bucket.head(key)) !== null;
    },
    // localBucket.put buffers the whole body in memory; multi-GB books are copied straight into its
    // on-disk layout (`bytes/<key>` + `meta/<key>.json`) instead.
    async upload(key, path, sha256) {
      const bytesPath = join(root, "bytes", key);
      const metaPath = join(root, "meta", `${key}.json`);
      mkdirSync(dirname(bytesPath), { recursive: true });
      mkdirSync(dirname(metaPath), { recursive: true });
      await Bun.write(bytesPath, Bun.file(path));
      const meta = { etag: sha256, httpMetadata: { contentType: contentType(path) }, size: statSync(path).size };
      await Bun.write(metaPath, JSON.stringify(meta));
    },
    postAudiobooks: (audiobooks) => postLocal("/api/admin/audiobooks", { audiobooks }),
    postTranscripts: (transcripts) => postLocal("/api/admin/audiobooks/transcripts", { transcripts }),
  };
}

async function r2Credentials(accountId: string, apiToken: string) {
  const verify = async (url: string) => {
    const response = await fetch(url, { headers: { Authorization: `Bearer ${apiToken}` } });
    const body = (await response.json()) as { success: boolean; result?: { id?: string } };
    return response.ok && body.success && body.result?.id ? body.result.id : null;
  };
  const id =
    (await verify("https://api.cloudflare.com/client/v4/user/tokens/verify")) ??
    (await verify(`https://api.cloudflare.com/client/v4/accounts/${accountId}/tokens/verify`));
  if (!id) throw new Error("CLOUDFLARE_API_TOKEN failed Cloudflare token verification");
  return { accessKeyId: id, secretAccessKey: new Bun.CryptoHasher("sha256").update(apiToken).digest("hex") };
}

export async function prodTarget(): Promise<Target> {
  const values = envValues("prod", ["CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN", "PROD_API_URL", "PROD_OWNER_TOKEN"]);
  const accountId = values.CLOUDFLARE_ACCOUNT_ID!;
  const creds = await r2Credentials(accountId, values.CLOUDFLARE_API_TOKEN!);
  const s3 = new Bun.S3Client({
    ...creds,
    endpoint: `https://${accountId}.r2.cloudflarestorage.com`,
    bucket: R2_BUCKET,
    region: "auto",
  });
  const api = values.PROD_API_URL!.replace(/\/+$/, "");
  return {
    name: `prod (R2 ${R2_BUCKET}, ${api})`,
    exists: (key) => s3.file(key).exists(),
    async upload(key, path) {
      const writer = s3.file(key).writer({ partSize: PART_SIZE, queueSize: 4, retry: 3, type: contentType(path) });
      let pending = 0;
      for await (const chunk of Bun.file(path).stream()) {
        writer.write(chunk);
        pending += chunk.byteLength;
        if (pending >= PART_SIZE) {
          await writer.flush();
          pending = 0;
        }
      }
      await writer.end();
    },
    postAudiobooks: (audiobooks) => postJson(`${api}/api/admin/audiobooks`, values.PROD_OWNER_TOKEN!, { audiobooks }),
    postTranscripts: (transcripts) =>
      postJson(`${api}/api/admin/audiobooks/transcripts`, values.PROD_OWNER_TOKEN!, { transcripts }),
  };
}

// MARK: - Sources

function fromAudibleFolder(folder: string, library: Map<string, LibraryEntry>): BookSource {
  const meta = JSON.parse(readFileSync(join(folder, "metadata.json"), "utf8")) as AudibleMetadata;
  const audioName = meta.files?.audio ?? readdirSync(folder).find((f) => /\.(m4b|m4a|mp3)$/i.test(f));
  if (!audioName) throw new Error(`${folder}: no audio file`);
  const audioPath = join(folder, audioName);
  if (!existsSync(audioPath)) throw new Error(`${folder}: missing ${audioName}`);
  const coverPath = meta.files?.cover ? join(folder, meta.files.cover) : null;
  const pdfPath = meta.files?.pdf ? join(folder, meta.files.pdf) : null;
  const id = bookId({ asin: meta.asin, title: meta.title, authors: meta.authors });
  const durationSeconds = meta.durationSeconds ?? 0;
  const entry = library.get(basename(folder)) ?? (meta.asin ? library.get(meta.asin) : undefined);
  return {
    label: meta.title,
    meta: {
      id,
      title: meta.title,
      subtitle: meta.subtitle ?? "",
      authors: meta.authors ?? [],
      narrators: meta.narrators ?? [],
      series: meta.series ?? [],
      genres: meta.genres ?? [],
      description: meta.description ?? "",
      publisher: meta.publisher ?? "",
      publishedYear: meta.publishedYear ?? "",
      asin: meta.asin ?? null,
      isbn: meta.isbn ?? null,
      durationSeconds,
      sampleRateHz: meta.audio?.sampleRateHz ?? 44100,
      chapters: cleanChapters(meta.chapters, durationSeconds),
    },
    audioPath,
    coverPath: coverPath && existsSync(coverPath) ? coverPath : null,
    pdfPath: pdfPath && existsSync(pdfPath) ? pdfPath : null,
    stats: entry?.userStats ?? meta.userStats ?? null,
  };
}

type Probe = {
  format?: { duration?: string; tags?: Record<string, string> };
  streams?: { codec_type?: string; sample_rate?: string; disposition?: { attached_pic?: number } }[];
  chapters?: { start_time?: string; end_time?: string; tags?: { title?: string } }[];
};

function tag(tags: Record<string, string>, ...names: string[]): string {
  const lower = Object.fromEntries(Object.entries(tags).map(([k, v]) => [k.toLowerCase(), v]));
  for (const name of names) if (lower[name]?.trim()) return lower[name]!.trim();
  return "";
}

const splitPeople = (value: string) => value.split(/\s*(?:,|;|&| and )\s*/).filter(Boolean);

function fromProbe(audioPath: string, tempDir: string): BookSource {
  requireTool("ffprobe");
  const { ok, stdout, stderr } = exec(["ffprobe", "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", "-show_chapters", audioPath]);
  if (!ok) throw new Error(`ffprobe failed for ${audioPath}\n${stderr}`);
  const probe = JSON.parse(stdout) as Probe;
  const tags = probe.format?.tags ?? {};
  const durationSeconds = Number(probe.format?.duration ?? 0);
  const title = tag(tags, "title", "album") || basename(audioPath, extname(audioPath));
  const authors = splitPeople(tag(tags, "artist", "album_artist", "author"));
  const narrators = splitPeople(tag(tags, "composer", "narrator", "narratedby"));
  const audio = probe.streams?.find((s) => s.codec_type === "audio");
  const chapters = cleanChapters(
    (probe.chapters ?? []).map((c, idx) => ({
      id: idx,
      title: c.tags?.title ?? "",
      startSeconds: Number(c.start_time ?? 0),
      endSeconds: Number(c.end_time ?? 0),
    })),
    durationSeconds,
  );
  const folder = dirname(audioPath);
  const siblingCover = ["cover.jpg", "cover.jpeg", "cover.png"].map((f) => join(folder, f)).find(existsSync) ?? null;
  let coverPath = siblingCover;
  if (!coverPath && probe.streams?.some((s) => s.codec_type === "video")) {
    const out = join(tempDir, "cover.jpg");
    const extracted = exec(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", audioPath, "-an", "-map", "0:v:0", "-frames:v", "1", "-c:v", "mjpeg", "-q:v", "2", out]);
    if (extracted.ok && existsSync(out)) coverPath = out;
  }
  const pdf = readdirSync(folder).find((f) => f.toLowerCase().endsWith(".pdf"));
  const album = tag(tags, "album");
  return {
    label: title,
    meta: {
      id: bookId({ title, authors }),
      title,
      subtitle: album && album !== title && album.startsWith(`${title}:`) ? album.slice(title.length + 1).trim() : "",
      authors,
      narrators,
      series: tag(tags, "grouping", "series") ? [tag(tags, "grouping", "series")] : [],
      genres: tag(tags, "genre") && tag(tags, "genre") !== "Audiobook" ? [tag(tags, "genre")] : [],
      description: tag(tags, "description", "comment", "synopsis"),
      publisher: tag(tags, "publisher", "copyright"),
      publishedYear: /\d{4}/.exec(tag(tags, "date", "year"))?.[0] ?? "",
      asin: tag(tags, "asin") || null,
      isbn: tag(tags, "isbn") || null,
      durationSeconds,
      sampleRateHz: Number(audio?.sample_rate ?? 44100) || 44100,
      chapters,
    },
    audioPath,
    coverPath,
    pdfPath: pdf ? join(folder, pdf) : null,
    stats: null,
  };
}

// MARK: - Ingestion

type HashCacheEntry = { sourceSize: number; sourceMtimeMs: number; remuxed: boolean; sha256: string; size: number };
type Caches = { hashes: Record<string, HashCacheEntry>; lufs: Record<string, number | null> };

type Options = { dryRun: boolean; skipLufs: boolean };

export async function ingestFile(target: Target, id: string, path: string, opts: Pick<Options, "dryRun">) {
  const sha = await sha256File(path);
  const key = contentKey(id, sha, extname(path));
  const exists = await target.exists(key);
  if (!exists && !opts.dryRun) await target.upload(key, path, sha);
  return { key, uploaded: !exists };
}

async function ingest(target: Target, source: BookSource, caches: Caches, opts: Options): Promise<AudiobookPayload> {
  const { meta, audioPath } = source;
  const stat = statSync(audioPath);
  const ext = audioExt(audioPath);
  const isMp4 = ext === "m4b";
  const cached = caches.hashes[audioPath];
  const fresh = cached && cached.sourceSize === stat.size && cached.sourceMtimeMs === stat.mtimeMs ? cached : null;
  const log = (msg: string) => console.log(`  ${msg}`);

  let audio: { sha256: string; size: number; remuxed: boolean };
  let workDir: string | null = null;
  let finalPath = audioPath;
  try {
    if (fresh && (await target.exists(contentKey(meta.id, fresh.sha256, ext)))) {
      audio = fresh;
      log(`audio already uploaded (${fresh.sha256.slice(0, 12)}…)`);
    } else {
      const remux = isMp4 && needsFaststart(readAtoms(audioPath));
      if (remux && opts.dryRun) {
        log("audio has moov after mdat; would remux with -movflags +faststart");
      } else if (remux) {
        requireTool("ffmpeg");
        workDir = mkdtempSync(join(tmpdir(), "velocipod-remux-"));
        finalPath = join(workDir, `faststart.${ext}`);
        log("remuxing to faststart (moov after mdat)…");
        const result = exec(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", audioPath, "-map", "0:a", "-map", "0:v?", "-map_metadata", "0", "-map_chapters", "0", "-c", "copy", "-movflags", "+faststart", finalPath]);
        if (!result.ok) throw new Error(`ffmpeg faststart remux failed for ${audioPath}\n${result.stderr}`);
      }
      log(`hashing ${(statSync(finalPath).size / 1e9).toFixed(2)} GB…`);
      audio = { sha256: await sha256File(finalPath), size: statSync(finalPath).size, remuxed: remux };
      const key = contentKey(meta.id, audio.sha256, ext);
      if (await target.exists(key)) log(`audio exists at ${key}`);
      else if (opts.dryRun) log(`would upload audio → ${key}`);
      else {
        log(`uploading audio → ${key}`);
        await target.upload(key, finalPath, audio.sha256);
      }
      if (!opts.dryRun || !remux) {
        caches.hashes[audioPath] = { sourceSize: stat.size, sourceMtimeMs: stat.mtimeMs, ...audio };
      }
    }

    let integratedLufs: number | null = caches.lufs[audio.sha256] ?? null;
    if (integratedLufs === null && !opts.skipLufs && !(audio.sha256 in caches.lufs)) {
      requireTool("ffmpeg");
      log(`measuring LUFS (${lufsSlices(meta.durationSeconds) ? "3 × 60 s slices" : "full scan"})…`);
      integratedLufs = measureLufs(finalPath, meta.durationSeconds);
      caches.lufs[audio.sha256] = integratedLufs;
    }
    if (integratedLufs !== null) log(`integrated loudness ${integratedLufs} LUFS`);

    const cover = source.coverPath ? await ingestFile(target, meta.id, source.coverPath, opts) : null;
    const pdf = source.pdfPath ? await ingestFile(target, meta.id, source.pdfPath, opts) : null;
    for (const [kind, file] of [["cover", cover], ["pdf", pdf]] as const) {
      if (file) log(`${kind} ${file.uploaded ? (opts.dryRun ? "would upload" : "uploaded") : "exists"} → ${file.key}`);
    }

    const payload: AudiobookPayload = {
      ...meta,
      audioKey: contentKey(meta.id, audio.sha256, ext),
      audioSizeBytes: audio.size,
      audioHash: audio.sha256,
      integratedLufs,
      coverKey: cover?.key ?? null,
      pdfKey: pdf?.key ?? null,
    };
    if (source.stats) {
      payload.seedState = normalizeSeedState(source.stats, meta.durationSeconds);
      const bookmarks = audibleBookmarks(meta.id, source.stats.bookmarks ?? [], new Date().toISOString());
      if (bookmarks.length) payload.seedBookmarks = bookmarks;
    }
    return payload;
  } finally {
    if (workDir) rmSync(workDir, { recursive: true, force: true });
  }
}

function matchesOnly(source: { folder: string; asin?: string | null; title: string }, only: string | undefined) {
  if (!only) return true;
  const needle = only.toLowerCase();
  return (
    source.asin?.toLowerCase() === needle ||
    source.title.toLowerCase().includes(needle) ||
    source.folder.toLowerCase().includes(needle)
  );
}

function describe(payload: AudiobookPayload) {
  const state = payload.seedState;
  const progress = state
    ? state.isFinished
      ? "finished"
      : state.positionSeconds > 0
        ? `at ${(state.positionSeconds / 3600).toFixed(2)} h`
        : "unstarted"
    : "no seed state";
  return [
    `  id ${payload.id} · ${payload.authors.join(", ") || "unknown author"} · ${(payload.durationSeconds / 3600).toFixed(1)} h · ${payload.chapters.length} chapters · ${payload.sampleRateHz} Hz`,
    `  ${progress}${state?.rating ? ` · rated ${state.rating}★` : ""}${payload.seedBookmarks?.length ? ` · ${payload.seedBookmarks.length} bookmarks` : ""}`,
  ].join("\n");
}

async function run(sources: BookSource[], target: Target, opts: Options) {
  const caches: Caches = {
    hashes: loadJson(HASH_CACHE, {}),
    lufs: loadJson(LUFS_CACHE, {}),
  };
  let posted = 0;
  const failures: string[] = [];
  for (const [index, source] of sources.entries()) {
    console.log(`[${index + 1}/${sources.length}] ${source.label}`);
    try {
      const payload = await ingest(target, source, caches, opts);
      console.log(describe(payload));
      if (opts.dryRun) {
        console.log(`  dry run: would POST /api/admin/audiobooks (${JSON.stringify(payload).length} bytes)`);
      } else {
        const result = (await target.postAudiobooks([payload])) as { seededStates?: number; seededBookmarks?: number };
        posted += 1;
        console.log(`  upserted (seeded states ${result.seededStates ?? 0}, bookmarks ${result.seededBookmarks ?? 0})`);
      }
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      failures.push(`${source.label}: ${message}`);
      console.error(`  FAILED: ${message}`);
    }
    await saveJson(HASH_CACHE, caches.hashes);
    await saveJson(LUFS_CACHE, caches.lufs);
  }
  console.log(`\n${opts.dryRun ? "Dry run over" : `Upserted ${posted} of`} ${sources.length} book(s) on ${target.name}.`);
  if (failures.length) {
    console.error(`${failures.length} failed:\n${failures.map((f) => `  - ${f}`).join("\n")}`);
    process.exit(1);
  }
}

export function importSources(dir: string, only: string | undefined): BookSource[] {
  const libraryPath = join(dir, "library.json");
  const library = new Map<string, LibraryEntry>();
  if (existsSync(libraryPath)) {
    const parsed = JSON.parse(readFileSync(libraryPath, "utf8")) as { books?: LibraryEntry[] };
    for (const entry of parsed.books ?? []) {
      library.set(entry.folder, entry);
      if (entry.asin) library.set(entry.asin, entry);
    }
  }
  const folders = readdirSync(dir)
    .map((name) => join(dir, name))
    .filter((path) => statSync(path).isDirectory() && existsSync(join(path, "metadata.json")))
    .sort();
  const sources: BookSource[] = [];
  for (const folder of folders) {
    const entry = library.get(basename(folder));
    if (only) {
      const peek = entry ?? (JSON.parse(readFileSync(join(folder, "metadata.json"), "utf8")) as AudibleMetadata);
      if (!matchesOnly({ folder: basename(folder), asin: peek.asin, title: peek.title }, only)) continue;
    }
    sources.push(fromAudibleFolder(folder, library));
  }
  if (!sources.length) throw new Error(only ? `No book in ${dir} matches --only ${only}` : `No book folders with metadata.json in ${dir}`);
  return sources;
}

export function addSource(path: string, tempDir: string): BookSource {
  const stat = statSync(path);
  if (stat.isDirectory()) {
    if (existsSync(join(path, "metadata.json"))) return fromAudibleFolder(path, new Map());
    const audio = readdirSync(path).find((f) => /\.(m4b|m4a|mp3)$/i.test(f));
    if (!audio) throw new Error(`${path}: no .m4b/.m4a/.mp3 file`);
    return fromProbe(join(path, audio), tempDir);
  }
  const metadata = join(dirname(path), "metadata.json");
  if (existsSync(metadata)) {
    const meta = JSON.parse(readFileSync(metadata, "utf8")) as AudibleMetadata;
    if (meta.files?.audio === basename(path)) return fromAudibleFolder(dirname(path), new Map());
  }
  return fromProbe(path, tempDir);
}

const USAGE = `Usage:
  bun scripts/audiobooks.ts import <dir> [--env local|prod] [--only <asin-or-title>] [--skip-lufs] [--dry-run]
  bun scripts/audiobooks.ts add <file.m4b|folder> [--env local|prod] [--skip-lufs] [--dry-run]`;

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      env: { type: "string", default: "local" },
      only: { type: "string" },
      "skip-lufs": { type: "boolean", default: false },
      "dry-run": { type: "boolean", default: false },
      help: { type: "boolean", short: "h" },
    },
  });
  const [command, rawPath] = positionals;
  if (values.help || !command || !rawPath || !["import", "add"].includes(command)) {
    console.log(USAGE);
    process.exit(values.help ? 0 : 1);
  }
  if (values.env !== "local" && values.env !== "prod") throw new Error(`--env must be local or prod, not ${values.env}`);
  const path = resolve(rawPath.replace(/^~(?=$|\/)/, process.env.HOME ?? "~"));
  if (!existsSync(path)) throw new Error(`${path} does not exist`);
  const opts: Options = { dryRun: values["dry-run"], skipLufs: values["skip-lufs"] };
  if (!opts.skipLufs) requireTool("ffmpeg");

  const tempDir = mkdtempSync(join(tmpdir(), "velocipod-add-"));
  try {
    const sources = command === "import" ? importSources(path, values.only) : [addSource(path, tempDir)];
    const target = values.env === "prod" ? await prodTarget() : localTarget();
    console.log(`${opts.dryRun ? "Dry run: " : ""}${sources.length} book(s) → ${target.name}\n`);
    await run(sources, target, opts);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

if (import.meta.main) {
  main().catch((error) => {
    console.error(error instanceof Error ? error.message : error);
    process.exit(1);
  });
}
