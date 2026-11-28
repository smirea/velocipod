import { describe, expect, test } from "bun:test";
import { audibleBookmarks, bookId, contentKey, needsFaststart, normalizeSeedState, topLevelAtoms } from "./audiobooks";

const SHA = "ae89b7ef894ccedcd2538ef04bdc42cd67a85485fbf0e60a97fc052e0dea9bee";

function box(type: string, size: number, extended = false): Uint8Array {
  const header = new Uint8Array(16);
  const view = new DataView(header.buffer);
  if (extended) {
    view.setUint32(0, 1);
    view.setBigUint64(8, BigInt(size));
  } else {
    view.setUint32(0, size);
  }
  header.set([...type].map((c) => c.charCodeAt(0)), 4);
  return header;
}

function atomsOf(boxes: { type: string; size: number; extended?: boolean }[]) {
  const offsets = new Map<number, Uint8Array>();
  let offset = 0;
  for (const b of boxes) {
    offsets.set(offset, box(b.type, b.size, b.extended));
    offset += b.size;
  }
  return topLevelAtoms(offset, (at) => offsets.get(at) ?? new Uint8Array());
}

describe("Audible seed state", () => {
  test("a book Audible marks finished or >= 98% imports as finished at position 0, ignoring a bogus last position", () => {
    const atlas = normalizeSeedState(
      { isFinished: true, percentComplete: 99, lastPositionSeconds: 3.795, finishedAt: "2023-10-10T02:44:36.791Z" },
      226601.551,
    );
    expect(atlas).toMatchObject({ isFinished: true, positionSeconds: 0, finishedAt: "2023-10-10T02:44:36.791Z" });

    const unflagged = normalizeSeedState({ isFinished: false, percentComplete: 98, lastPositionSeconds: 12 }, 1000);
    expect(unflagged).toMatchObject({ isFinished: true, positionSeconds: 0 });
  });

  test("an unfinished book resumes at its last position, else at its percentage of the duration", () => {
    expect(normalizeSeedState({ percentComplete: 10, lastPositionSeconds: 6299.622 }, 58483).positionSeconds).toBe(6299.622);
    expect(normalizeSeedState({ percentComplete: 25, lastPositionSeconds: null }, 1000).positionSeconds).toBe(250);
  });

  test("only Audible overall ratings 1..5 become the book rating", () => {
    expect(normalizeSeedState({ review: { overallRating: 4 } }, 100).rating).toBe(4);
    expect(normalizeSeedState({ review: { overallRating: 0 } }, 100).rating).toBeNull();
  });

  test("Audible bookmarks get deterministic ids and keep clip end positions", () => {
    const raw = [
      { type: "audible.bookmark", positionSeconds: 5384.983, endPositionSeconds: null, createdAt: "2020-01-05T21:12:59Z" },
      { type: "audible.clip", positionSeconds: 5384.983, endPositionSeconds: 5414.983, createdAt: "2020-01-05T21:12:58Z" },
    ];
    const first = audibleBookmarks("B002UZZ93G", raw, "now");
    const again = audibleBookmarks("B002UZZ93G", raw, "now");
    expect(first.map((b) => b.id)).toEqual(again.map((b) => b.id));
    expect(new Set(first.map((b) => b.id)).size).toBe(2);
    expect(first[1]!.endPositionSeconds).toBe(5414.983);
    expect(first[0]!.endPositionSeconds).toBeNull();
  });
});

describe("audiobook identity", () => {
  test("Audible books are keyed by ASIN; other books by a stable hash of title and authors", () => {
    expect(bookId({ asin: "B009PRJ6BS", title: "Antifragile" })).toBe("B009PRJ6BS");
    const a = bookId({ title: "Some Book", authors: ["A. Author"] });
    expect(a).toBe(bookId({ title: " some book ", authors: ["a. author"] }));
    expect(a).not.toBe(bookId({ title: "Some Book", authors: ["B. Author"] }));
  });

  test("media keys are audiobooks/<id>/<sha256>.<ext>, normalizing jpeg to jpg", () => {
    expect(contentKey("B009PRJ6BS", SHA, ".m4b")).toBe(`audiobooks/B009PRJ6BS/${SHA}.m4b`);
    expect(contentKey("B009PRJ6BS", SHA, "JPEG")).toBe(`audiobooks/B009PRJ6BS/${SHA}.jpg`);
    expect(() => contentKey("B009PRJ6BS", "not-a-hash", "m4b")).toThrow();
  });
});

describe("MP4 faststart detection", () => {
  test("remux is needed only when moov comes after mdat", () => {
    expect(needsFaststart(atomsOf([{ type: "ftyp", size: 28 }, { type: "moov", size: 1000 }, { type: "free", size: 8 }, { type: "mdat", size: 5000 }]))).toBe(false);
    expect(needsFaststart(atomsOf([{ type: "ftyp", size: 28 }, { type: "mdat", size: 5000 }, { type: "moov", size: 1000 }]))).toBe(true);
  });

  test("64-bit mdat sizes are followed so a trailing moov in a multi-GB file is found", () => {
    const atoms = atomsOf([{ type: "ftyp", size: 28 }, { type: "mdat", size: 5_000_000_000, extended: true }, { type: "moov", size: 1000 }]);
    expect(atoms.map((a) => a.type)).toEqual(["ftyp", "mdat", "moov"]);
    expect(needsFaststart(atoms)).toBe(true);
  });

  test("a file without moov is rejected instead of uploaded", () => {
    expect(() => needsFaststart(atomsOf([{ type: "ftyp", size: 28 }, { type: "mdat", size: 100 }]))).toThrow();
  });
});
