// Native OS atomic file locking (O_CREAT|O_EXCL|O_NOFOLLOW + stale-PID CAS recovery).
// Eliminates per-lock python3 subprocess spawns while preserving multi-process mutual
// exclusion, SIGKILL crash recovery, symlink/hardlink rejection, and read-only
// cross-UID probing.
//
// The lock is host-local, like the kernel flock it replaces: liveness is decided by the
// holder's PID on this kernel, never by its recorded hostname (macOS renames hosts with the
// network, and a crashed holder under a stale name must not pin the lock forever). PID reuse
// is detected without clocks or subprocesses: on Linux the record carries the kernel boot_id
// and the holder's /proc starttime, and in every OS a record naming this very PID is live only
// while this process still tracks its nonce.
import { randomUUID } from 'node:crypto';
import { constants, readFileSync } from 'node:fs';
import { lstat, mkdir, open, realpath, unlink } from 'node:fs/promises';
import { hostname } from 'node:os';
import { dirname, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { threadId } from 'node:worker_threads';
import { OwnerLockHeld, processAlive } from '../../local-brain/src/owner-lock.mjs';

const WRITE_SETTLE_RETRIES = 10;
const WRITE_SETTLE_DELAY_MS = 5;
const RECENT_EMPTY_MS = 2_000;
const RECOVER_STALE_EMPTY_MS = 5_000;
const MAX_ACQUIRE_ATTEMPTS = 8;

function readBootId() {
  try {
    const value = readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim().toLowerCase();
    return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u.test(value) ? value : null;
  } catch {
    return null;
  }
}

// Constant for the life of the kernel, so for the life of this process. null off Linux.
const BOOT_ID = readBootId();

/** Linux /proc/<pid>/stat field 22 (starttime, clock ticks since boot); null when unreadable. */
function readProcessStart(pid) {
  if (BOOT_ID === null) return null;
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
    // comm (field 2) may contain spaces and parentheses; fields resume after the LAST ')'.
    const fields = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
    const start = fields[19];
    return typeof start === 'string' && /^\d{1,20}$/u.test(start) ? start : null;
  } catch {
    return null;
  }
}

const SELF_START = readProcessStart(process.pid);

function processIdentity() {
  return {
    pid: process.pid,
    threadId,
    ...(BOOT_ID === null ? {} : { bootId: BOOT_ID }),
    ...(SELF_START === null ? {} : { procStart: SELF_START }),
  };
}

// Nonces of lock and recovery-guard records this thread has written and not yet removed.
// Added BEFORE the record bytes exist and dropped only AFTER the file is unlinked, so a
// same-thread contender can never treat a live record carrying our own PID as stale.
const liveNonces = new Set();

function parseHolder(raw) {
  const trimmed = String(raw ?? '').trim();
  if (!trimmed) return null;
  try {
    const parsed = JSON.parse(trimmed);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function makeLockHeldError(code, holder) {
  if (code === 'owner_lock_held') {
    return new OwnerLockHeld(holder);
  }
  const error = Error(code);
  error.code = code;
  error.holder = holder;
  return error;
}

/** The lock name kept being replaced faster than it could be read: contended, never stale. */
class LockChurn extends Error {
  constructor() {
    super('lock_churn');
    this.code = 'LOCK_CHURN';
  }
}

const isChurn = error => error instanceof LockChurn;

function isHolderLive(holder) {
  if (!holder) return true; // unreadable/corrupt: fail closed, never steal blindly
  if (!Number.isSafeInteger(holder.pid) || holder.pid <= 0) return true;
  // A record from an earlier boot of this kernel cannot have a live holder.
  if (BOOT_ID !== null && typeof holder.bootId === 'string' && holder.bootId !== BOOT_ID) return false;
  // Our own PID and thread: live exactly while this thread still owns that nonce; otherwise it
  // is a remnant of a previous incarnation that received the same PID. Another worker thread
  // (its own module instance and nonce set) falls through to the conservative kill(0) verdict.
  if (holder.pid === process.pid && holder.threadId === threadId) {
    return typeof holder.nonce === 'string' && liveNonces.has(holder.nonce);
  }
  if (!processAlive(holder.pid)) return false;
  if (BOOT_ID !== null && holder.bootId === BOOT_ID && typeof holder.procStart === 'string') {
    const current = readProcessStart(holder.pid);
    // Unreadable (hidepid/ProtectProc, or exited meanwhile): keep the kill(0) verdict.
    if (current !== null && current !== holder.procStart) return false; // PID reused
  }
  return true;
}

async function assertRealParentDir(lockFile, { create = false } = {}) {
  const resolved = resolve(lockFile);
  const parent = dirname(resolved);
  if (create) {
    await mkdir(parent, { recursive: true, mode: 0o700 });
  }
  const parentReal = await realpath(parent);
  if (parentReal !== parent) {
    throw Error('stage_path_escape_rejected');
  }
  return resolved;
}

async function readExistingLock(resolved, { requireOwnUid = false } = {}) {
  for (let attempt = 0; attempt <= WRITE_SETTLE_RETRIES; attempt += 1) {
    let file;
    try {
      const named = await lstat(resolved);
      // On macOS an unlink racing lstat can already report zero links,
      // just as fstat can below. Treat it as held and never open that name.
      if (named.isFile() && named.nlink === 0 && (!requireOwnUid || named.uid === process.getuid())) {
        throw new LockChurn();
      }
      if (!named.isFile() || named.nlink !== 1 || (requireOwnUid && named.uid !== process.getuid())) {
        throw Error('stage_path_escape_rejected');
      }
      file = await open(resolved, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      const stat = await file.stat();
      if (stat.nlink === 0 || stat.dev !== named.dev || stat.ino !== named.ino) {
        // Ordinary lock churn, not an escape: between lstat() and open() the holder released
        // (unlinked) and a contender published a fresh lock at the same name. Re-read.
        if (attempt < WRITE_SETTLE_RETRIES) {
          await file.close();
          file = undefined;
          await delay(WRITE_SETTLE_DELAY_MS);
          continue;
        }
        throw new LockChurn();
      }
      if (!stat.isFile() || stat.nlink !== 1 || (requireOwnUid && stat.uid !== process.getuid())) {
        throw Error('stage_path_escape_rejected');
      }
      const buffer = Buffer.alloc(4096);
      const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
      const raw = buffer.toString('utf8', 0, bytesRead);
      const holder = parseHolder(raw);
      if (holder !== null) {
        return { holder, stat };
      }
      // A contender that just won O_CREAT|O_EXCL may still be flushing its JSON bytes.
      const ageMs = Date.now() - stat.mtimeMs;
      if (attempt < WRITE_SETTLE_RETRIES && ageMs < RECENT_EMPTY_MS) {
        await file.close();
        file = undefined;
        await delay(WRITE_SETTLE_DELAY_MS);
        continue;
      }
      return { holder: null, stat };
    } catch (error) {
      if (error.code === 'ENOENT') return null;
      if (['ELOOP', 'EMLINK', 'EISDIR'].includes(error.code)) {
        throw Error('stage_path_escape_rejected');
      }
      throw error;
    } finally {
      await file?.close();
    }
  }
  return null;
}

async function tryBreakStaleRecoveryGuard(recoverPath) {
  const existing = await readExistingLock(recoverPath, { requireOwnUid: true }).catch(() => null);
  if (!existing) return;
  const stale = existing.holder
    ? !isHolderLive(existing.holder)
    : (Date.now() - existing.stat.mtimeMs) > RECOVER_STALE_EMPTY_MS;
  if (!stale) return;
  await unlink(recoverPath).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
}

async function tryEvictStaleLock(resolved, staleHolder, staleStat) {
  const recoverPath = `${resolved}.recover`;
  let guardFile;
  try {
    guardFile = await open(
      recoverPath,
      constants.O_CREAT | constants.O_EXCL | constants.O_RDWR | constants.O_NOFOLLOW | constants.O_NONBLOCK,
      0o600,
    );
  } catch (error) {
    if (error.code === 'EEXIST') {
      await tryBreakStaleRecoveryGuard(recoverPath);
      return false;
    }
    throw error;
  }

  const guardRecord = { ...processIdentity(), nonce: randomUUID(), hostname: hostname() };
  liveNonces.add(guardRecord.nonce);
  try {
    await guardFile.writeFile(JSON.stringify(guardRecord) + '\n');
    await guardFile.close();
    guardFile = undefined;

    // Re-verify under the exclusive recovery guard so a live replacement is never unlinked.
    const current = await readExistingLock(resolved, { requireOwnUid: true }).catch(error => {
      if (isChurn(error)) return CHURNED;
      throw error;
    });
    if (current === CHURNED) return false;
    if (!current) return true;
    if (current.stat.dev !== staleStat.dev || current.stat.ino !== staleStat.ino) return false;
    if (!current.holder || current.holder.nonce !== staleHolder.nonce || isHolderLive(current.holder)) {
      return false;
    }
    await unlink(resolved).catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    return true;
  } finally {
    await guardFile?.close();
    try {
      await unlink(recoverPath).catch(error => {
        if (error.code !== 'ENOENT') throw error;
      });
    } finally {
      liveNonces.delete(guardRecord.nonce);
    }
  }
}

async function unlinkIfOwned(resolved, expectedStat, expectedNonce) {
  const current = await readExistingLock(resolved, { requireOwnUid: true }).catch(() => null);
  if (!current) return;
  if (current.stat.dev !== expectedStat.dev || current.stat.ino !== expectedStat.ino) return;
  if (current.holder && current.holder.nonce !== expectedNonce) return;
  await unlink(resolved).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
}

// Keep strong references to active lock tokens so forgotten releases stay tracked.
const heldNonces = new Set();

const CHURNED = Symbol('churned');

/** An acquirer's read of the current holder; persistent churn is contention, i.e. held. */
async function readContended(resolved, heldErrorCode) {
  try {
    return await readExistingLock(resolved, { requireOwnUid: true });
  } catch (error) {
    if (isChurn(error)) throw makeLockHeldError(heldErrorCode, null);
    throw error;
  }
}

export async function acquireFileLock(lockFile, {
  marker = 'drive-brain',
  heldErrorCode = 'owner_lock_held',
  signal = undefined,
} = {}) {
  if (signal?.aborted) throw Error('native_import_aborted');
  const resolved = await assertRealParentDir(lockFile, { create: true });

  for (let attempt = 0; attempt < MAX_ACQUIRE_ATTEMPTS; attempt += 1) {
    if (signal?.aborted) throw Error('native_import_aborted');
    let file;
    try {
      file = await open(
        resolved,
        constants.O_CREAT | constants.O_EXCL | constants.O_RDWR | constants.O_NOFOLLOW | constants.O_NONBLOCK,
        0o600,
      );
    } catch (error) {
      if (['ELOOP', 'EMLINK', 'EISDIR'].includes(error.code)) {
        throw Error('stage_path_escape_rejected');
      }
      if (error.code !== 'EEXIST') throw error;

      const existing = await readContended(resolved, heldErrorCode);
      if (!existing) continue; // released between EEXIST and read
      if (isHolderLive(existing.holder)) {
        throw makeLockHeldError(heldErrorCode, existing.holder);
      }
      const evicted = await tryEvictStaleLock(resolved, existing.holder, existing.stat);
      if (evicted) continue;
      // Another contender is recovering or just acquired the lock.
      const after = await readContended(resolved, heldErrorCode);
      if (!after) continue;
      throw makeLockHeldError(heldErrorCode, after.holder);
    }

    let createdStat;
    const record = {
      ...processIdentity(),
      nonce: randomUUID(),
      hostname: hostname(),
      marker,
      startedAt: new Date().toISOString(),
    };
    // Tracked before any record byte exists, so our own live record is never judged stale.
    liveNonces.add(record.nonce);
    try {
      createdStat = await file.stat();
      const named = await lstat(resolved);
      if (!createdStat.isFile() || createdStat.nlink !== 1 || createdStat.uid !== process.getuid()
        || named.dev !== createdStat.dev || named.ino !== createdStat.ino
        || await realpath(resolved) !== resolved) {
        throw Error('stage_path_escape_rejected');
      }
      await file.chmod(0o600);
      await file.writeFile(JSON.stringify(record) + '\n');
      await file.sync();
      await file.close();
      file = undefined;

      if (signal?.aborted) {
        await unlinkIfOwned(resolved, createdStat, record.nonce);
        throw Error('native_import_aborted');
      }

      heldNonces.add(record.nonce);
      let closing;
      return {
        record,
        isHeld: () => heldNonces.has(record.nonce),
        release() {
          heldNonces.delete(record.nonce);
          // Keep the nonce live until the file is gone: a same-thread contender must not
          // evict (and race the unlink of) a record that is still being released.
          return closing ??= unlinkIfOwned(resolved, createdStat, record.nonce)
            .finally(() => liveNonces.delete(record.nonce));
        },
      };
    } catch (error) {
      await file?.close();
      if (createdStat) {
        await unlinkIfOwned(resolved, createdStat, record.nonce).catch(() => {});
      }
      liveNonces.delete(record.nonce);
      throw error;
    }
  }

  const finalExisting = await readContended(resolved, heldErrorCode);
  throw makeLockHeldError(heldErrorCode, finalExisting?.holder ?? null);
}

export async function probeFileLock(lockFile) {
  let resolved;
  try {
    resolved = await assertRealParentDir(lockFile);
  } catch (error) {
    if (error.code === 'ENOENT') return { held: false, holder: null };
    throw error;
  }
  let existing;
  try {
    existing = await readExistingLock(resolved, { requireOwnUid: false });
  } catch (error) {
    // Continuously replaced while we looked: some writer is active. Fail closed.
    if (isChurn(error)) return { held: true, holder: null };
    throw error;
  }
  if (!existing) return { held: false, holder: null };
  if (!isHolderLive(existing.holder)) return { held: false, holder: null };
  return { held: true, holder: existing.holder };
}

export async function withFileLock(lockFile, fn, {
  marker = 'drive-brain',
  heldErrorCode = 'owner_lock_held',
  timeoutMs = 5_000,
  signal = undefined,
} = {}) {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    if (signal?.aborted) throw Error('native_import_aborted');
    let lock = null;
    try {
      lock = await acquireFileLock(lockFile, { marker, heldErrorCode, signal });
    } catch (error) {
      if (error?.code !== heldErrorCode || Date.now() >= deadline) throw error;
      await delay(15 + Math.floor(Math.random() * 30), undefined, signal ? { signal } : undefined).catch(() => {});
      continue;
    }
    try {
      return await fn();
    } finally {
      await lock.release();
    }
  }
}
