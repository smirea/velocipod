import * as Sentry from "@sentry/bun";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { bunSqlite } from "sync-engine/bun-sqlite";
import { createSpace, handleSync, LIVE_PROTOCOL } from "sync-engine/core";
import { schema } from "../../shared/db/schema";
import { handle } from "./api";
import { parseConfig } from "./config";
import { DATA_FILE } from "./data-file";
import { VELOCIPOD_SERVER_MIGRATION } from "./db";
import env from "./env";
import { errorResponse } from "./http";
import { localBucket } from "./local-bucket";
import { mediaRoute } from "./media";
import { handlePodcasts } from "./podcasts/service";
import { SENTRY_DEFAULTS, withoutDedupe } from "./sentry";
import { createSpaceApi } from "./space-api";

const config = parseConfig(env);
if (config.sentry) {
  Sentry.init({ ...config.sentry, ...SENTRY_DEFAULTS, integrations: withoutDedupe });
}

mkdirSync(dirname(DATA_FILE), { recursive: true });
const driver = bunSqlite(DATA_FILE);
let publishHead: ((head: number) => void) | null = null;
const space = createSpace(driver, schema, {
  ...config.space,
  serverMigration: VELOCIPOD_SERVER_MIGRATION,
  onHead: (head) => publishHead?.(head),
});
space.migrate();

const mediaBucket = localBucket(`${DATA_FILE}.media`);
const spaceApi = createSpaceApi({ space, driver, publish: () => {}, podcasts: handlePodcasts });

const server = Bun.serve({
  development: config.environment === "development",
  idleTimeout: 120,
  port: env.API_PORT,
  fetch: (request, srv) =>
    handle<undefined>(request, {
      config,
      report: Sentry,
      media: (req) => mediaRoute(req, mediaBucket),
      spaceApi,
      async engine(req) {
        if (req.headers.get("upgrade")?.toLowerCase() === "websocket") {
          const offered = req.headers
            .get("sec-websocket-protocol")
            ?.split(",")
            .some((p) => p.trim() === LIVE_PROTOCOL);
          const headers = offered ? { "Sec-WebSocket-Protocol": LIVE_PROTOCOL } : undefined;
          if (srv.upgrade(req, { headers, data: undefined })) return undefined;
          return errorResponse(400, "Expected a WebSocket upgrade");
        }
        return handleSync(space, req);
      },
    }),
  websocket: {
    open(ws) {
      ws.subscribe("live");
      ws.send(JSON.stringify({ head: space.head(), space: space.space() }));
    },
    message(ws, message) {
      if (message === "ping") ws.send("pong");
    },
  },
  error(error) {
    console.error(error);
    return errorResponse(500, "Internal error");
  },
});
publishHead = (head) => server.publish("live", JSON.stringify({ head }));

console.log(
  `Velocipod server running at ${server.url.href} over ${DATA_FILE} (Sentry: ${config.sentry ? config.sentry.environment : "off"})`,
);
