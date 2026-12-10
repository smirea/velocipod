import type {
  DurableObjectNamespace,
  DurableObjectState,
  R2Bucket,
} from "@cloudflare/workers-types";
import * as Sentry from "@sentry/cloudflare";
import {
  createQuotaGate,
  handleQuotaControl,
  isQuotaExceededError,
  QUOTA_RESET_PATH,
  QUOTA_TRIP_PATH,
  quotaTrippedResponse,
  SpaceObject,
  utcDay,
} from "sync-engine/cloudflare";
import { schema } from "../../shared/db/schema";
import { nextAlarmAt, QUOTA_RESET_DELAY_MS } from "./alarm";
import { handle } from "./api";
import { backup } from "./backup";
import { parseConfig, type Config, type Settings } from "./config";
import { VELOCIPOD_SERVER_MIGRATION } from "./db";
import { errorResponse } from "./http";
import { mediaRoute } from "./media";
import { handlePodcasts } from "./podcasts/service";
import { SENTRY_DEFAULTS, withoutDedupe } from "./sentry";
import { createSpaceApi } from "./space-api";

const LAST_BACKUP_DAY_META_KEY = "last_backup_day";

type Env = Settings & {
  SPACE: DurableObjectNamespace;
  MEDIA: R2Bucket;
  BACKUPS: R2Bucket;
};

class OwnerSpace extends SpaceObject<Env> {
  private readonly spaceApi: (request: Request) => Promise<Response>;
  private readonly syncFlags: { podcastsTouched: boolean };

  constructor(ctx: DurableObjectState, env: Env) {
    const config = configOf(env);
    const syncFlags = { podcastsTouched: false };
    super(ctx, env, schema, {
      ...config.space,
      serverMigration: VELOCIPOD_SERVER_MIGRATION,
      hooks: {
        landed(writes) {
          if (writes.some((w) => w.table === "podcasts")) syncFlags.podcastsTouched = true;
        },
      },
      quota: {
        project: "velocipod",
        webhook: config.quotaWebhook ?? undefined,
        tripSecret: config.quotaTripSecret ?? undefined,
      },
    });
    this.syncFlags = syncFlags;
    // SpaceObject's `onHead` broadcasts on committed writes; pass a no-op publish to avoid double-nudges.
    this.spaceApi = createSpaceApi({
      space: this.space,
      driver: this.driver,
      publish: () => {},
      podcasts: handlePodcasts,
    });
    ctx.blockConcurrencyWhile(async () => {
      if (this.quota?.isTripped()) return;
      try {
        const existing = await ctx.storage.getAlarm();
        if (existing === null) await this.reconcileAlarm(false);
      } catch (error) {
        if (!isQuotaExceededError(error)) throw error;
      }
    });
  }

  private lastBackupDay(): string | null {
    const row = this.driver.exec("SELECT value FROM _meta WHERE key = ?", [
      LAST_BACKUP_DAY_META_KEY,
    ])[0];
    return row?.value ? String(row.value) : null;
  }

  private setLastBackupDay(day: string): void {
    this.driver.exec("INSERT OR REPLACE INTO _meta (key, value) VALUES (?, ?)", [
      LAST_BACKUP_DAY_META_KEY,
      day,
    ]);
  }

  private hasSubscribedFeeds(): boolean {
    return this.driver.exec("SELECT 1 FROM podcasts WHERE is_subscribed = 1 LIMIT 1").length > 0;
  }

  private async reconcileAlarm(forceReplace: boolean, nowMs = Date.now()): Promise<void> {
    const tripped = this.quota?.isTripped() ?? false;
    const target = nextAlarmAt({
      nowMs,
      hasSubscribedFeeds: tripped ? false : this.hasSubscribedFeeds(),
      lastBackupDay: tripped ? null : this.lastBackupDay(),
      tripped,
    });
    if (forceReplace) {
      await this.ctx.storage.setAlarm(target);
      return;
    }
    const existing = await this.ctx.storage.getAlarm();
    if (existing === null || target < existing) {
      await this.ctx.storage.setAlarm(target);
    }
  }

  override async fetch(request: Request): Promise<Response> {
    const { pathname } = new URL(request.url);
    if (request.method === "POST" && (pathname === QUOTA_TRIP_PATH || pathname === QUOTA_RESET_PATH)) {
      return super.fetch(request);
    }
    try {
      this.quota?.assertAdmitted();
      this.ensureMigrated();
      if (pathname === "/dump") return Response.json(this.space.dump());
      if (pathname.startsWith("/api/")) {
        const response = await this.spaceApi(request);
        if (
          pathname.startsWith("/api/podcasts") &&
          request.method !== "GET" &&
          response.ok &&
          !this.quota?.isTripped()
        ) {
          await this.reconcileAlarm(false);
        }
        return response;
      }
      this.syncFlags.podcastsTouched = false;
      const response = await super.fetch(request);
      if (this.syncFlags.podcastsTouched && !this.quota?.isTripped()) {
        this.syncFlags.podcastsTouched = false;
        await this.reconcileAlarm(false);
      }
      return response;
    } catch (error) {
      if (isQuotaExceededError(error)) return quotaTrippedResponse(error);
      throw error;
    }
  }

  /**
   * Conditional Durable Object Alarm:
   * - Runs every 10 minutes when subscribed podcast feeds exist; otherwise sleeps until the next daily UTC backup.
   * - If the project's quota breaker is tripped, skips DB work, marks overdue backup for post-reset, and schedules
   *   one wake shortly after 00:00 UTC.
   */
  async alarm(): Promise<void> {
    const nowMs = Date.now();
    const today = utcDay(nowMs);
    if (this.quota?.isTripped()) {
      this.quota.markSkippedBackup();
      await this.ctx.storage.setAlarm(this.quota.nextResetAt() + QUOTA_RESET_DELAY_MS);
      return;
    }

    try {
      this.ensureMigrated();
      try {
        const skipped = this.quota?.consumeSkippedBackup() ?? null;
        if (skipped !== null || this.lastBackupDay() !== today) {
          const now = new Date(nowMs);
          const key = await backup(this.space.dump(), this.env.BACKUPS, now);
          this.setLastBackupDay(today);
          console.log(`Backed up space to ${key}`);
        }
      } catch (err) {
        if (isQuotaExceededError(err)) {
          this.quota?.markSkippedBackup();
          await this.ctx.storage.setAlarm(this.quota!.nextResetAt() + QUOTA_RESET_DELAY_MS);
          return;
        }
        console.error("Daily backup alarm failed:", err);
        Sentry.captureException(err);
      }

      if (this.hasSubscribedFeeds()) {
        try {
          const res = await this.spaceApi(
            new Request("https://space/api/podcasts/poll-cron", { method: "POST" }),
          );
          if (res.status !== 501 && !res.ok && !res.headers.has("X-Quota-Tripped")) {
            const body = (await res.text()).slice(0, 200);
            console.error(`Podcast poll alarm answered ${res.status}: ${body}`);
            Sentry.captureException(new Error(`Podcast poll alarm answered ${res.status}`), {
              extra: { status: res.status, body },
            });
          }
        } catch (err) {
          if (isQuotaExceededError(err)) {
            await this.ctx.storage.setAlarm(this.quota!.nextResetAt() + QUOTA_RESET_DELAY_MS);
            return;
          }
          console.error("Podcast poll alarm failed:", err);
          Sentry.captureException(err);
        }
      }
    } finally {
      await this.reconcileAlarm(true);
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

/** Turns Sentry off if config fails to parse so `fetch` still returns the 500 naming the missing setting. */
function sentryOptions(env: Env): Sentry.CloudflareOptions {
  let sentry: Config["sentry"];
  try {
    sentry = configOf(env).sentry;
  } catch {
    return { enabled: false };
  }
  if (!sentry) return { enabled: false };
  return {
    ...sentry,
    ...SENTRY_DEFAULTS,
    integrations: withoutDedupe,
  };
}

const quotaGate = createQuotaGate({ project: "velocipod" });

const owner = (env: Env) =>
  env.SPACE.get(env.SPACE.idFromName("owner")) as unknown as {
    fetch(input: Request | string, init?: RequestInit): Promise<Response>;
  };

async function forwardToOwner(env: Env, request: Request): Promise<Response> {
  const blocked = quotaGate.check(request);
  if (blocked) return blocked;
  return quotaGate.observe(await owner(env).fetch(request));
}

async function fetch(request: Request, env: Env): Promise<Response> {
  try {
    const config = configOf(env);
    const control = await handleQuotaControl(request, {
      secret: config.quotaTripSecret,
      forward: (req) => owner(env).fetch(req),
      gate: quotaGate,
    });
    if (control) return control;
    return await handle(request, {
      config,
      report: Sentry,
      media: (req) => mediaRoute(req, env.MEDIA),
      spaceApi: (req) => forwardToOwner(env, req),
      engine(req) {
        const url = new URL(req.url);
        url.pathname = url.pathname.slice("/api".length);
        return forwardToOwner(env, new Request(url, req));
      },
    });
  } catch (error) {
    console.error(error);
    Sentry.captureException(error);
    return errorResponse(500, "Internal error");
  }
}

export const Space = Sentry.instrumentDurableObjectWithSentry(sentryOptions, OwnerSpace);
export default Sentry.withSentry(sentryOptions, { fetch } as never);
