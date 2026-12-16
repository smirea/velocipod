import { createWriteStream, existsSync, mkdirSync, renameSync, rmSync, statSync } from "node:fs";
import { dirname } from "node:path";
import type { TranscriptSegment, TranscriptWord } from "../../scripts/transcripts";
import type { CandidateAdSpan, SkipSegment } from "./types";

export type PcmWindow = {
  sampleRate: number;
  samples: Float32Array;
};

export type PcmWindowReader = (startSeconds: number, endSeconds: number) => Promise<PcmWindow | null>;

const FRAME_MS = 10;
const MIN_AD_SECONDS = 5.0;
const MERGE_GAP_SECONDS = 2.0;
// Whatever follows an ad this close to the end is almost always more post-roll (a PSA, a network promo), and
// the detector tends to miss the last one, so the break runs to the end of the file.
const POST_ROLL_TAIL_SECONDS = 30.0;
const SPEECH_TAIL_SECONDS = 0.12;
const SPEECH_LEAD_IN_SECONDS = 0.12;
const MIN_WORD_SPEECH_SECONDS = 0.12;
const SILENCE_RUN_FRAMES = 6; // 60 ms of quiet confirms true speech end/onset

/** Computes 10 ms RMS energy levels in dBFS for a mono PCM buffer. */
export function computeFrameDb(samples: Float32Array, sampleRate: number): number[] {
  const frameSize = Math.max(1, Math.round((sampleRate * FRAME_MS) / 1000));
  const frameCount = Math.floor(samples.length / frameSize);
  const out: number[] = [];
  for (let i = 0; i < frameCount; i++) {
    let sum = 0;
    const offset = i * frameSize;
    for (let j = 0; j < frameSize; j++) {
      const s = samples[offset + j]!;
      sum += s * s;
    }
    const rms = Math.sqrt(sum / frameSize);
    out.push(rms > 1e-6 ? 20 * Math.log10(rms) : -120);
  }
  return out;
}

function percentile(values: number[], p: number): number {
  if (!values.length) return -60;
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.floor(sorted.length * p)));
  return sorted[idx]!;
}

/**
 * Finds the quietest cut point after `prevWordStart` inside a PCM window starting at `windowStart`,
 * compensating for Parakeet TDT's pause-absorption quirk (where trailing silence and music bumpers
 * get folded into `prevWord.endTime`).
 */
export function findCleanStartCut(
  windowStart: number,
  prevWordStart: number,
  adWordStart: number,
  window: PcmWindow,
): number {
  const db = computeFrameDb(window.samples, window.sampleRate);
  if (db.length < 10) return Math.max(prevWordStart + MIN_WORD_SPEECH_SECONDS, adWordStart - 0.05);

  const frameSec = FRAME_MS / 1000;
  const noiseFloor = percentile(db, 0.15);
  const silenceThreshold = Math.min(-34, Math.max(-55, noiseFloor + 10));

  const searchFrom = Math.max(0, Math.floor((prevWordStart + MIN_WORD_SPEECH_SECONDS - windowStart) / frameSec));
  const searchTo = Math.min(db.length - 1, Math.floor((adWordStart - 0.03 - windowStart) / frameSec));
  if (searchTo <= searchFrom) return Math.max(0, adWordStart - 0.05);

  // Scan forward from `prevWordStart` for the first sustained silence run: that's where the last
  // content word actually ended (before any music stinger / ad swoosh that Parakeet absorbed).
  let quietRun = 0;
  for (let i = searchFrom; i <= searchTo; i++) {
    if (db[i]! <= silenceThreshold) {
      quietRun += 1;
      if (quietRun >= SILENCE_RUN_FRAMES) {
        const speechEndFrame = i - SILENCE_RUN_FRAMES + 1;
        const speechEndTime = windowStart + speechEndFrame * frameSec;
        return Math.min(adWordStart - 0.03, speechEndTime + SPEECH_TAIL_SECONDS);
      }
    } else {
      quietRun = 0;
    }
  }

  // No clear pause (continuous host-read segue): bias toward `adWordStart` so `prevWord` isn't clipped,
  // snapping to the quietest 10 ms dip in the transition window.
  let bestIdx = searchTo;
  let bestDb = db[searchTo]!;
  for (let i = searchFrom; i <= searchTo; i++) {
    if (db[i]! < bestDb) {
      bestDb = db[i]!;
      bestIdx = i;
    }
  }
  return windowStart + bestIdx * frameSec;
}

/**
 * Finds the quietest cut point right before `nextWordStart`, swallowing any trailing ad music bumper
 * while leaving a natural ~120 ms breath before the host resumes speaking.
 */
export function findCleanEndCut(
  windowStart: number,
  adWordEndStart: number,
  nextWordStart: number,
  window: PcmWindow,
): number {
  const db = computeFrameDb(window.samples, window.sampleRate);
  if (db.length < 10) return Math.max(adWordEndStart, nextWordStart - SPEECH_LEAD_IN_SECONDS);

  const frameSec = FRAME_MS / 1000;
  const noiseFloor = percentile(db, 0.15);
  const silenceThreshold = Math.min(-34, Math.max(-55, noiseFloor + 10));

  const searchFrom = Math.max(0, Math.floor((adWordEndStart + MIN_WORD_SPEECH_SECONDS - windowStart) / frameSec));
  const nextWordFrame = Math.min(db.length - 1, Math.floor((nextWordStart + 0.08 - windowStart) / frameSec));
  if (nextWordFrame <= searchFrom) return Math.max(0, nextWordStart - SPEECH_LEAD_IN_SECONDS);

  // Walk backward from just inside `nextWord` until we hit sustained silence right before `nextWord` begins.
  const latestSafeCut = Math.max(adWordEndStart + MIN_WORD_SPEECH_SECONDS, nextWordStart - 0.04);
  let seenSpeech = false;
  let quietRun = 0;
  for (let i = nextWordFrame; i >= searchFrom; i--) {
    if (db[i]! > silenceThreshold) {
      seenSpeech = true;
      quietRun = 0;
    } else if (seenSpeech) {
      quietRun += 1;
      if (quietRun >= SILENCE_RUN_FRAMES) {
        const speechOnsetFrame = i + SILENCE_RUN_FRAMES;
        const speechOnsetTime = windowStart + speechOnsetFrame * frameSec;
        return Math.min(latestSafeCut, Math.max(adWordEndStart + MIN_WORD_SPEECH_SECONDS, speechOnsetTime - SPEECH_LEAD_IN_SECONDS));
      }
    }
  }

  // Continuous segue without pause: snap to the lowest-energy dip strictly before `nextWordStart`.
  const dipTo = Math.min(db.length - 1, Math.max(searchFrom, Math.floor((latestSafeCut - windowStart) / frameSec)));
  const dipFrom = Math.max(searchFrom, dipTo - Math.round(0.4 / frameSec));
  let bestIdx = dipTo;
  let bestDb = db[dipTo]!;
  for (let i = dipFrom; i <= dipTo; i++) {
    if (db[i]! < bestDb) {
      bestDb = db[i]!;
      bestIdx = i;
    }
  }
  return Math.min(latestSafeCut, Math.max(0, windowStart + bestIdx * frameSec));
}

function findLastWordBefore(words: TranscriptWord[], boundaryStart: number): TranscriptWord | undefined {
  let prev: TranscriptWord | undefined;
  for (const w of words) {
    if (w.startTime >= boundaryStart - 0.02) break;
    prev = w;
  }
  return prev;
}

function findFirstWordAt(words: TranscriptWord[], boundaryStart: number): TranscriptWord | undefined {
  return words.find((w) => w.startTime >= boundaryStart - 0.02);
}

/**
 * Refines LLM-identified sentence spans into broadcast-grade acoustic `SkipSegment`s using PCM energy
 * analysis around each boundary window, then merges adjacent/overlapping ad breaks.
 */
export async function refineSkipSegments(
  candidates: CandidateAdSpan[],
  sentences: TranscriptSegment[],
  words: TranscriptWord[],
  durationSeconds: number,
  readWindow: PcmWindowReader,
  boundaryPolicy: "harness" | "protectSpeech" = "harness",
): Promise<SkipSegment[]> {
  if (!candidates.length || !sentences.length) return [];

  const refined: SkipSegment[] = [];
  for (const candidate of candidates) {
    const startIdx = Math.max(0, Math.min(sentences.length - 1, Math.floor(candidate.startIndex)));
    const endIdx = Math.max(startIdx, Math.min(sentences.length - 1, Math.floor(candidate.endIndex)));
    const startSentence = sentences[startIdx]!;
    const endSentence = sentences[endIdx]!;

    let startSeconds: number;
    if (startIdx === 0 && startSentence[0] <= 5.0) {
      startSeconds = 0;
    } else if (startIdx === 0) {
      startSeconds = 0;
    } else {
      const prevSentence = sentences[startIdx - 1]!;
      const prevWord = findLastWordBefore(words, startSentence[0]);
      const adFirstWord = findFirstWordAt(words, startSentence[0]);
      const prevStart = prevWord?.startTime ?? prevSentence[0];
      const adStart = adFirstWord?.startTime ?? startSentence[0];
      const winStart = Math.max(0, prevStart - 0.25);
      const winEnd = Math.min(durationSeconds, Math.max(adStart + 0.4, winStart + 1.0));
      const pcm = winEnd - winStart <= 20 ? await readWindow(winStart, winEnd) : null;
      startSeconds = pcm ? findCleanStartCut(winStart, prevStart, adStart, pcm) : Math.max(0, adStart - 0.05);
    }

    let endSeconds: number;
    if (endIdx >= sentences.length - 1) {
      endSeconds = Math.min(durationSeconds, endSentence[1]);
    } else {
      const nextSentence = sentences[endIdx + 1]!;
      const adLastWord = findLastWordBefore(words, nextSentence[0]);
      const nextWord = findFirstWordAt(words, nextSentence[0]);
      const adEndWordStart = adLastWord?.startTime ?? endSentence[0];
      const nextStart = nextWord?.startTime ?? nextSentence[0];
      const winStart = Math.max(0, adEndWordStart - 0.25);
      const winEnd = Math.min(durationSeconds, Math.max(nextStart + 0.4, winStart + 1.0));
      const pcm = winEnd - winStart <= 20 ? await readWindow(winStart, winEnd) : null;
      endSeconds = pcm ? findCleanEndCut(winStart, adEndWordStart, nextStart, pcm) : Math.max(startSeconds, nextStart - SPEECH_LEAD_IN_SECONDS);
    }

    startSeconds = Math.max(0, Math.min(durationSeconds, Math.round(startSeconds * 100) / 100));
    endSeconds = Math.max(startSeconds, Math.min(durationSeconds, Math.round(endSeconds * 100) / 100));
    if (boundaryPolicy === "protectSpeech") {
      const prev = sentences[startIdx - 1];
      const next = sentences[endIdx + 1];
      if (prev) startSeconds = Math.max(startSeconds, Math.min(prev[1], startSentence[0]));
      if (next) {
        endSeconds = Math.min(durationSeconds, next[0] - SPEECH_LEAD_IN_SECONDS, endSentence[1] + 1.5, Math.max(endSeconds, endSentence[1]));
      }
    }
    if (endSeconds - startSeconds < MIN_AD_SECONDS) continue;
    if (durationSeconds - endSeconds <= POST_ROLL_TAIL_SECONDS && (boundaryPolicy === "harness" || endIdx === sentences.length - 1)) {
      endSeconds = durationSeconds;
    }

    refined.push({
      startSeconds,
      endSeconds,
      kind: candidate.kind,
      confidence: candidate.confidence ?? null,
      label: candidate.label?.trim() || null,
      enabled: true,
    });
  }

  refined.sort((a, b) => a.startSeconds - b.startSeconds);
  // Gemini already groups contiguous rows. Even a short gap can be a return to the show.
  if (boundaryPolicy === "protectSpeech") return refined;
  const merged: SkipSegment[] = [];
  for (const seg of refined) {
    const prev = merged.at(-1);
    if (prev && seg.startSeconds <= prev.endSeconds + MERGE_GAP_SECONDS) {
      prev.endSeconds = Math.max(prev.endSeconds, seg.endSeconds);
      if (seg.label && prev.label && !prev.label.includes(seg.label)) {
        prev.label = `${prev.label}, ${seg.label}`;
      } else if (seg.label && !prev.label) {
        prev.label = seg.label;
      }
      if (seg.confidence !== null && seg.confidence !== undefined) {
        prev.confidence = prev.confidence !== null && prev.confidence !== undefined
          ? Math.min(prev.confidence, seg.confidence)
          : seg.confidence;
      }
    } else {
      merged.push({ ...seg });
    }
  }
  return merged;
}

export async function downloadAudioToFile(
  url: string,
  tempPath: string,
  destinationPath: string,
): Promise<{ sizeBytes: number; sha256: string }> {
  mkdirSync(dirname(tempPath), { recursive: true });
  mkdirSync(dirname(destinationPath), { recursive: true });
  rmSync(tempPath, { force: true });

  const response = await fetch(url, {
    redirect: "follow",
    headers: { "User-Agent": "VelocipodHost/1.0" },
  });
  if (!response.ok || !response.body) {
    throw new Error(`HTTP ${response.status} fetching ${url}`);
  }
  const contentType = response.headers.get("content-type")?.toLowerCase() ?? "";
  if (contentType.startsWith("text/html")) {
    throw new Error(`Unexpected text/html response from ${url}`);
  }

  const hasher = new Bun.CryptoHasher("sha256");
  const writer = createWriteStream(tempPath);
  const reader = response.body.getReader();
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      hasher.update(value);
      if (!writer.write(value)) {
        await new Promise<void>((resolveWrite, rejectWrite) => {
          const onDrain = () => {
            writer.off("error", onError);
            resolveWrite();
          };
          const onError = (err: Error) => {
            writer.off("drain", onDrain);
            rejectWrite(err);
          };
          writer.once("drain", onDrain);
          writer.once("error", onError);
        });
      }
    }
    await new Promise<void>((resolveEnd, rejectEnd) => {
      writer.end((err?: Error | null) => (err ? rejectEnd(err) : resolveEnd()));
    });
  } catch (error) {
    writer.destroy();
    rmSync(tempPath, { force: true });
    throw error;
  }

  const sizeBytes = statSync(tempPath).size;
  if (sizeBytes <= 0) {
    rmSync(tempPath, { force: true });
    throw new Error(`Downloaded 0 bytes from ${url}`);
  }
  if (existsSync(destinationPath)) rmSync(destinationPath, { force: true });
  renameSync(tempPath, destinationPath);
  return { sizeBytes, sha256: hasher.digest("hex") };
}

export async function probeAudioMetrics(audioPath: string): Promise<{ durationSeconds: number; integratedLufs: number | null }> {
  let durationSeconds = 0;
  if (Bun.which("ffprobe")) {
    const proc = Bun.spawn(
      ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", audioPath],
      { stdout: "pipe", stderr: "ignore" },
    );
    const out = (await new Response(proc.stdout).text()).trim();
    if ((await proc.exited) === 0) {
      const parsed = Number.parseFloat(out);
      if (Number.isFinite(parsed) && parsed > 0) durationSeconds = parsed;
    }
  }

  let integratedLufs: number | null = null;
  if (Bun.which("ffmpeg")) {
    const proc = Bun.spawn(
      ["ffmpeg", "-nostats", "-i", audioPath, "-filter_complex", "ebur128=peak=true", "-f", "null", "-"],
      { stdout: "ignore", stderr: "pipe" },
    );
    const err = await new Response(proc.stderr).text();
    if ((await proc.exited) === 0) {
      const matches = [...err.matchAll(/I:\s+(-?\d+(?:\.\d+)?)\s+LUFS/g)];
      const last = matches.at(-1)?.[1];
      if (last) {
        const parsed = Number.parseFloat(last);
        if (Number.isFinite(parsed)) integratedLufs = Math.round(parsed * 10) / 10;
      }
    }
  }

  return { durationSeconds, integratedLufs };
}

export async function decodePcmWindow(audioPath: string, startSeconds: number, endSeconds: number): Promise<PcmWindow | null> {
  const duration = endSeconds - startSeconds;
  if (duration <= 0 || !Bun.which("ffmpeg")) return null;
  const sampleRate = 16_000;
  const proc = Bun.spawn(
    [
      "ffmpeg",
      "-v",
      "error",
      "-ss",
      startSeconds.toFixed(3),
      "-t",
      duration.toFixed(3),
      "-i",
      audioPath,
      "-ac",
      "1",
      "-ar",
      String(sampleRate),
      "-f",
      "f32le",
      "pipe:1",
    ],
    { stdout: "pipe", stderr: "ignore" },
  );
  const buf = await new Response(proc.stdout).arrayBuffer();
  if ((await proc.exited) !== 0 || buf.byteLength < 4) return null;
  const count = Math.floor(buf.byteLength / 4);
  return { sampleRate, samples: new Float32Array(buf, 0, count) };
}
