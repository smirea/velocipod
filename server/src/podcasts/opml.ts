import { XMLParser } from "fast-xml-parser";
import { PLAYLIST_SORTS } from "../../../shared/db/schema";

export type OpmlEpisode = {
  enclosureUrl: string;
  title: string;
  publishedAt: string | null;
  played: boolean;
  progressSeconds: number;
  userUpdatedAt: string | null;
};

export type OpmlPodcast = {
  feedUrl: string;
  title: string;
  overcastId: string | null;
  episodes: OpmlEpisode[];
};

export type OpmlPlaylist = {
  title: string;
  smart: boolean;
  sortOrder: (typeof PLAYLIST_SORTS)[number];
  includeOvercastIds: string[];
  priorityOvercastIds: string[];
  excludeOvercastIds: string[];
};

export type OpmlImport = { podcasts: OpmlPodcast[]; playlists: OpmlPlaylist[] };

type Outline = Record<string, string | Outline[] | undefined> & { outline?: Outline[] };

const parser = new XMLParser({
  ignoreAttributes: false,
  attributeNamePrefix: "",
  isArray: (name) => name === "outline",
  processEntities: true,
  htmlEntities: true,
});

const flag = (value: unknown) => value === "1" || String(value).toLowerCase() === "true";
const ids = (value: unknown) =>
  typeof value === "string"
    ? value
        .split(",")
        .map((id) => id.trim())
        .filter(Boolean)
    : [];
const isoOrNull = (value: unknown) => {
  if (typeof value !== "string" || !value) return null;
  const time = Date.parse(value);
  return Number.isNaN(time) ? null : new Date(time).toISOString();
};

/** Overcast spells sort orders its own way; anything unknown falls back to newest first. */
function sortOrderOf(value: unknown): OpmlPlaylist["sortOrder"] {
  const text = String(value ?? "").toLowerCase();
  if (text.includes("reverse") || text.includes("newest") || text === "") return "newest";
  if (text.includes("chronological") || text.includes("oldest")) return "oldest";
  if (text.includes("manual")) return "manual";
  if (text.includes("short")) return "shortest";
  if (text.includes("long")) return "longest";
  return "newest";
}

/** Normalizes `feed://`, `itpc://` and `pcast://` subscription links to fetchable http(s) URLs. */
export function normalizeFeedUrl(raw: string): string | null {
  let text = raw.trim();
  text = text.replace(/^(feed|itpc|pcast|podcast):\/\//i, "https://").replace(/^feed:/i, "");
  try {
    const url = new URL(text);
    if (url.protocol !== "http:" && url.protocol !== "https:") return null;
    return url.toString();
  } catch {
    return null;
  }
}

/** Parses standard podcast OPML and Overcast's extended export (episode progress and playlists). */
export function parseOpml(xml: string): OpmlImport {
  const doc = parser.parse(xml) as { opml?: { body?: { outline?: Outline[] } } };
  const roots = doc.opml?.body?.outline;
  if (!roots) throw new Error("Not an OPML document: missing <opml><body><outline>");

  const podcasts = new Map<string, OpmlPodcast>();
  const playlists: OpmlPlaylist[] = [];

  const visit = (outline: Outline) => {
    const type = String(outline.type ?? "").toLowerCase();
    if (type === "podcast-playlist") {
      playlists.push({
        title: String(outline.title ?? outline.text ?? "Playlist").trim(),
        smart: flag(outline.smart),
        sortOrder: sortOrderOf(outline.sorting),
        includeOvercastIds: ids(outline.includePodcastIds),
        priorityOvercastIds: ids(outline.priorityPodcastIds),
        excludeOvercastIds: ids(outline.excludePodcastIds),
      });
      return;
    }
    const feedUrl = typeof outline.xmlUrl === "string" ? normalizeFeedUrl(outline.xmlUrl) : null;
    if (feedUrl) {
      const episodes: OpmlEpisode[] = [];
      for (const child of outline.outline ?? []) {
        if (String(child.type ?? "").toLowerCase() !== "podcast-episode") continue;
        const enclosureUrl = typeof child.enclosureUrl === "string" ? child.enclosureUrl.trim() : "";
        if (!enclosureUrl) continue;
        episodes.push({
          enclosureUrl,
          title: String(child.title ?? child.text ?? "").trim(),
          publishedAt: isoOrNull(child.pubDate),
          played: flag(child.played),
          progressSeconds: Math.max(0, Number(child.progress ?? 0) || 0),
          userUpdatedAt: isoOrNull(child.userUpdatedDate),
        });
      }
      if (!podcasts.has(feedUrl)) {
        podcasts.set(feedUrl, {
          feedUrl,
          title: String(outline.title ?? outline.text ?? feedUrl).trim(),
          overcastId: typeof outline.overcastId === "string" ? outline.overcastId : null,
          episodes,
        });
      }
      return;
    }
    for (const child of outline.outline ?? []) visit(child);
  };

  for (const root of roots) visit(root);
  return { podcasts: [...podcasts.values()], playlists };
}
