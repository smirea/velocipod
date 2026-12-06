import { nextUtcMidnightMs, utcDay } from "sync-engine/cloudflare/quota";

export const POLL_ALARM_INTERVAL_MS = 10 * 60_000;
export const BACKUP_POST_MIDNIGHT_DELAY_MS = 5 * 60_000;
export const QUOTA_RESET_DELAY_MS = 60_000;

/**
 * Computes the next Durable Object alarm timestamp (epoch ms):
 * - When tripped: one wake shortly after UTC midnight reset.
 * - When subscribed feeds exist: 10 minutes from now (or sooner if a backup is already overdue).
 * - When zero subscribed feeds exist: backup-only wake (today if overdue, otherwise shortly after next UTC midnight).
 */
export function nextAlarmAt(params: {
  nowMs: number;
  hasSubscribedFeeds: boolean;
  lastBackupDay: string | null;
  tripped: boolean;
}): number {
  const { nowMs, hasSubscribedFeeds, lastBackupDay, tripped } = params;
  if (tripped) return nextUtcMidnightMs(nowMs) + QUOTA_RESET_DELAY_MS;
  const today = utcDay(nowMs);
  const nextBackupAt =
    lastBackupDay !== today ? nowMs + QUOTA_RESET_DELAY_MS : nextUtcMidnightMs(nowMs) + BACKUP_POST_MIDNIGHT_DELAY_MS;
  if (hasSubscribedFeeds) {
    return Math.min(nowMs + POLL_ALARM_INTERVAL_MS, nextBackupAt);
  }
  return nextBackupAt;
}
