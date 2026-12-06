import { describe, expect, test } from "bun:test";
import {
  BACKUP_POST_MIDNIGHT_DELAY_MS,
  nextAlarmAt,
  POLL_ALARM_INTERVAL_MS,
  QUOTA_RESET_DELAY_MS,
} from "./alarm";

describe("nextAlarmAt", () => {
  const midday = Date.UTC(2026, 11, 6, 12, 0, 0);
  const nextMidnight = Date.UTC(2026, 11, 7, 0, 0, 0);

  test("with zero subscribed feeds and backup already done today, sleeps until next UTC day backup", () => {
    expect(
      nextAlarmAt({
        nowMs: midday,
        hasSubscribedFeeds: false,
        lastBackupDay: "2026-12-06",
        tripped: false,
      }),
    ).toBe(nextMidnight + BACKUP_POST_MIDNIGHT_DELAY_MS);
  });

  test("with subscribed feeds and backup already done today, polls every 10 minutes", () => {
    expect(
      nextAlarmAt({
        nowMs: midday,
        hasSubscribedFeeds: true,
        lastBackupDay: "2026-12-06",
        tripped: false,
      }),
    ).toBe(midday + POLL_ALARM_INTERVAL_MS);
  });

  test("when daily backup is overdue, wakes soon regardless of feed count", () => {
    expect(
      nextAlarmAt({
        nowMs: midday,
        hasSubscribedFeeds: false,
        lastBackupDay: "2026-12-05",
        tripped: false,
      }),
    ).toBe(midday + QUOTA_RESET_DELAY_MS);
  });

  test("when quota is tripped, defers wake until shortly after UTC midnight reset", () => {
    expect(
      nextAlarmAt({
        nowMs: midday,
        hasSubscribedFeeds: true,
        lastBackupDay: "2026-12-05",
        tripped: true,
      }),
    ).toBe(nextMidnight + QUOTA_RESET_DELAY_MS);
  });
});
