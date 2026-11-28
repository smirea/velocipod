import type { R2Bucket, R2HTTPMetadata, R2Range } from "@cloudflare/workers-types";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

type Meta = { etag: string; httpMetadata: R2HTTPMetadata; size: number };

/**
 * Disk-backed R2 stand-in for the local Bun server and tests, supporting nested keys (`audiobooks/...`)
 * and HTTP Range slices so large `.m4b` downloads work identically offline and in Cloudflare R2.
 */
export function localBucket(dir: string | null): R2Bucket {
  const root = dir ?? mkdtempSync(join(tmpdir(), "velocipod-bucket-"));
  if (!dir) process.on("exit", () => rmSync(root, { recursive: true, force: true }));
  const bytesDir = join(root, "bytes");
  const metaDir = join(root, "meta");
  mkdirSync(bytesDir, { recursive: true });
  mkdirSync(metaDir, { recursive: true });

  const safePath = (base: string, key: string) => {
    const clean = key.replace(/^\/+/, "");
    if (clean.includes("..")) throw new Error(`Invalid bucket key: ${key}`);
    return join(base, clean);
  };
  const bytesPath = (key: string) => safePath(bytesDir, key);
  const metaPath = (key: string) => `${safePath(metaDir, key)}.json`;

  const head = async (key: string) => {
    const p = metaPath(key);
    if (!existsSync(p)) return null;
    const { etag, httpMetadata, size } = (await Bun.file(p).json()) as Meta;
    return { key, size, etag, httpEtag: `"${etag}"`, httpMetadata };
  };

  function resolveRange(range: R2Range | Headers | undefined, total: number) {
    if (!range) return undefined;
    if (range instanceof Headers) {
      const raw = range.get("range");
      if (!raw) return undefined;
      const m = /^bytes=(\d*)-(\d*)$/.exec(raw.trim());
      if (!m) return undefined;
      const [, startStr, endStr] = m;
      if (!startStr && !endStr) return undefined;
      if (!startStr && endStr) {
        const suffix = Math.min(total, Number(endStr));
        return { offset: total - suffix, length: suffix };
      }
      const offset = Number(startStr);
      const end = endStr ? Math.min(total - 1, Number(endStr)) : total - 1;
      if (offset >= total || offset > end) return undefined;
      return { offset, length: end - offset + 1 };
    }
    if ("suffix" in range && range.suffix !== undefined) {
      const suffix = Math.min(total, range.suffix);
      return { offset: total - suffix, length: suffix };
    }
    const offset = ("offset" in range ? range.offset : 0) ?? 0;
    const length =
      "length" in range && range.length !== undefined
        ? Math.min(range.length, Math.max(0, total - offset))
        : Math.max(0, total - offset);
    return { offset, length };
  }

  const bucket = {
    head,
    async get(key: string, options: { onlyIf?: Headers; range?: R2Range | Headers } = {}) {
      const object = await head(key);
      if (!object) return null;
      if (options.onlyIf?.get("if-none-match") === object.httpEtag) return object;
      const file = Bun.file(bytesPath(key));
      const resolved = resolveRange(options.range, object.size);
      if (resolved) {
        const slice = file.slice(resolved.offset, resolved.offset + resolved.length);
        return {
          ...object,
          range: resolved,
          body: slice.stream(),
          arrayBuffer: () => slice.arrayBuffer(),
          text: () => slice.text(),
          json: () => slice.json(),
        };
      }
      return {
        ...object,
        body: file.stream(),
        arrayBuffer: () => file.arrayBuffer(),
        text: () => file.text(),
        json: () => file.json(),
      };
    },
    async put(
      key: string,
      value: unknown,
      options: { onlyIf?: Headers; httpMetadata?: R2HTTPMetadata } = {},
    ) {
      if (options.onlyIf?.get("if-none-match") === "*" && (await head(key))) return null;
      const bp = bytesPath(key);
      const mp = metaPath(key);
      mkdirSync(dirname(bp), { recursive: true });
      mkdirSync(dirname(mp), { recursive: true });
      const data = new Uint8Array(await new Response(value as BodyInit).arrayBuffer());
      await Bun.write(bp, data);
      const stored: Meta = {
        etag: createHash("md5").update(data).digest("hex"),
        httpMetadata: options.httpMetadata ?? {},
        size: data.byteLength,
      };
      await Bun.write(mp, JSON.stringify(stored));
      return head(key);
    },
    async list(options: { prefix?: string } = {}) {
      const prefix = options.prefix ?? "";
      const keys: string[] = [];
      const walk = (current: string, rel: string) => {
        if (!existsSync(current)) return;
        for (const entry of readdirSync(current)) {
          const full = join(current, entry);
          const nextRel = rel ? `${rel}/${entry}` : entry;
          if (statSync(full).isDirectory()) walk(full, nextRel);
          else if (nextRel.endsWith(".json")) {
            const k = nextRel.slice(0, -".json".length);
            if (!prefix || k.startsWith(prefix)) keys.push(k);
          }
        }
      };
      walk(metaDir, "");
      keys.sort();
      return { objects: keys.map((key) => ({ key })), truncated: false };
    },
    async delete(keys: string | string[]) {
      for (const key of [keys].flat()) {
        rmSync(bytesPath(key), { force: true });
        rmSync(metaPath(key), { force: true });
      }
    },
  };
  return bucket as unknown as R2Bucket;
}
