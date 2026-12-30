import {
  companyBrainRpc, documentPath, manifestFile, MAX_FILE, UUID,
  type BrainFile, type CompanyBrainConfig, type ScanClaim,
} from "./company-brain-rpc.ts";
import { companyFileStorage } from "./company-file-storage.ts";

type Shared = Awaited<ReturnType<typeof companyFileStorage>>["shared"];
type Item = Awaited<ReturnType<Shared["list"]>>[number];
type Candidate = Omit<BrainFile, "sha256">;
type Gone = { resource: string; reason: "left_shared" | "ineligible" };
type Memo = Map<string, { etag: string; size: number }>;
const uuid = new RegExp(`^${UUID}$`);
const SCAN_CONCURRENCY = 5;
const eligible = (item: Item, path: string) => item.type === 1 && item.size <= MAX_FILE && documentPath(path);

async function runBounded<T, R>(
  items: readonly T[],
  width: number,
  work: (item: T, index: number) => Promise<R>,
): Promise<R[]> {
  if (items.length === 0) return [];
  const results = new Array<R>(items.length);
  let next = 0;
  let failure: { error: unknown } | undefined;
  await Promise.all(Array.from({ length: Math.min(width, items.length) }, async () => {
    while (!failure && next < items.length) {
      const index = next++;
      try {
        results[index] = await work(items[index]!, index);
      } catch (error) {
        failure ??= { error };
      }
    }
  }));
  if (failure) throw failure.error;
  return results;
}

async function inventory(shared: Shared, space: string, signal?: AbortSignal) {
  if ((await shared.stat(space, ""))?.type !== 2) throw Error("shared_unavailable");
  const listed = new Map<string, { path: string; item: Item }>();
  const paths = new Set<string>();
  const candidates: Candidate[] = [];
  let level = [""];
  let depth = 1;
  while (level.length > 0) {
    if (signal?.aborted) throw Error("scan_aborted");
    // Count responses as they arrive. Waiting for the entire level before
    // enforcing the cap can retain thousands of oversized sibling listings.
    let remaining = 5000 - listed.size;
    const listings = await runBounded(level, SCAN_CONCURRENCY, async parent => {
      if (signal?.aborted) throw Error("scan_aborted");
      const children = await shared.list(space, parent);
      remaining -= children.length;
      if (remaining < 0 || depth > 8 && children.length) throw Error("over_capacity");
      return children;
    });
    const nextLevel: string[] = [];
    for (let i = 0; i < level.length; i++) {
      const parent = level[i]!;
      const children = listings[i]!;
      for (const item of children) {
        const resource = item.id.opaque;
        const path = parent ? `${parent}/${item.name}` : item.name;
        if (!item.name || item.name.includes("/") || item.name === "." || item.name === ".."
          || listed.has(resource) || paths.has(path)) throw Error("ambiguous_listing");
        listed.set(resource, { path, item });
        paths.add(path);
        if (item.type === 2) nextLevel.push(path);
        if (eligible(item, path)) {
          if (!item.etag || item.etag.length > 256) throw Error("invalid_etag");
          candidates.push({ resource, path, etag: item.etag, size: item.size });
          if (candidates.length > 1000) throw Error("over_capacity");
        }
      }
    }
    level = nextLevel;
    depth++;
  }
  return { listed, candidates };
}

async function reconcile(shared: Shared, claim: ScanClaim, snapshot: Awaited<ReturnType<typeof inventory>>,
  memo: Memo, signal: AbortSignal) {
  const { spaceId, files } = claim;
  const previous = new Map(files.map(file => [file.resource, file]));
  const entries: BrainFile[] = [];
  const gone: Gone[] = [];
  let more = false;
  // Finish every potentially restrictive decision before spending the remaining
  // lease on first imports. Absence from ListContainer alone proves nothing.
  const statChecks: Array<
    | { resource: string; path: string; reason: "left_shared" }
    | { resource: string; found: { path: string; item: Item }; reason: "ineligible" }
  > = [];
  for (const { resource, path } of files) {
    const found = snapshot.listed.get(resource);
    if (!found) statChecks.push({ resource, path, reason: "left_shared" });
    else if (!eligible(found.item, found.path)) statChecks.push({ resource, found, reason: "ineligible" });
  }
  const statGone = await runBounded(statChecks, SCAN_CONCURRENCY, async check => {
    if (check.reason === "left_shared") {
      const current = await shared.stat(spaceId, check.path);
      if (current !== null && (!current.id.opaque || current.id.opaque === check.resource)) throw Error("ambiguous_stat");
      return { resource: check.resource, reason: "left_shared" as const };
    }
    const current = await shared.stat(spaceId, check.found.path);
    if (!current || current.id.opaque !== check.resource || current.type !== check.found.item.type
      || current.etag !== check.found.item.etag || current.size !== check.found.item.size) throw Error("ambiguous_stat");
    return { resource: check.resource, reason: "ineligible" as const };
  });
  gone.push(...statGone);

  // Preserve previous-first priority ordering: resolve all existing files before
  // spending any lease time on first imports.
  const previousCandidates: Candidate[] = [];
  const newCandidates: Candidate[] = [];
  for (const file of snapshot.candidates) {
    if (previous.has(file.resource)) previousCandidates.push(file);
    else newCandidates.push(file);
  }

  const changedPrevious: Array<{ index: number; file: Candidate; key: string }> = [];
  for (let i = 0; i < previousCandidates.length; i++) {
    const file = previousCandidates[i]!;
    const old = previous.get(file.resource)!;
    if (old.etag === file.etag && old.size === file.size) continue;
    const key = JSON.stringify([claim.company, claim.bindingGeneration, spaceId, file.resource]);
    memo.delete(key);
    changedPrevious.push({ index: i, file, key });
  }
  const previousDigests = new Map<number, Awaited<ReturnType<Shared["hashAt"]>>>();
  if (changedPrevious.length > 0) {
    const hashed = await runBounded(changedPrevious, SCAN_CONCURRENCY, item =>
      shared.hashAt(spaceId, item.file.path, item.file));
    for (let i = 0; i < changedPrevious.length; i++) {
      previousDigests.set(changedPrevious[i]!.index, hashed[i]!);
    }
  }
  for (let i = 0; i < previousCandidates.length; i++) {
    const file = previousCandidates[i]!;
    const old = previous.get(file.resource)!;
    if (old.etag === file.etag && old.size === file.size) {
      entries.push({ ...file, sha256: old.sha256 });
      continue;
    }
    const digest = previousDigests.get(i)!;
    if (digest.text) entries.push({ ...file, sha256: digest.sha256 });
    else {
      const key = JSON.stringify([claim.company, claim.bindingGeneration, spaceId, file.resource]);
      if (memo.size >= 5000) memo.delete(memo.keys().next().value!);
      memo.set(key, { etag: file.etag, size: file.size });
      gone.push({ resource: file.resource, reason: "ineligible" });
    }
  }

  const newToHash: Array<{ file: Candidate; key: string }> = [];
  for (const file of newCandidates) {
    const key = JSON.stringify([claim.company, claim.bindingGeneration, spaceId, file.resource]);
    const skip = memo.get(key);
    // A memo can only avoid a first import. It can never withdraw a current row.
    if (skip?.etag === file.etag && skip.size === file.size) continue;
    memo.delete(key);
    newToHash.push({ file, key });
  }
  const newOutcomes = new Array<
    { ok: true; digest: Awaited<ReturnType<Shared["hashAt"]>> } | { ok: false } | undefined
  >(newToHash.length);
  if (newToHash.length > 0) {
    let nextNew = 0;
    await Promise.all(Array.from({ length: Math.min(SCAN_CONCURRENCY, newToHash.length) }, async () => {
      while (nextNew < newToHash.length) {
        if (signal.aborted) { more = true; break; }
        const idx = nextNew++;
        const { file } = newToHash[idx]!;
        try {
          newOutcomes[idx] = { ok: true, digest: await shared.hashAt(spaceId, file.path, file) };
        } catch {
          newOutcomes[idx] = { ok: false };
        }
      }
    }));
  }
  for (let i = 0; i < newToHash.length; i++) {
    const outcome = newOutcomes[i];
    if (!outcome || !outcome.ok) {
      more = true;
      continue;
    }
    const { file, key } = newToHash[i]!;
    if (outcome.digest.text) entries.push({ ...file, sha256: outcome.digest.sha256 });
    else {
      if (memo.size >= 5000) memo.delete(memo.keys().next().value!);
      memo.set(key, { etag: file.etag, size: file.size });
    }
  }
  return { p_complete: true, p_entries: entries, p_gone: gone, p_more: more, p_error: null };
}

function incomplete(error: unknown, signal: AbortSignal) {
  const over = error instanceof Error && error.message === "over_capacity";
  return { p_complete: false, p_entries: [], p_gone: [], p_more: false,
    p_error: over ? "over_capacity" : signal.aborted ? "scan_timeout" : "scan_incomplete" };
}

export function companyBrainScan(config: CompanyBrainConfig, request = fetch, openStorage = companyFileStorage) {
  const rpc = companyBrainRpc(config, request);
  const memo: Memo = new Map();
  return async () => {
    // Keep room inside 75 s for the last guard and observe (7 s each).
    const deadline = AbortSignal.timeout(75_000);
    const work = AbortSignal.any([deadline, AbortSignal.timeout(60_000)]);
    const claim = await rpc("scan_claim", {}, work);
    if (claim === null) return "idle" as const;
    if (!uuid.test(claim.company) || !uuid.test(claim.claim) || claim.leaseSeconds !== 90
      || !Number.isSafeInteger(claim.bindingGeneration) || claim.bindingGeneration < 1
      || !Number.isSafeInteger(claim.baseManifest) || claim.baseManifest < 0
      || typeof claim.spaceId !== "string" || !claim.spaceId || !Array.isArray(claim.files)
      || claim.files.length > 1000 || !claim.files.every(manifestFile)
      || new Set(claim.files.map(file => file.resource)).size !== claim.files.length)
      throw Error("brain_scan_invalid");
    const args = { p_company: claim.company, p_claim: claim.claim };
    const guard = async () => {
      const current = await rpc("scan_guard", args, deadline);
      if (current?.bindingGeneration !== claim.bindingGeneration || current.spaceId !== claim.spaceId
        || current.baseManifest !== claim.baseManifest || !Number.isFinite(current.leaseRemainingMs)
        || current.leaseRemainingMs <= 0) throw Error("brain_scan_superseded");
    };
    try {
      // Only Drive errors are incomplete observations. A failed authority
      // check ends the pass, even if a second request might succeed.
      const listing = await openStorage(config.storage, work)
        .then(async ({ shared }) => ({ shared, snapshot: await inventory(shared, claim.spaceId, work) }))
        .catch(error => incomplete(error, work));
      let result;
      if ("snapshot" in listing) {
        await guard();
        result = await reconcile(listing.shared, claim, listing.snapshot, memo, work)
          .catch(error => incomplete(error, work));
      } else result = listing;
      await guard();
      // SQL consumes exactly once and uses its original claim time for freshness.
      // Even a lost response must not trigger a second submission.
      const receipt = await rpc("manifest_observe", { ...args, ...result }, deadline);
      if (receipt?.accepted !== true) throw Error("brain_scan_unaccepted");
    } catch (error) {
      if (!(error instanceof Error) || error.message !== "brain_scan_superseded") throw error;
      console.warn("company_brain_scan_superseded");
    }
  };
}

export function startCompanyBrainScan(scan: () => Promise<void | "idle">) {
  let running = false;
  let emptyPolls = 0;
  let skipTicks = 0;
  const timer = setInterval(() => {
    if (running) return;
    if (skipTicks > 0) { skipTicks--; return; }
    running = true;
    // Allow a full normal 30-second scan cycle before polling an idle queue
    // every 15 seconds. A claim or error restores the next five-second tick.
    void scan().then(result => {
      emptyPolls = result === "idle" ? Math.min(7, emptyPolls + 1) : 0;
      if (emptyPolls === 7) skipTicks = 2;
    }).catch(() => {
      emptyPolls = 0;
      console.warn("company_brain_scan_unavailable");
    }).finally(() => { running = false; });
  }, 5000);
  timer.unref();
  return { stop: () => clearInterval(timer) };
}
