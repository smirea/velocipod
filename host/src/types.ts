import type { MIRROR_STATUSES, SKIP_SEGMENT_KINDS } from "../../shared/db/schema";

export type MirrorStatus = (typeof MIRROR_STATUSES)[number];
export type SkipSegmentKind = (typeof SKIP_SEGMENT_KINDS)[number];

export type SkipSegment = {
  startSeconds: number;
  endSeconds: number;
  kind: SkipSegmentKind;
  confidence?: number | null;
  label?: string | null;
  enabled: boolean;
};

export type HarnessModelInfo = {
  id: string;
  label: string;
  reasoningEfforts: string[];
  defaultEffort?: string | null;
};

export type HarnessInfo = {
  id: string;
  label: string;
  available: boolean;
  detail?: string | null;
  defaultModel?: string | null;
  models: HarnessModelInfo[];
};

export type HostSettings = {
  /** `null` means Unlimited (subject to `freeSpaceFloorBytes`). */
  storageCapBytes: number | null;
  freeSpaceFloorBytes: number;
  adStrategy: "harness" | "gemini";
  harness: string;
  model: string;
  reasoningEffort: string;
  adSkippingEnabled: boolean;
};

export const DEFAULT_HOST_SETTINGS: HostSettings = {
  storageCapBytes: null,
  freeSpaceFloorBytes: 50 * 1024 * 1024 * 1024,
  adStrategy: "harness",
  harness: "grok",
  model: "grok-4.7",
  reasoningEffort: "medium",
  adSkippingEnabled: true,
};

export type PodcastOverrides = {
  adSkipping?: boolean | null;
  autoDownload?: boolean | null;
  keepLimit?: number | null;
  autoDeletePlayed?: "immediately" | "after24Hours" | "manual" | null;
  priority?: number | null;
};

export type PodcastGlobalSettings = {
  autoDownloadNewEpisodes: boolean;
  defaultKeepLimit: number;
  defaultAutoDelete: "immediately" | "after24Hours" | "manual";
};

export const DEFAULT_PODCAST_SETTINGS: PodcastGlobalSettings = {
  autoDownloadNewEpisodes: true,
  defaultKeepLimit: 3,
  defaultAutoDelete: "after24Hours",
};

export type SyncedPodcast = {
  id: string;
  title: string;
  author: string;
  isSubscribed: boolean;
  overrides: PodcastOverrides;
  createdAt: string;
};

export type SyncedEpisode = {
  id: string;
  podcastId: string;
  title: string;
  summary: string;
  publishedAt: string;
  durationSeconds: number;
  audioUrl: string;
  audioSizeBytes: number;
};

export type SyncedMediaState = {
  id: string;
  mediaKind: "audiobook" | "episode";
  positionSeconds: number;
  isFinished: boolean;
  finishedAt: string | null;
  lastHeardAt: string | null;
  isArchived: boolean;
  isManuallyAdded: boolean;
  overrides: { priority?: number | null };
  updatedAt: string;
};

export type EpisodeMirrorRecord = {
  id: string;
  status: MirrorStatus;
  audioSizeBytes: number;
  audioHash: string;
  durationSeconds: number;
  integratedLufs: number | null;
  skipSegments: SkipSegment[];
  hasTranscript: boolean;
  processedWith: string;
  processedAt: string | null;
  error: string | null;
  updatedAt: string;
};

export type HostStatusRecord = {
  id: string;
  endpointUrl: string;
  hostName: string;
  driveName: string;
  driveMounted: boolean;
  driveTotalBytes: number;
  driveFreeBytes: number;
  archiveUsedBytes: number;
  archiveEpisodeCount: number;
  queueDepth: number;
  processingEpisodeId: string | null;
  harnesses: HarnessInfo[];
  lastSeenAt: string;
  lastError: string | null;
  updatedAt: string;
};

export type CandidateAdSpan = {
  startIndex: number;
  endIndex: number;
  kind: "ad" | "sponsor";
  label?: string | null;
  confidence?: number | null;
};
