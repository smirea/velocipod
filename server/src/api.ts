import { REJECTED_HEADER, withBearer, type SyncResponse } from "sync-engine/core";
import { isOwner } from "./auth";
import type { Config } from "./config";
import { FEEDBACK_ROUTE, feedbackAnswer, fileFeedbackIssue } from "./feedback";
import { drain, errorResponse as error } from "./http";
import { MEDIA_PREFIX } from "./media";

/**
 * The two calls `handle` makes on a Sentry SDK. `index.ts` passes `@sentry/bun`, `worker.ts` `@sentry/cloudflare`,
 * and either is a no-op until its SDK is initialized.
 */
export type Report = {
  captureMessage(
    message: string,
    context: { level: "warning"; extra: Record<string, unknown>; fingerprint: string[] },
  ): unknown;
  captureException(error: unknown, context: { extra: Record<string, unknown> }): unknown;
};

export type App<Upgraded = never> = {
  config: Config;
  report: Report;
  engine(request: Request): Promise<Response | Upgraded>;
  media(request: Request): Promise<Response>;
  /** Space-side endpoints: `/api/admin/audiobooks`, `/api/podcasts/*`. */
  spaceApi(request: Request): Promise<Response>;
};

async function unauthorized(request: Request): Promise<Response> {
  await drain(request);
  return error(401, "Missing or wrong owner token");
}

export async function handle<Upgraded = never>(
  request: Request,
  app: App<Upgraded>,
): Promise<Response | Upgraded> {
  const url = new URL(request.url);
  const route = `${request.method} ${url.pathname}`;

  if (route === "GET /status") {
    return Response.json({ ok: true, service: "velocipod", env: app.config.environment });
  }

  if (route === FEEDBACK_ROUTE) {
    if (!(await isOwner(request, app.config.ownerToken))) {
      await drain(request);
      return feedbackAnswer(401, { message: "Missing or wrong owner token." });
    }
    if (!app.config.githubToken) {
      await drain(request);
      return feedbackAnswer(503, {
        message: "Set GITHUB_TOKEN on the server to file feedback issues.",
      });
    }
    return reportFailure(route, await fileFeedbackIssue(request, app.config.githubToken), app.report);
  }

  if (url.pathname.startsWith(MEDIA_PREFIX)) {
    if (!(await isOwner(request, app.config.ownerToken))) return unauthorized(request);
    return reportFailure(route, await app.media(request), app.report);
  }

  if (route === "POST /api/sync" || route === "GET /api/live") {
    if (!(await isOwner(withBearer(request), app.config.ownerToken))) return unauthorized(request);
    const response = await app.engine(request);
    if (!(response instanceof Response)) return response;
    // Read only when the engine says writes were rejected: reading every answer here would cost this Worker its CPU
    // and make the runtime compress the object's Brotli again, at a lower level.
    if (route === "POST /api/sync" && response.status === 200 && response.headers.has(REJECTED_HEADER)) {
      return reportRejected(response, app.report);
    }
    return reportFailure(route, response, app.report);
  }

  if (url.pathname.startsWith("/api/admin/") || url.pathname.startsWith("/api/podcasts")) {
    if (!(await isOwner(request, app.config.ownerToken))) return unauthorized(request);
    return reportFailure(route, await app.spaceApi(request), app.report);
  }

  return error(404, "Not found");
}

/** Reports 5xx responses with the response body (up to 4 KB) so upstream 502 causes reach Sentry. */
async function reportFailure(route: string, response: Response, report: Report): Promise<Response> {
  if (response.status >= 500 && !response.headers.has("X-Quota-Tripped")) {
    const body = (await response.clone().text()).slice(0, 4_000);
    report.captureException(new Error(`${route} answered ${response.status}`), {
      extra: { route, status: response.status, body },
    });
  }
  return response;
}

/** Sync answers 200 even when writes are refused; report them as warnings grouped by table set. */
async function reportRejected(response: Response, report: Report): Promise<Response> {
  const body = await response.text();
  const { rejected } = JSON.parse(body) as SyncResponse;
  if (rejected.length) {
    const tables = [...new Set(rejected.map((write) => write.table))].sort().join(", ");
    report.captureMessage(`Sync rejected writes to ${tables}`, {
      level: "warning",
      extra: { rejected },
      fingerprint: ["sync-rejected", tables],
    });
  }
  return new Response(body, response);
}
