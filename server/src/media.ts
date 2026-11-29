import type { R2Bucket, R2Object, R2ObjectBody } from "@cloudflare/workers-types";
import { errorResponse } from "./http";

/**
 * Streams immutable private media (`.m4b`, `.jpg`, `.pdf`, transcript `.json`) from R2 behind the owner bearer token.
 * Supports `HEAD`, conditional `If-None-Match`, and HTTP `Range` / `206 Partial Content` for resumable
 * multi-GB iOS background downloads. Intentionally exposes NO delete route to protect the audiobook library.
 */

export const MEDIA_PREFIX = "/api/media/";
const CACHE = "private, max-age=31536000, immutable";

function guessContentType(key: string): string {
  const lower = key.toLowerCase();
  if (lower.endsWith(".m4b") || lower.endsWith(".m4a")) return "audio/mp4";
  if (lower.endsWith(".mp3")) return "audio/mpeg";
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".webp")) return "image/webp";
  if (lower.endsWith(".pdf")) return "application/pdf";
  if (lower.endsWith(".json")) return "application/json";
  return "application/octet-stream";
}

function parseRangeHeader(header: string | null, totalSize: number): { offset: number; length: number } | "invalid" | null {
  if (!header) return null;
  const match = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!match) return "invalid";
  const [, startStr, endStr] = match;
  if (!startStr && !endStr) return "invalid";
  if (!startStr && endStr) {
    const suffix = Number(endStr);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return "invalid";
    const length = Math.min(totalSize, suffix);
    return { offset: totalSize - length, length };
  }
  const offset = Number(startStr);
  const end = endStr ? Number(endStr) : totalSize - 1;
  if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(end) || offset < 0 || offset >= totalSize || end < offset) {
    return "invalid";
  }
  const clampedEnd = Math.min(end, totalSize - 1);
  return { offset, length: clampedEnd - offset + 1 };
}

export async function mediaRoute(request: Request, bucket: R2Bucket): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return errorResponse(405, "Media is read-only over HTTP (GET/HEAD)");
  }
  const url = new URL(request.url);
  let decodedPath: string;
  try {
    decodedPath = decodeURIComponent(url.pathname.slice(MEDIA_PREFIX.length));
  } catch {
    return errorResponse(400, "Invalid media key");
  }
  const rawKey = decodedPath.replace(/^\/+/, "");
  if (!rawKey || rawKey.includes("..") || rawKey.includes("\0")) {
    return errorResponse(400, "Invalid media key");
  }

  const makeHeaders = (obj: R2Object) =>
    new Headers({
      "Content-Type": obj.httpMetadata?.contentType ?? guessContentType(rawKey),
      "Accept-Ranges": "bytes",
      "Cache-Control": CACHE,
      ETag: obj.httpEtag,
      "X-Content-Type-Options": "nosniff",
    });

  if (request.method === "HEAD") {
    const headObj = await bucket.head(rawKey);
    if (!headObj) return errorResponse(404, "Media not found");
    const headers = makeHeaders(headObj);
    headers.set("Content-Length", String(headObj.size));
    return new Response(null, { status: 200, headers });
  }

  const rangeHeader = request.headers.get("range");
  if (!rangeHeader) {
    const object = await bucket.get(rawKey, { onlyIf: request.headers });
    if (!object) return errorResponse(404, "Media not found");
    const headers = makeHeaders(object);
    if (!("body" in object)) {
      return new Response(null, { status: 304, headers });
    }
    headers.set("Content-Length", String(object.size));
    return new Response(object.body as unknown as ReadableStream, { status: 200, headers });
  }

  // Validate syntax before hitting R2 so malformed ranges cost 0 reads (416 still needs total size).
  const headObj = await bucket.head(rawKey);
  if (!headObj) return errorResponse(404, "Media not found");
  const baseHeaders = makeHeaders(headObj);

  const parsedRange = parseRangeHeader(rangeHeader, headObj.size);
  if (parsedRange === "invalid") {
    baseHeaders.set("Content-Range", `bytes */${headObj.size}`);
    return new Response(null, { status: 416, headers: baseHeaders });
  }

  const object: R2Object | R2ObjectBody | null = parsedRange
    ? await bucket.get(rawKey, { range: { offset: parsedRange.offset, length: parsedRange.length } })
    : await bucket.get(rawKey);

  if (!object || !("body" in object)) {
    return errorResponse(404, "Media not found");
  }

  if (parsedRange) {
    const end = parsedRange.offset + parsedRange.length - 1;
    baseHeaders.set("Content-Range", `bytes ${parsedRange.offset}-${end}/${headObj.size}`);
    baseHeaders.set("Content-Length", String(parsedRange.length));
    return new Response(object.body as unknown as ReadableStream, { status: 206, headers: baseHeaders });
  }

  baseHeaders.set("Content-Length", String(headObj.size));
  return new Response(object.body as unknown as ReadableStream, { status: 200, headers: baseHeaders });
}
