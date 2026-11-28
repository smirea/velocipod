import type {
  DurableObjectNamespace,
  DurableObjectState,
  R2Bucket,
} from "@cloudflare/workers-types";
import { durableDriver, SpaceObject } from "sync-engine/cloudflare";
import { schema } from "../../shared/db/schema";
import { handle } from "./api";
import { backup } from "./backup";
import { parseConfig, type Config, type Settings } from "./config";
import { errorResponse } from "./http";
import { mediaRoute } from "./media";
import { handlePodcasts } from "./podcasts/service";
import { createSpaceApi } from "./space-api";

const ALARM_INTERVAL_MS = 10 * 60_000;
const LAST_BACKUP_DAY_KEY = "velocipod:lastBackupDay";

type Env = Settings & {
  SPACE: DurableObjectNamespace;
  MEDIA: R2Bucket;
  BACKUPS: R2Bucket;
};

class OwnerSpace extends SpaceObject<Env> {
  private readonly driver;
  private spaceApi: ((request: Request) => Promise<Response>) | null = null;

  constructor(ctx: DurableObjectState, env: Env) {
    const config = configOf(env);
    super(ctx, env, schema, config.space);
    this.driver = durableDriver(ctx.storage);
    const publish = (head: number) => {
      for (const socket of this.ctx.getWebSockets()) {
        try {
          socket.send(JSON.stringify({ head }));
        } catch {
          // Socket mid-close
        }
      }
    };
    // SpaceObject runs `space.migrate()` inside `blockConcurrencyWhile`, so wait until
    // synced tables exist before creating server indexes and seeding singleton defaults.
    ctx.blockConcurrencyWhile(async () => {
      this.space.migrate();
      this.spaceApi = createSpaceApi({
        space: this.space,
        driver: this.driver,
        publish,
        podcasts: handlePodcasts,
      });
    });
  }

  private get api(): (request: Request) => Promise<Response> {
    if (!this.spaceApi) throw new Error("OwnerSpace API not initialized");
    return this.spaceApi;
  }

  private async ensureAlarmScheduled() {
    const existing = await this.ctx.storage.getAlarm();
    if (existing === null) {
      await this.ctx.storage.setAlarm(Date.now() + ALARM_INTERVAL_MS);
    }
  }

  override async fetch(request: Request): Promise<Response> {
    await this.ensureAlarmScheduled();
    const { pathname } = new URL(request.url);
    if (pathname === "/dump") return Response.json(this.space.dump());
    if (pathname.startsWith("/api/")) return this.api(request);
    return super.fetch(request);
  }

  /**
   * Runs every 10 minutes via Durable Object Alarm (consumes 0 Workers Cron Trigger slots):
   * 1. Performs the daily SQLite JSON dump to `BACKUPS` once per UTC day.
   * 2. Polls the stalest batch of 8 subscribed podcast feeds (~48 feeds/hour).
   * Each task runs in its own try/catch so a transient failure in one never blocks the other.
   */
  async alarm(): Promise<void> {
    try {
      try {
        const now = new Date();
        const today = now.toISOString().slice(0, 10);
        const lastBackupDay = await this.ctx.storage.get<string>(LAST_BACKUP_DAY_KEY);
        if (lastBackupDay !== today) {
          const key = await backup(this.space.dump(), this.env.BACKUPS, now);
          await this.ctx.storage.put(LAST_BACKUP_DAY_KEY, today);
          console.log(`Backed up space to ${key}`);
        }
      } catch (err) {
        console.error("Daily backup alarm failed:", err);
      }

      try {
        const res = await this.api(new Request("https://space/api/podcasts/poll-cron", { method: "POST" }));
        if (res.status !== 501 && !res.ok) {
          console.error(`Podcast poll alarm answered ${res.status}: ${(await res.text()).slice(0, 200)}`);
        }
      } catch (err) {
        console.error("Podcast poll alarm failed:", err);
      }
    } finally {
      await this.ctx.storage.setAlarm(Date.now() + ALARM_INTERVAL_MS);
    }
  }
}

const configs = new WeakMap<Env, Config>();
function configOf(env: Env): Config {
  let config = configs.get(env);
  if (!config) {
    config = parseConfig(env);
    configs.set(env, config);
  }
  return config;
}

const owner = (env: Env) =>
  env.SPACE.get(env.SPACE.idFromName("owner")) as unknown as {
    fetch(input: Request | string, init?: RequestInit): Promise<Response>;
  };

async function fetch(request: Request, env: Env): Promise<Response> {
  try {
    const config = configOf(env);
    return await handle(request, {
      config,
      media: (req) => mediaRoute(req, env.MEDIA),
      spaceApi: (req) => owner(env).fetch(req),
      engine(req) {
        const url = new URL(req.url);
        url.pathname = url.pathname.slice("/api".length);
        return owner(env).fetch(new Request(url, req));
      },
    });
  } catch (error) {
    console.error(error);
    return errorResponse(500, "Internal error");
  }
}

export const Space = OwnerSpace;
export default { fetch };
