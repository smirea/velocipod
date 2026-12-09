import { describe, expect, test } from "bun:test";
import { planHostArchive, planPendingMirrorSync } from "./storage";
import {
  DEFAULT_HOST_SETTINGS,
  DEFAULT_PODCAST_SETTINGS,
  type EpisodeMirrorRecord,
  type SyncedEpisode,
  type SyncedMediaState,
  type SyncedPodcast,
} from "./types";

const NOW = new Date("2026-12-04T12:00:00Z");
const MB = 1024 * 1024;

function podcast(id: string, overrides: SyncedPodcast["overrides"] = {}, subscribed = true): SyncedPodcast {
  return {
    id,
    title: `Show ${id}`,
    author: "Host",
    isSubscribed: subscribed,
    overrides,
    createdAt: "2026-01-01T00:00:00Z",
  };
}

function episode(id: string, podcastId: string, publishedAt: string, sizeBytes = 50 * MB): SyncedEpisode {
  return {
    id,
    podcastId,
    title: `Ep ${id}`,
    summary: "",
    publishedAt,
    durationSeconds: 1800,
    audioUrl: `https://cdn.example.com/${id}.mp3`,
    audioSizeBytes: sizeBytes,
  };
}

function readyMirror(id: string, sizeBytes = 50 * MB): EpisodeMirrorRecord {
  return {
    id,
    status: "ready",
    audioSizeBytes: sizeBytes,
    audioHash: `hash-${id}`,
    durationSeconds: 1800,
    integratedLufs: -16,
    skipSegments: [],
    hasTranscript: true,
    processedWith: "grok/grok-4.7/medium",
    processedAt: "2026-12-01T00:00:00Z",
    error: null,
    updatedAt: "2026-12-01T00:00:00Z",
  };
}

function state(id: string, patch: Partial<SyncedMediaState>): SyncedMediaState {
  return {
    id,
    mediaKind: "episode",
    positionSeconds: 0,
    isFinished: false,
    finishedAt: null,
    lastHeardAt: null,
    isArchived: false,
    isManuallyAdded: false,
    overrides: {},
    updatedAt: "2026-12-01T00:00:00Z",
    ...patch,
  };
}

describe("planHostArchive", () => {
  test("evicts oldest finished episodes before unplayed ones when over the external drive cap", () => {
    const show = podcast("show-1");
    const epOldFinished = episode("ep-old", "show-1", "2026-11-01T00:00:00Z", 60 * MB);
    const epNewFinished = episode("ep-new", "show-1", "2026-11-20T00:00:00Z", 60 * MB);
    const epUnplayed = episode("ep-unplayed", "show-1", "2026-12-01T00:00:00Z", 60 * MB);

    const plan = planHostArchive({
      podcasts: [show],
      episodes: [epOldFinished, epNewFinished, epUnplayed],
      states: new Map([
        ["ep-old", state("ep-old", { isFinished: true, finishedAt: "2026-11-02T00:00:00Z" })],
        ["ep-new", state("ep-new", { isFinished: true, finishedAt: "2026-11-21T00:00:00Z" })],
      ]),
      queueItemIds: [],
      mirrors: new Map([
        ["ep-old", readyMirror("ep-old", 60 * MB)],
        ["ep-new", readyMirror("ep-new", 60 * MB)],
        ["ep-unplayed", readyMirror("ep-unplayed", 60 * MB)],
      ]),
      failedRetries: new Map(),
      requestedIds: new Set(),
      podcastSettings: DEFAULT_PODCAST_SETTINGS,
      hostSettings: { ...DEFAULT_HOST_SETTINGS, storageCapBytes: 120 * MB, freeSpaceFloorBytes: 0 },
      archiveUsedBytes: 180 * MB,
      driveFreeBytes: 500 * MB,
      now: NOW,
    });

    expect(plan.toEvict).toEqual(["ep-old"]);
    expect(plan.toProcess).toEqual([]);
  });

  test("never evicts queued or in-progress episodes to make room for new downloads", () => {
    const show = podcast("show-1");
    const epQueued = episode("ep-queued", "show-1", "2026-11-01T00:00:00Z", 80 * MB);
    const epInProgress = episode("ep-progress", "show-1", "2026-11-02T00:00:00Z", 80 * MB);
    const epBrandNew = episode("ep-fresh", "show-1", "2026-12-04T00:00:00Z", 80 * MB);

    const plan = planHostArchive({
      podcasts: [show],
      episodes: [epQueued, epInProgress, epBrandNew],
      states: new Map([
        ["ep-progress", state("ep-progress", { positionSeconds: 120, lastHeardAt: "2026-12-03T00:00:00Z" })],
      ]),
      queueItemIds: ["ep-queued"],
      mirrors: new Map([
        ["ep-queued", readyMirror("ep-queued", 80 * MB)],
        ["ep-progress", readyMirror("ep-progress", 80 * MB)],
      ]),
      failedRetries: new Map(),
      requestedIds: new Set(),
      podcastSettings: DEFAULT_PODCAST_SETTINGS,
      hostSettings: { ...DEFAULT_HOST_SETTINGS, storageCapBytes: 160 * MB, freeSpaceFloorBytes: 0 },
      archiveUsedBytes: 160 * MB,
      driveFreeBytes: 500 * MB,
      now: NOW,
    });

    expect(plan.toEvict).toEqual([]);
    expect(plan.toProcess).toEqual([]);
  });

  test("honors the free-space floor even when the drive cap is unlimited", () => {
    const show = podcast("show-1");
    const epNew = episode("ep-fresh", "show-1", "2026-12-04T00:00:00Z", 100 * MB);

    const plan = planHostArchive({
      podcasts: [show],
      episodes: [epNew],
      states: new Map(),
      queueItemIds: [],
      mirrors: new Map(),
      failedRetries: new Map(),
      requestedIds: new Set(),
      podcastSettings: DEFAULT_PODCAST_SETTINGS,
      hostSettings: { ...DEFAULT_HOST_SETTINGS, storageCapBytes: null, freeSpaceFloorBytes: 500 * MB },
      archiveUsedBytes: 0,
      driveFreeBytes: 450 * MB,
      now: NOW,
    });

    expect(plan.toProcess).toEqual([]);
  });

  test("marks queued tail episodes pending and clears stale pending rows that leave the plan", () => {
    const mirrors = new Map<string, EpisodeMirrorRecord>([
      ["ep-2", { ...readyMirror("ep-2", 0), status: "pending", processedAt: null }],
      ["ep-stale-fresh", { ...readyMirror("ep-stale-fresh", 0), status: "pending", processedAt: null }],
      ["ep-stale-evicted", { ...readyMirror("ep-stale-evicted", 0), status: "pending", processedAt: "2026-12-01T00:00:00Z" }],
      ["ep-3", { ...readyMirror("ep-3", 0), status: "failed", error: "Timeout", processedAt: null }],
    ]);

    const sync = planPendingMirrorSync(["ep-1", "ep-2", "ep-3"], null, mirrors);

    expect(sync.toMarkPending).toEqual(["ep-3"]);
    expect(sync.toDeletePending).toEqual(["ep-stale-fresh"]);
    expect(sync.toEvictPending).toEqual(["ep-stale-evicted"]);
  });

  test("skips archiving shows with ad skipping disabled and still archives shows overridden on when global ad skipping is off", () => {
    const showInherit = podcast("show-inherit");
    const showOff = podcast("show-off", { adSkipping: false });
    const showOn = podcast("show-on", { adSkipping: true });

    const epInherit = episode("ep-inherit", "show-inherit", "2026-12-04T00:00:00Z");
    const epOffAuto = episode("ep-off-auto", "show-off", "2026-12-04T00:00:00Z");
    const epOffQueued = episode("ep-off-queued", "show-off", "2026-12-03T00:00:00Z");
    const epOffRequested = episode("ep-off-requested", "show-off", "2026-12-02T00:00:00Z");
    const epOn = episode("ep-on", "show-on", "2026-12-04T00:00:00Z");

    const planGlobalOn = planHostArchive({
      podcasts: [showInherit, showOff, showOn],
      episodes: [epInherit, epOffAuto, epOffQueued, epOffRequested, epOn],
      states: new Map([
        ["ep-off-auto", state("ep-off-auto", { positionSeconds: 120 })],
      ]),
      queueItemIds: ["ep-off-queued"],
      mirrors: new Map(),
      failedRetries: new Map(),
      requestedIds: new Set(["ep-off-requested"]),
      podcastSettings: DEFAULT_PODCAST_SETTINGS,
      hostSettings: { ...DEFAULT_HOST_SETTINGS, adSkippingEnabled: true, freeSpaceFloorBytes: 0 },
      archiveUsedBytes: 0,
      driveFreeBytes: 2000 * MB,
      now: NOW,
    });

    expect(new Set(planGlobalOn.toProcess)).toEqual(new Set(["ep-inherit", "ep-on", "ep-off-requested"]));

    const planGlobalOff = planHostArchive({
      podcasts: [showInherit, showOff, showOn],
      episodes: [epInherit, epOffAuto, epOn],
      states: new Map([
        ["ep-inherit", state("ep-inherit", { isManuallyAdded: true })],
      ]),
      queueItemIds: ["ep-inherit"],
      mirrors: new Map(),
      failedRetries: new Map(),
      requestedIds: new Set(),
      podcastSettings: DEFAULT_PODCAST_SETTINGS,
      hostSettings: { ...DEFAULT_HOST_SETTINGS, adSkippingEnabled: false, freeSpaceFloorBytes: 0 },
      archiveUsedBytes: 0,
      driveFreeBytes: 2000 * MB,
      now: NOW,
    });

    expect(planGlobalOff.toProcess).toEqual(["ep-on"]);
  });
});
