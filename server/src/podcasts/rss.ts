/**
 * Streaming RSS 2.0 / Atom / Podcasting 2.0 reader built for Workers Free (10 ms CPU, 128 MB): it never
 * holds or DOM-parses a whole feed. Bytes are decoded chunk by chunk, each `<item>`/`<entry>` block is
 * cut out and parsed as soon as it closes, and the HTTP body is cancelled the moment the caller has
 * enough items or hits an episode it already knows.
 */

export const SUMMARY_LIMIT_BYTES = 16 * 1024;

export type FeedChannel = {
  title: string;
  author: string;
  description: string;
  artworkUrl: string | null;
  link: string | null;
  /** `<itunes:new-feed-url>`: the publisher moved the feed. */
  newFeedUrl: string | null;
};

export type FeedItem = {
  guid: string;
  title: string;
  /** Sanitized HTML show notes capped at {@link SUMMARY_LIMIT_BYTES} UTF-8 bytes. */
  summary: string;
  /** ISO-8601, or `null` when the feed gives no parseable date. */
  publishedAt: string | null;
  durationSeconds: number;
  audioUrl: string;
  audioSizeBytes: number;
  audioType: string | null;
  artworkUrl: string | null;
  chaptersUrl: string | null;
  transcriptUrl: string | null;
};

export type ParsedFeed = {
  format: "rss" | "atom";
  channel: FeedChannel;
  items: FeedItem[];
  /** Why reading ended before the end of the document, if it did. */
  stoppedBy: "maxItems" | "knownGuid" | null;
  bytesRead: number;
};

export type ReadFeedOptions = {
  maxItems?: number;
  /** Hard stop for runaway or hostile responses. */
  maxBytes?: number;
  /** Returns true for a guid already stored: the feed is newest-first, so everything after it is too. */
  isKnownGuid?: (guid: string) => boolean;
};

type Element = { name: string; attrs: string; inner: string };

export async function readFeed(
  body: ReadableStream<Uint8Array>,
  { maxItems = 25, maxBytes = 48 * 1024 * 1024, isKnownGuid }: ReadFeedOptions = {},
): Promise<ParsedFeed> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let bytesRead = 0;
  let done = false;

  const pull = async () => {
    const chunk = await reader.read();
    if (chunk.done) {
      buffer += decoder.decode();
      done = true;
    } else {
      bytesRead += chunk.value.byteLength;
      if (bytesRead > maxBytes) {
        await reader.cancel().catch(() => {});
        throw new FeedError(`Feed is larger than ${maxBytes} bytes`);
      }
      buffer += decoder.decode(chunk.value, { stream: true });
    }
  };

  let format: "rss" | "atom" | null = null;
  while (!format) {
    const root = /<(rss|rdf:RDF|feed)[\s>]/.exec(buffer);
    if (root) format = root[1] === "feed" ? "atom" : "rss";
    else if (done) throw new FeedError("Not an RSS or Atom feed");
    else await pull();
  }
  const itemTag = format === "atom" ? "entry" : "item";

  let headerEnd = -1;
  while (headerEnd < 0) {
    headerEnd = findOpenTag(buffer, itemTag, 0);
    if (headerEnd >= 0 || done) break;
    await pull();
  }
  const channel = parseChannel(buffer.slice(0, headerEnd < 0 ? buffer.length : headerEnd), format);
  if (headerEnd < 0) return { format, channel, items: [], stoppedBy: null, bytesRead };
  buffer = buffer.slice(headerEnd);

  const items: FeedItem[] = [];
  const seen = new Set<string>();
  let stoppedBy: ParsedFeed["stoppedBy"] = null;
  let order: "newestFirst" | "oldestFirst" | null = null;
  const held: FeedItem[] = [];
  let pinnedFirstGuid: string | null = null;
  let scanFrom = 0;

  // Oldest-first feeds (serials) cannot stop early: keep a sliding window of the last `maxItems`.
  const accept = (item: FeedItem) => {
    if (order === "oldestFirst") {
      items.push(item);
      if (items.length > maxItems) items.shift();
      return;
    }
    if (isKnownGuid?.(item.guid)) {
      // A pinned old trailer at index 0 should not halt ingestion of newer episodes right below it.
      if (item.guid === pinnedFirstGuid) return;
      stoppedBy = "knownGuid";
      return;
    }
    items.push(item);
    if (items.length >= maxItems) stoppedBy = "maxItems";
  };

  /**
   * Decides feed ordering across a small buffer rather than only items[0] vs items[1], so serials
   * with equal launch dates and newest-first feeds with a pinned older trailer at index 0 resolve cleanly.
   */
  const tryResolveOrder = (force: boolean) => {
    if (order) return;
    const dated = held.filter((it) => it.publishedAt !== null);
    let ascending = 0;
    let descending = 0;
    for (let i = 1; i < dated.length; i += 1) {
      const prev = dated[i - 1]!.publishedAt!;
      const curr = dated[i]!.publishedAt!;
      if (curr > prev) ascending += 1;
      else if (curr < prev) descending += 1;
    }

    // Immediate newest-first when the first two dated items strictly descend and we have no ambiguity.
    if (descending >= 1 && ascending === 0 && held.length >= 2) {
      order = "newestFirst";
    } else if (ascending >= 2 && descending === 0) {
      order = "oldestFirst";
    } else if (ascending === 1 && descending >= 1) {
      // One upward jump (e.g. pinned old trailer at index 0) followed by descending episodes -> newestFirst.
      order = "newestFirst";
      if (held.length >= 2 && held[0]!.publishedAt && held[1]!.publishedAt && held[0]!.publishedAt < held[1]!.publishedAt) {
        pinnedFirstGuid = held[0]!.guid;
      }
    } else if (force || held.length >= 6) {
      order = ascending > descending ? "oldestFirst" : "newestFirst";
    } else {
      return;
    }

    for (const queued of held) {
      if (stoppedBy) break;
      accept(queued);
    }
    held.length = 0;
  };

  while (!stoppedBy) {
    const start = findOpenTag(buffer, itemTag, 0);
    if (start < 0) {
      if (done) break;
      buffer = buffer.slice(Math.max(0, buffer.length - itemTag.length - 2));
      scanFrom = 0;
      await pull();
      continue;
    }
    const close = findClose(buffer, itemTag, Math.max(start, scanFrom));
    if (close.index < 0) {
      if (done) break;
      if (start > 0) buffer = buffer.slice(start);
      scanFrom = Math.max(0, close.resumeAt - start);
      await pull();
      continue;
    }
    const end = close.index + itemTag.length + 3;
    const block = buffer.slice(start, end);
    buffer = buffer.slice(end);
    scanFrom = 0;

    const item = parseItem(block);
    if (!item || seen.has(item.guid)) continue;
    seen.add(item.guid);
    if (order) {
      accept(item);
    } else {
      held.push(item);
      tryResolveOrder(false);
    }
  }
  if (!order && held.length) tryResolveOrder(true);
  if (order === "oldestFirst") items.reverse();

  if (!done) await reader.cancel().catch(() => {});
  return { format, channel, items, stoppedBy, bytesRead };
}

export class FeedError extends Error {}

/** Index of `<tag` followed by whitespace, `>` or `/`, skipping CDATA and comments. */
function findOpenTag(text: string, tag: string, from: number): number {
  const needle = `<${tag}`;
  let index = from;
  while (true) {
    const hit = text.indexOf(needle, index);
    if (hit < 0) return -1;
    const skip = skippedSectionEnd(text, index, hit);
    if (skip !== null) {
      if (skip < 0) return -1;
      index = skip;
      continue;
    }
    const next = text.charCodeAt(hit + needle.length);
    if (next === 62 || next === 47 || next === 32 || next === 9 || next === 10 || next === 13) return hit;
    index = hit + needle.length;
  }
}

/**
 * Finds `</tag>` while stepping over CDATA sections, so show notes that quote markup never end an item
 * early. `resumeAt` is where a later scan can restart once more bytes arrive.
 */
function findClose(text: string, tag: string, from: number): { index: number; resumeAt: number } {
  const needle = `</${tag}>`;
  let index = from;
  while (true) {
    const hit = text.indexOf(needle, index);
    const skip = skippedSectionEnd(text, index, hit < 0 ? text.length : hit);
    if (skip !== null) {
      if (skip < 0) return { index: -1, resumeAt: index };
      index = skip;
      continue;
    }
    return hit < 0 ? { index: -1, resumeAt: Math.max(index, text.length - needle.length) } : { index: hit, resumeAt: hit };
  }
}

/** If a CDATA section, comment or declaration opens in `[from, before)`, the index after it (-1: not closed yet). */
function skippedSectionEnd(text: string, from: number, before: number): number | null {
  const bang = text.indexOf("<!", from);
  if (bang < 0 || bang >= before) return null;
  const terminator = text.startsWith("<![CDATA[", bang) ? "]]>" : text.startsWith("<!--", bang) ? "-->" : ">";
  const close = text.indexOf(terminator, bang + 2);
  return close < 0 ? -1 : close + terminator.length;
}

/** Direct child elements of a block, in order, with raw attribute text and raw inner markup. */
function children(block: string): Element[] {
  const result: Element[] = [];
  const openEnd = tagEnd(block, 0);
  if (openEnd < 0) return result;
  let index = openEnd + 1;
  while (index < block.length) {
    const lt = block.indexOf("<", index);
    if (lt < 0) break;
    if (block.startsWith("<![CDATA[", lt)) {
      const close = block.indexOf("]]>", lt);
      if (close < 0) break;
      index = close + 3;
      continue;
    }
    if (block.startsWith("<!--", lt)) {
      const close = block.indexOf("-->", lt);
      if (close < 0) break;
      index = close + 3;
      continue;
    }
    if (block[lt + 1] === "/" || block[lt + 1] === "?" || block[lt + 1] === "!") {
      index = lt + 1;
      if (block[lt + 1] === "/") break;
      continue;
    }
    const end = tagEnd(block, lt);
    if (end < 0) break;
    const head = block.slice(lt + 1, end);
    const nameMatch = /^[^\s/>]+/.exec(head);
    if (!nameMatch) {
      index = end + 1;
      continue;
    }
    const name = nameMatch[0];
    const selfClosing = block[end - 1] === "/";
    const attrs = head.slice(name.length, selfClosing ? -1 : undefined);
    if (selfClosing) {
      result.push({ name, attrs, inner: "" });
      index = end + 1;
      continue;
    }
    const close = findMatchingClose(block, name, end + 1);
    if (close < 0) {
      result.push({ name, attrs, inner: block.slice(end + 1) });
      break;
    }
    result.push({ name, attrs, inner: block.slice(end + 1, close) });
    index = close + name.length + 3;
  }
  return result;
}

/** Index of the `>` closing the tag that starts at `lt`, honouring quoted attribute values. */
function tagEnd(text: string, lt: number): number {
  let quote = 0;
  for (let i = lt + 1; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (quote) {
      if (code === quote) quote = 0;
    } else if (code === 34 || code === 39) {
      quote = code;
    } else if (code === 62) {
      return i;
    }
  }
  return -1;
}

function findMatchingClose(text: string, name: string, from: number): number {
  const open = `<${name}`;
  const close = `</${name}`;
  let depth = 1;
  let index = from;
  while (true) {
    const nextClose = findCloseTag(text, close, index);
    if (nextClose < 0) return -1;
    const nextOpen = findOpenTag(text, name, index);
    if (nextOpen >= 0 && nextOpen < nextClose && text[tagEnd(text, nextOpen) - 1] !== "/") {
      depth += 1;
      index = nextOpen + open.length;
      continue;
    }
    depth -= 1;
    if (depth === 0) return nextClose;
    index = nextClose + close.length;
  }
}

function findCloseTag(text: string, needle: string, from: number): number {
  let index = from;
  while (true) {
    const hit = text.indexOf(needle, index);
    const skip = skippedSectionEnd(text, index, hit < 0 ? text.length : hit);
    if (skip !== null) {
      if (skip < 0) return -1;
      index = skip;
      continue;
    }
    if (hit < 0) return -1;
    const next = text.charCodeAt(hit + needle.length);
    if (next === 62 || next === 32 || next === 9 || next === 10 || next === 13) return hit;
    index = hit + needle.length;
  }
}

function attr(attrs: string, name: string): string | null {
  const match = new RegExp(`(?:^|\\s)${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`, "i").exec(attrs);
  const raw = match?.[1] ?? match?.[2];
  return raw === undefined ? null : decodeEntities(raw).trim();
}

const NAMED_ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
  ndash: "–",
  mdash: "—",
  lsquo: "‘",
  rsquo: "’",
  ldquo: "“",
  rdquo: "”",
  hellip: "…",
  copy: "©",
  reg: "®",
  trade: "™",
  bull: "•",
  middot: "·",
};

function decodeEntities(text: string): string {
  if (!text.includes("&")) return text;
  return text.replace(/&(#x[0-9a-f]+|#[0-9]+|[a-z]+);/gi, (whole, body: string) => {
    if (body[0] === "#") {
      const code = body[1] === "x" || body[1] === "X" ? Number.parseInt(body.slice(2), 16) : Number(body.slice(1));
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : whole;
    }
    return NAMED_ENTITIES[body.toLowerCase()] ?? whole;
  });
}

/** Element content as text: CDATA kept verbatim, everything else entity-decoded. */
function textOf(inner: string): string {
  if (!inner.includes("<![CDATA[")) return decodeEntities(inner);
  let out = "";
  let index = 0;
  while (index < inner.length) {
    const start = inner.indexOf("<![CDATA[", index);
    if (start < 0) {
      out += decodeEntities(inner.slice(index));
      break;
    }
    out += decodeEntities(inner.slice(index, start));
    const end = inner.indexOf("]]>", start + 9);
    if (end < 0) {
      out += inner.slice(start + 9);
      break;
    }
    out += inner.slice(start + 9, end);
    index = end + 3;
  }
  return out;
}

const HTML_TAG = /<\/?[a-zA-Z!][a-zA-Z0-9:-]*(?:\s+[^<>]*)?\/?>/g;

function plain(inner: string | undefined): string {
  if (!inner) return "";
  // Strip raw HTML tags before decoding entities so escaped brackets like `&lt;y&gt;` survive intact.
  let out = "";
  let index = 0;
  while (index < inner.length) {
    const start = inner.indexOf("<![CDATA[", index);
    if (start < 0) {
      out += decodeEntities(inner.slice(index).replace(HTML_TAG, " "));
      break;
    }
    out += decodeEntities(inner.slice(index, start).replace(HTML_TAG, " "));
    const end = inner.indexOf("]]>", start + 9);
    if (end < 0) {
      out += inner.slice(start + 9).replace(HTML_TAG, " ");
      break;
    }
    out += inner.slice(start + 9, end).replace(HTML_TAG, " ");
    index = end + 3;
  }
  return out.replace(/\s+/g, " ").trim();
}

const encoder = new TextEncoder();
const lossyDecoder = new TextDecoder();

/** Drops active content from show notes and caps them at a UTF-8 byte budget on a character boundary. */
export function sanitizeSummary(html: string, limitBytes = SUMMARY_LIMIT_BYTES): string {
  let text = html
    .replace(/<(script|style|iframe|object|embed)\b[\s\S]*?<\/\1\s*>/gi, "")
    .replace(/<(script|style|iframe|object|embed)\b[^>]*\/?>/gi, "")
    .replace(/\son[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, "")
    .trim();
  if (text.length * 3 <= limitBytes) return text;
  const bytes = encoder.encode(text);
  if (bytes.length <= limitBytes) return text;
  let cut = limitBytes;
  while (cut > 0 && (bytes[cut]! & 0xc0) === 0x80) cut -= 1;
  text = lossyDecoder.decode(bytes.subarray(0, cut));
  return text;
}

/** `HH:MM:SS`, `MM:SS`, or plain seconds (`itunes:duration` is all three in the wild). */
export function parseDuration(raw: string | undefined): number {
  const text = plain(raw);
  if (!text) return 0;
  if (/^\d+(\.\d+)?$/.test(text)) return Number(text);
  const parts = text.split(":").map(Number);
  if (parts.length > 3 || parts.some((p) => !Number.isFinite(p) || p < 0)) return 0;
  return parts.reduce((total, part) => total * 60 + part, 0);
}

function parseDate(raw: string | undefined): string | null {
  const text = plain(raw);
  if (!text) return null;
  let time = Date.parse(text);
  if (Number.isNaN(time)) {
    // RFC 822 dates with day names or zones JS rejects ("Tues", "EST5EDT", trailing junk).
    const cleaned = text.replace(/^[A-Za-z]+,?\s*/, "").replace(/\s+[A-Z]{3,5}\d?[A-Z]*$/, " GMT");
    time = Date.parse(cleaned);
  }
  return Number.isNaN(time) ? null : new Date(time).toISOString();
}

function first(elements: Element[], ...names: string[]): Element | undefined {
  for (const name of names) {
    const hit = elements.find((e) => e.name === name);
    if (hit) return hit;
  }
  return undefined;
}

function parseChannel(header: string, format: "rss" | "atom"): FeedChannel {
  const containerTag = format === "atom" ? "feed" : "channel";
  const start = findOpenTag(header, containerTag, 0);
  const elements = start < 0 ? [] : children(header.slice(start));
  const image = first(elements, "image");
  const imageUrl = image ? plain(first(children(`<image>${image.inner}</image>`), "url")?.inner) : "";
  const itunesImage = first(elements, "itunes:image");
  const authorElement = first(elements, "itunes:author", "author", "managingEditor", "dc:creator");
  const author =
    format === "atom" && authorElement?.name === "author"
      ? plain(first(children(`<author>${authorElement.inner}</author>`), "name")?.inner)
      : plain(authorElement?.inner);
  const linkElement = elements.find((e) => e.name === "link" && !/rel\s*=\s*["']self/.test(e.attrs));
  const newFeedUrl = plain(first(elements, "itunes:new-feed-url")?.inner);
  return {
    title: plain(first(elements, "title")?.inner),
    author,
    description: plain(first(elements, "description", "itunes:summary", "subtitle")?.inner).slice(0, 4000),
    artworkUrl: (itunesImage && attr(itunesImage.attrs, "href")) || imageUrl || plain(first(elements, "logo", "icon")?.inner) || null,
    link: (linkElement && (attr(linkElement.attrs, "href") || plain(linkElement.inner))) || null,
    newFeedUrl: newFeedUrl || null,
  };
}

function pickTranscript(elements: Element[]): string | null {
  const transcripts = elements.filter((e) => e.name === "podcast:transcript");
  const rank = (type: string) =>
    type.includes("vtt") ? 0 : type.includes("srt") ? 1 : type.includes("json") ? 2 : 3;
  const best = transcripts
    .map((e) => ({ url: attr(e.attrs, "url"), type: (attr(e.attrs, "type") ?? "").toLowerCase() }))
    .filter((t): t is { url: string; type: string } => !!t.url)
    .toSorted((a, b) => rank(a.type) - rank(b.type))[0];
  return best?.url ?? null;
}

function parseItem(block: string): FeedItem | null {
  const elements = children(block);
  let audioUrl = "";
  let audioSizeBytes = 0;
  let audioType: string | null = null;

  const enclosure =
    elements.find((e) => e.name === "enclosure" && attr(e.attrs, "url")) ??
    elements.find((e) => e.name === "link" && /rel\s*=\s*["']enclosure/.test(e.attrs));
  if (enclosure) {
    audioUrl = attr(enclosure.attrs, "url") ?? attr(enclosure.attrs, "href") ?? "";
    audioSizeBytes = Math.max(0, Math.trunc(Number(attr(enclosure.attrs, "length") ?? 0)) || 0);
    audioType = attr(enclosure.attrs, "type");
  } else {
    const media = elements.find((e) => e.name === "media:content" && attr(e.attrs, "url"));
    if (media) {
      audioUrl = attr(media.attrs, "url")!;
      audioSizeBytes = Math.max(0, Math.trunc(Number(attr(media.attrs, "fileSize") ?? 0)) || 0);
      audioType = attr(media.attrs, "type");
    }
  }
  if (!audioUrl || !/^https?:\/\//i.test(audioUrl)) return null;

  const title = plain(first(elements, "title", "itunes:title")?.inner) || "Untitled Episode";
  const published = parseDate(first(elements, "pubDate", "published", "dc:date", "updated")?.inner);
  const guid = plain(first(elements, "guid", "id")?.inner) || audioUrl;
  const notes = first(elements, "content:encoded", "content", "description", "itunes:summary", "summary");
  const image = first(elements, "itunes:image");
  const chapters = first(elements, "podcast:chapters");

  return {
    guid,
    title,
    summary: notes ? sanitizeSummary(textOf(notes.inner)) : "",
    publishedAt: published,
    durationSeconds: parseDuration(first(elements, "itunes:duration")?.inner),
    audioUrl,
    audioSizeBytes,
    audioType,
    artworkUrl: (image && attr(image.attrs, "href")) || null,
    chaptersUrl: (chapters && attr(chapters.attrs, "url")) || null,
    transcriptUrl: pickTranscript(elements),
  };
}
