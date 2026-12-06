import type { SpaceOptions } from "sync-engine/core";

export const REQUIRED_IN_PRODUCTION = ["OWNER_TOKEN", "SENTRY_DSN"] as const;
export const OPTIONAL_WORKER_SECRETS = [
  "GITHUB_TOKEN",
  "QUOTA_REVIEW_WEBHOOK_URL",
  "QUOTA_REVIEW_HMAC_SECRET",
  "QUOTA_TRIP_SECRET",
] as const;

export const DEV_OWNER_TOKEN = "insecure-local-dev-owner-token";

const SPACE_SETTINGS = {
  SYNC_PAGE_SIZE: "pageSize",
  SYNC_RETENTION_MS: "retention",
  SYNC_COMPACT_EVERY_MS: "compactEvery",
} as const satisfies Record<string, keyof SpaceOptions>;

type Environment = "development" | "production";
type SpaceSetting = keyof typeof SPACE_SETTINGS;
type TextSetting =
  | "APP_ENV"
  | (typeof REQUIRED_IN_PRODUCTION)[number]
  | (typeof OPTIONAL_WORKER_SECRETS)[number];

export type Settings = Partial<Record<TextSetting, string> & Record<SpaceSetting, string | number>>;

/** Sentry project `velocipod-worker`, reported under the server's own environment. Null turns reporting off. */
export type SentryTarget = { dsn: string; environment: Environment };

export type Config = {
  environment: Environment;
  ownerToken: string;
  sentry: SentryTarget | null;
  githubToken: string | null;
  quotaWebhook: { url: string; secret: string } | null;
  quotaTripSecret: string | null;
  space: SpaceOptions;
};

const DSN = /^https:\/\/[0-9a-f]+@[^/@\s]+\/\d+$/;

export function parseConfig(settings: Settings): Config {
  const read = (key: TextSetting) => settings[key]?.trim() || undefined;
  const environment = read("APP_ENV") ?? "development";
  if (environment !== "development" && environment !== "production") {
    throw new Error(`APP_ENV must be development or production, not "${environment}"`);
  }
  if (environment === "production") {
    const missing = REQUIRED_IN_PRODUCTION.filter((key) => !read(key));
    if (missing.length) throw new Error(`Missing production settings: ${missing.join(", ")}`);
    if (read("OWNER_TOKEN") === DEV_OWNER_TOKEN)
      throw new Error("OWNER_TOKEN cannot be the local development token in production");
  }
  const dsn = read("SENTRY_DSN");
  if (environment === "production" && dsn && !DSN.test(dsn)) {
    throw new Error("SENTRY_DSN is not a Sentry DSN (https://<key>@<host>/<project>)");
  }
  const set = (Object.keys(SPACE_SETTINGS) as SpaceSetting[]).filter((name) =>
    String(settings[name] ?? "").trim(),
  );
  if (environment === "production" && set.length) {
    throw new Error(`Space settings are development only: ${set.join(", ")}`);
  }
  const space: SpaceOptions = {};
  for (const name of set) {
    const value = Number(settings[name]);
    if (!Number.isSafeInteger(value) || value < 0)
      throw new Error(`${name} must be a non-negative integer`);
    space[SPACE_SETTINGS[name]] = value;
  }
  const webhookUrl = read("QUOTA_REVIEW_WEBHOOK_URL");
  const webhookSecret = read("QUOTA_REVIEW_HMAC_SECRET");
  if ((webhookUrl && !webhookSecret) || (!webhookUrl && webhookSecret)) {
    throw new Error(
      "QUOTA_REVIEW_WEBHOOK_URL and QUOTA_REVIEW_HMAC_SECRET must either both be set or both be unset",
    );
  }
  return {
    environment,
    ownerToken: read("OWNER_TOKEN") ?? DEV_OWNER_TOKEN,
    sentry: environment === "production" && dsn ? { dsn, environment } : null,
    githubToken: read("GITHUB_TOKEN") ?? null,
    quotaWebhook: webhookUrl && webhookSecret ? { url: webhookUrl, secret: webhookSecret } : null,
    quotaTripSecret: read("QUOTA_TRIP_SECRET") ?? null,
    space,
  };
}
