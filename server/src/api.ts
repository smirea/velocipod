import { withBearer } from "sync-engine/core";
import { isOwner } from "./auth";
import type { Config } from "./config";
import { FEEDBACK_ROUTE, feedbackAnswer, fileFeedbackIssue } from "./feedback";
import { drain, errorResponse as error } from "./http";
import { MEDIA_PREFIX } from "./media";

export type App<Upgraded = never> = {
  config: Config;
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
    return fileFeedbackIssue(request, app.config.githubToken);
  }

  if (url.pathname.startsWith(MEDIA_PREFIX)) {
    if (!(await isOwner(request, app.config.ownerToken))) return unauthorized(request);
    return app.media(request);
  }

  if (route === "POST /api/sync" || route === "GET /api/live") {
    if (!(await isOwner(withBearer(request), app.config.ownerToken))) return unauthorized(request);
    return app.engine(request);
  }

  if (url.pathname.startsWith("/api/admin/") || url.pathname.startsWith("/api/podcasts")) {
    if (!(await isOwner(request, app.config.ownerToken))) return unauthorized(request);
    return app.spaceApi(request);
  }

  return error(404, "Not found");
}
