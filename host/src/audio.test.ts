import { describe, expect, test } from "bun:test";
import { findCleanEndCut, findCleanStartCut, refineSkipSegments, type PcmWindow } from "./audio";
import { decisionRows } from "./gemini";

const SAMPLE_RATE = 16_000;

/** Builds a synthetic mono PCM window with speech/bumper tone segments and silence elsewhere. */
function synthWindow(durationSec: number, activeSpans: Array<[number, number, number]>): PcmWindow {
  const samples = new Float32Array(Math.round(durationSec * SAMPLE_RATE));
  for (const [start, end, amp] of activeSpans) {
    const from = Math.max(0, Math.floor(start * SAMPLE_RATE));
    const to = Math.min(samples.length, Math.floor(end * SAMPLE_RATE));
    for (let i = from; i < to; i++) {
      samples[i] = Math.sin((2 * Math.PI * 440 * i) / SAMPLE_RATE) * amp;
    }
  }
  return { sampleRate: SAMPLE_RATE, samples };
}

describe("acoustic boundary refinement", () => {
  test("Gemini can keep a guest's last words when the sponsor starts in the same sentence", () => {
    const words = [
      { word: "Exactly.", startTime: 1, endTime: 1.5 },
      { word: "Today", startTime: 1.6, endTime: 2 },
      { word: "is", startTime: 2, endTime: 2.2 },
      { word: "sponsored", startTime: 2.2, endTime: 2.7 },
      { word: "by", startTime: 2.7, endTime: 3 },
      { word: "Acme.", startTime: 3, endTime: 3.5 },
    ];
    const rows = decisionRows([[1, 3.5, "Exactly. Today is sponsored by Acme.", 1]], words);
    expect(rows.map(([start, end, text]) => [start, end, text])).toEqual([
      [1, 1.5, "Exactly."],
      [1.6, 3.5, "Today is sponsored by Acme."],
    ]);
  });

  test("Gemini preserves brief speech between ads and the signoff after a late ad", async () => {
    const cuts = await refineSkipSegments(
      [{ startIndex: 0, endIndex: 0, kind: "ad" }, { startIndex: 2, endIndex: 2, kind: "ad" }],
      [[0, 12, "Sponsor.", 1], [12, 13, "We're back.", 1], [13, 25, "Promo.", 1], [25, 28, "See you next week!", 1]],
      [], 28, async () => null, "protectSpeech",
    );
    expect(cuts).toHaveLength(2);
    expect(cuts[0].endSeconds).toBeLessThan(12);
    expect(cuts[1].startSeconds).toBeGreaterThanOrEqual(13);
    expect(cuts[1].endSeconds).toBeLessThan(25);
  });

  test("snaps start cut to silence after content speech even when a music bumper follows", () => {
    // Window starts at t=9.0s:
    // - Last content word starts at 9.2s, speech ends at 9.6s
    // - Silence from 9.6s to 10.2s
    // - Ad music stinger from 10.2s to 11.4s
    // - Ad voice starts at 11.5s
    const win = synthWindow(3.0, [
      [0.2, 0.6, 0.25], // 9.2..9.6 content speech
      [1.2, 2.4, 0.2], // 10.2..11.4 music bumper
      [2.5, 2.9, 0.25], // 11.5..11.9 ad speech
    ]);
    const cut = findCleanStartCut(9.0, 9.2, 11.5, win);
    // Must land right after content speech (~9.72s) and well before the bumper (10.2s).
    expect(cut).toBeGreaterThanOrEqual(9.6);
    expect(cut).toBeLessThan(10.1);
  });

  test("snaps end cut to swallow trailing ad bumper and preserve a breath before host speech", () => {
    // Window starts at t=39.0s:
    // - Last ad word at 39.2..39.5
    // - Ad jingle bumper at 39.8..41.0
    // - Silence at 41.0..41.5
    // - Host resumes at 41.5..42.0
    const win = synthWindow(3.2, [
      [0.2, 0.5, 0.25], // 39.2..39.5 ad end
      [0.8, 2.0, 0.2], // 39.8..41.0 bumper
      [2.5, 3.0, 0.25], // 41.5..42.0 host resumes
    ]);
    const cut = findCleanEndCut(39.0, 39.2, 41.5, win);
    // Must land after the bumper (>41.0) and before host resumes (<41.5).
    expect(cut).toBeGreaterThan(41.0);
    expect(cut).toBeLessThan(41.5);

    // Even with a continuous music bed and no silence gap, end cut must never clip past nextWordStart.
    const continuous = synthWindow(3.2, [[0.0, 3.2, 0.25]]);
    const continuousCut = findCleanEndCut(39.0, 39.2, 41.5, continuous);
    expect(continuousCut).toBeLessThanOrEqual(41.46);
  });

  test("merges adjacent ad spans within two seconds and drops sub-five-second noise", async () => {
    const segments: Array<[number, number, string, 0 | 1]> = [
      [0, 10, "Intro content.", 1],
      [10, 20, "First sponsor.", 1],
      [21, 35, "Second sponsor.", 0],
      [40, 50, "Main show.", 1],
      [51, 53, "Tiny blip.", 0],
      [54, 70, "More show.", 0],
    ];
    const words = segments.map(([s, e, text]) => ({ word: text, startTime: s, endTime: e }));
    const refined = await refineSkipSegments(
      [
        { startIndex: 1, endIndex: 1, kind: "ad", label: "Sponsor A", confidence: 0.9 },
        { startIndex: 2, endIndex: 2, kind: "ad", label: "Sponsor B", confidence: 0.85 },
        { startIndex: 4, endIndex: 4, kind: "ad", label: "Noise", confidence: 0.5 },
      ],
      segments,
      words,
      70,
      async () => null,
    );
    expect(refined).toHaveLength(1);
    expect(refined[0]!.label).toBe("Sponsor A, Sponsor B");
    expect(refined[0]!.startSeconds).toBeLessThan(10.5);
    expect(refined[0]!.endSeconds).toBeGreaterThan(35);
  });

  test("an ad break ending within 30 seconds of the end of the file runs to the end", async () => {
    const segments: Array<[number, number, string, 0 | 1]> = [
      [0, 100, "Show content.", 1],
      [100, 110, "Goodbye everyone.", 0],
      [120, 140, "Welch's ad.", 1],
      [140, 155, "Feeding America PSA.", 0],
    ];
    const words = segments.map(([s, e, text]) => ({ word: text, startTime: s, endTime: e }));
    const [postRoll] = await refineSkipSegments(
      [{ startIndex: 2, endIndex: 2, kind: "ad", label: "Welch's", confidence: 0.9 }],
      segments,
      words,
      156,
      async () => null,
    );
    expect(postRoll!.endSeconds).toBe(156);
  });
});
