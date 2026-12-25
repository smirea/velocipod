export class ApiError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

export const errorResponse = (status: number, message: string, issues?: unknown) =>
  Response.json({ ok: false, error: message, ...(issues !== undefined && { issues }) }, { status });

/** Bun resets the socket when replying before reading a request body, making 401 look like offline. */
export async function drain(request: Request): Promise<void> {
  if (request.body && !request.bodyUsed) await request.arrayBuffer();
}

/** The one byte range a `Range` header asks for, `end` included. */
export function parseRange(header: string | null, totalSize: number): { start: number; end: number } | "invalid" | null {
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
