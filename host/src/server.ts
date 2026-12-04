import { existsSync, statSync } from "node:fs";
import { isOwner } from "../../server/src/auth";
import { episodeArchivePaths, findExistingAudioPath } from "./storage";
import type { EpisodeMirrorRecord, HostStatusRecord, SyncedEpisode } from "./types";

export type HostServerDeps = {
  port: number;
  ownerToken: string;
  archiveDir: string;
  getStatus: () => HostStatusRecord;
  getEpisode: (id: string) => SyncedEpisode | undefined;
  getMirror: (id: string) => EpisodeMirrorRecord | undefined;
  onRequestProcess: (episodeId: string) => void;
  onRefreshHarnesses: () => Promise<HostStatusRecord>;
};

function parseRange(header: string | null, totalSize: number): { start: number; end: number } | "invalid" | null {
  if (!header) return null;
  const match = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!match) return "invalid";
  const [, startStr, endStr] = match;
  if (!startStr && !endStr) return "invalid";
  if (!startStr && endStr) {
    const suffix = Number(endStr);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return "invalid";
    const length = Math.min(totalSize, suffix);
    return { start: totalSize - length, end: totalSize - 1 };
  }
  const start = Number(startStr);
  const end = endStr ? Number(endStr) : totalSize - 1;
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start >= totalSize || end < start) {
    return "invalid";
  }
  return { start, end: Math.min(end, totalSize - 1) };
}

function guessAudioContentType(audioUrl: string): string {
  const path = audioUrl.split("?")[0]?.toLowerCase() ?? "";
  if (path.endsWith(".m4a") || path.endsWith(".mp4") || path.endsWith(".aac")) return "audio/mp4";
  if (path.endsWith(".ogg") || path.endsWith(".opus")) return "audio/ogg";
  if (path.endsWith(".wav")) return "audio/wav";
  return "audio/mpeg";
}

function jsonError(status: number, error: string): Response {
  return Response.json({ error }, { status });
}

export function startHostServer(deps: HostServerDeps) {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: deps.port,
    idleTimeout: 120,
    async fetch(request) {
      if (!(await isOwner(request, deps.ownerToken))) {
        return jsonError(401, "Missing or wrong owner token");
      }
      const url = new URL(request.url);
      const { pathname } = url;

      if (request.method === "GET" && pathname === "/status") {
        return Response.json({ ok: true, service: "velocipod-host", status: deps.getStatus() });
      }

      if (request.method === "POST" && pathname === "/harnesses/refresh") {
        const updated = await deps.onRefreshHarnesses();
        return Response.json({ ok: true, status: updated });
      }

      const episodeMatch = /^\/episodes\/([^/]+)\/(audio|transcript|process)$/.exec(pathname);
      if (!episodeMatch) {
        return jsonError(404, "Not found");
      }

      const episodeId = decodeURIComponent(episodeMatch[1]!);
      const resource = episodeMatch[2]!;
      const episode = deps.getEpisode(episodeId);
      if (!episode) {
        return jsonError(404, "Episode not found");
      }

      if (resource === "process") {
        if (request.method !== "POST") return jsonError(405, "Method not allowed");
        deps.onRequestProcess(episodeId);
        return Response.json({ ok: true, queued: episodeId }, { status: 202 });
      }

      const paths = episodeArchivePaths(deps.archiveDir, episode.podcastId, episodeId, episode.audioUrl);

      if (resource === "transcript") {
        if (request.method !== "GET" && request.method !== "HEAD") return jsonError(405, "Method not allowed");
        if (!existsSync(paths.transcript)) return jsonError(404, "Transcript not ready");
        const size = statSync(paths.transcript).size;
        const headers = new Headers({
          "Content-Type": "application/json",
          "Content-Length": String(size),
          "Cache-Control": "private, max-age=86400",
        });
        if (request.method === "HEAD") return new Response(null, { status: 200, headers });
        return new Response(Bun.file(paths.transcript), { status: 200, headers });
      }

      // `audio` with Range/206 + ETag support for resumable iOS downloads.
      if (request.method !== "GET" && request.method !== "HEAD") {
        return jsonError(405, "Method not allowed");
      }
      const audioPath = findExistingAudioPath(deps.archiveDir, episode.podcastId, episodeId, episode.audioUrl);
      if (!audioPath) {
        return jsonError(404, "Mirrored audio not available");
      }
      const mirror = deps.getMirror(episodeId);
      const totalSize = statSync(audioPath).size;
      const etag = mirror?.audioHash ? `"${mirror.audioHash}"` : `"${totalSize}-${statSync(audioPath).mtimeMs}"`;
      const headers = new Headers({
        "Content-Type": guessAudioContentType(audioPath),
        "Accept-Ranges": "bytes",
        "Cache-Control": "private, max-age=31536000, immutable",
        ETag: etag,
        "X-Content-Type-Options": "nosniff",
      });
      if (mirror?.audioHash) {
        headers.set("X-Velocipod-Audio-Hash", mirror.audioHash);
      }

      if (request.method === "HEAD") {
        headers.set("Content-Length", String(totalSize));
        return new Response(null, { status: 200, headers });
      }

      if (request.headers.get("if-none-match") === etag) {
        return new Response(null, { status: 304, headers });
      }

      const range = parseRange(request.headers.get("range"), totalSize);
      if (range === "invalid") {
        headers.set("Content-Range", `bytes */${totalSize}`);
        return new Response(null, { status: 416, headers });
      }

      const file = Bun.file(audioPath);
      if (range) {
        const length = range.end - range.start + 1;
        headers.set("Content-Range", `bytes ${range.start}-${range.end}/${totalSize}`);
        headers.set("Content-Length", String(length));
        return new Response(file.slice(range.start, range.end + 1), { status: 206, headers });
      }

      headers.set("Content-Length", String(totalSize));
      return new Response(file, { status: 200, headers });
    },
  });
}
