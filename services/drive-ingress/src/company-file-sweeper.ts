import { companyFileStorage, type CompanyFileStorageConfig } from "./company-file-storage.ts";

/** An upload session lives 15 minutes (0279 `upload_expires_at`); staging objects older than an hour are past it with margin. */
export const STAGING_MAX_AGE_MS = 60 * 60 * 1000;
export const STAGING_SWEEP_INTERVAL_MS = 10 * 60 * 1000;
export const DEFAULT_MAX_STAGED_SPACES = 1024;

/**
 * Bounded LRU tracker for Spaces that have received staged v2 uploads.
 * Tracks a per-space generation so sweeping an emptied Space never races with a concurrent new upload.
 */
export class BoundedStagedSpaces implements Iterable<string> {
  private readonly maxSize: number;
  private readonly spaces = new Map<string, number>();
  private seq = 0;

  constructor(maxSize = DEFAULT_MAX_STAGED_SPACES) {
    if (!Number.isSafeInteger(maxSize) || maxSize < 1) throw new Error("invalid_max_staged_spaces");
    this.maxSize = maxSize;
  }

  add(spaceId: string): this {
    this.spaces.delete(spaceId);
    while (this.spaces.size >= this.maxSize) {
      const oldest = this.spaces.keys().next().value;
      if (oldest === undefined) break;
      this.spaces.delete(oldest);
    }
    this.spaces.set(spaceId, ++this.seq);
    return this;
  }

  has(spaceId: string): boolean { return this.spaces.has(spaceId); }
  delete(spaceId: string): boolean { return this.spaces.delete(spaceId); }
  get size(): number { return this.spaces.size; }
  [Symbol.iterator](): IterableIterator<string> { return this.spaces.keys(); }

  snapshot(): Array<[string, number]> { return [...this.spaces.entries()]; }

  deleteIfUnchanged(spaceId: string, expectedGeneration: number): boolean {
    if (this.spaces.get(spaceId) !== expectedGeneration) return false;
    return this.spaces.delete(spaceId);
  }
}

export interface StagingSweeperOptions {
  storage: CompanyFileStorageConfig;
  /** Spaces v2 uploads have staged into since this process started (the broker fills it). */
  spaces: Iterable<string>;
  maxAgeMs?: number;
  storageFactory?: typeof companyFileStorage;
  now?: () => number;
  log?: (line: string) => void;
}

/**
 * One pass over every known Space: delete staging objects past the session TTL. It never touches a final object: the
 * `atum_drive_ingress` role has no function that lists files still `uploading`, and settle/check refuse an expired
 * session, so a final object whose settle never landed cannot be verified or settled from here (see the session log).
 * A failure in one Space does not stop the others; the next pass retries.
 * Spaces confirmed to have no remaining staging objects are evicted from `spaces` when mutable.
 */
export async function sweepStagingOnce(options: StagingSweeperOptions): Promise<number> {
  const log = options.log ?? (line => console.warn(line));
  const bounded = options.spaces instanceof BoundedStagedSpaces ? options.spaces : null;
  const plainSet = !bounded && options.spaces instanceof Set ? options.spaces : null;
  const entries: Array<[string, number]> = bounded
    ? bounded.snapshot()
    : [...options.spaces].map(spaceId => [spaceId, 0]);
  if (entries.length === 0) return 0;
  let deleted = 0;
  let storage: Awaited<ReturnType<typeof companyFileStorage>>;
  try { storage = await (options.storageFactory ?? companyFileStorage)(options.storage); }
  catch { log("company_file_staging_sweep result=unavailable"); return 0; }
  for (const [spaceId, generation] of entries) {
    try {
      const onEmpty = bounded
        ? () => { bounded.deleteIfUnchanged(spaceId, generation); }
        : plainSet
          ? () => { plainSet.delete(spaceId); }
          : undefined;
      deleted += await storage.sweepStaging(spaceId, options.maxAgeMs ?? STAGING_MAX_AGE_MS, (options.now ?? Date.now)(), onEmpty);
    }
    catch { log("company_file_staging_sweep result=space_failed"); }
  }
  if (deleted > 0) log(`company_file_staging_sweep deleted=${deleted}`);
  return deleted;
}

/** Runs `sweepStagingOnce` on a timer that never keeps the process alive and never overlaps itself. */
export function startStagingSweeper(options: StagingSweeperOptions, intervalMs = STAGING_SWEEP_INTERVAL_MS) {
  let running = false;
  const timer = setInterval(() => {
    if (running) return;
    running = true;
    void sweepStagingOnce(options).finally(() => { running = false; });
  }, intervalMs);
  timer.unref();
  return { stop: () => clearInterval(timer) };
}
