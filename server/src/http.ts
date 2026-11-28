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
