import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { link, mkdtemp, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { threadId } from 'node:worker_threads';

import { acquireFileLock, probeFileLock, withFileLock } from '../src/file-lock.mjs';

const HELD = 'gdrive_lock_held';

/** A PID that is certainly dead: a child that has already exited and been reaped. */
function deadPid() {
  const child = spawnSync(process.execPath, ['-e', 'process.stdout.write(String(process.pid))'], { encoding: 'utf8' });
  const pid = Number(child.stdout);
  assert.ok(Number.isSafeInteger(pid) && pid > 0);
  return pid;
}

function linuxBootId() {
  try {
    return readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim().toLowerCase();
  } catch {
    return null;
  }
}

async function withLockDir(fn) {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-lock-liveness-')));
  try {
    await fn(join(work, 'gdrive.lock'));
  } finally {
    await rm(work, { recursive: true, force: true });
  }
}

async function plant(lockPath, record) {
  await writeFile(lockPath, `${JSON.stringify({ nonce: 'stale-nonce', marker: 'drive-brain', ...record })}\n`, { mode: 0o600 });
}

test('a crashed holder recorded under a different hostname is recovered (host-local lock, macOS renames hosts)', async () => {
  await withLockDir(async lockPath => {
    await plant(lockPath, { pid: deadPid(), hostname: 'renamed-host.local' });
    assert.equal((await probeFileLock(lockPath)).held, false);
    const lock = await acquireFileLock(lockPath, { heldErrorCode: HELD });
    try {
      assert.notEqual(JSON.parse(await readFile(lockPath, 'utf8')).nonce, 'stale-nonce');
    } finally {
      await lock.release();
    }
  });
});

test('a remnant carrying our own PID and thread but an unknown nonce (PID reuse after restart) is recovered', async () => {
  await withLockDir(async lockPath => {
    await plant(lockPath, { pid: process.pid, threadId });
    assert.equal((await probeFileLock(lockPath)).held, false);
    const lock = await acquireFileLock(lockPath, { heldErrorCode: HELD });
    await lock.release();
  });
});

test('our own live lock stays held against same-thread contenders until release completes', async () => {
  await withLockDir(async lockPath => {
    const lock = await acquireFileLock(lockPath, { heldErrorCode: HELD });
    const record = JSON.parse(await readFile(lockPath, 'utf8'));
    assert.equal(record.pid, process.pid);
    assert.equal(record.threadId, threadId);
    assert.equal((await probeFileLock(lockPath)).held, true);
    await assert.rejects(acquireFileLock(lockPath, { heldErrorCode: HELD }), error => error.code === HELD);
    await lock.release();
    assert.equal((await probeFileLock(lockPath)).held, false);
    const again = await acquireFileLock(lockPath, { heldErrorCode: HELD });
    await again.release();
  });
});

test('a record naming our PID without a thread identity (foreign/legacy writer) fails closed', async () => {
  await withLockDir(async lockPath => {
    await plant(lockPath, { pid: process.pid });
    assert.equal((await probeFileLock(lockPath)).held, true);
    await assert.rejects(acquireFileLock(lockPath, { heldErrorCode: HELD }), error => error.code === HELD);
  });
});

test('unreadable holder records still fail closed', async () => {
  await withLockDir(async lockPath => {
    await writeFile(lockPath, 'not json\n', { mode: 0o600 });
    assert.equal((await probeFileLock(lockPath)).held, true);
    await assert.rejects(acquireFileLock(lockPath, { heldErrorCode: HELD }), error => error.code === HELD);
  });
});

test('Linux: a record from an earlier boot is stale even if its PID is now alive; a reused PID is detected by starttime', {
  skip: linuxBootId() === null ? 'no /proc boot_id on this platform' : false,
}, async () => {
  await withLockDir(async lockPath => {
    // PID 1 is always alive, but the record names another boot.
    await plant(lockPath, { pid: 1, bootId: '00000000-0000-4000-8000-000000000000' });
    assert.equal((await probeFileLock(lockPath)).held, false);
    await plant(lockPath, { pid: 1, bootId: linuxBootId(), procStart: '1' + '0'.repeat(18) });
    assert.equal((await probeFileLock(lockPath)).held, false, 'starttime mismatch means PID reuse');
  });
});

test('Drive lock contention handling still rejects hardlinks and symlinks', async () => {
  await withLockDir(async lockPath => {
    const target = lockPath + '.target';
    await writeFile(target, 'unrelated');
    for (const create of [link, symlink]) {
      await create(target, lockPath);
      await assert.rejects(probeFileLock(lockPath), /stage_path_escape_rejected/);
      await assert.rejects(acquireFileLock(lockPath), /stage_path_escape_rejected/);
      assert.equal(await readFile(target, 'utf8'), 'unrelated');
      await rm(lockPath);
    }
  });
});

test('heavy release/re-acquire churn is contention (retried), never a spurious stage_path_escape_rejected', async () => {
  await withLockDir(async lockPath => {
    let active = 0;
    let entered = 0;
    const worker = async () => {
      for (let round = 0; round < 40; round += 1) {
        await withFileLock(lockPath, async () => {
          active += 1;
          entered += 1;
          assert.equal(active, 1, 'two holders inside the critical section');
          await new Promise(resolveTick => setImmediate(resolveTick));
          active -= 1;
        }, { heldErrorCode: HELD, timeoutMs: 30_000 });
      }
    };
    await Promise.all(Array.from({ length: 8 }, worker));
    assert.equal(entered, 320);
    assert.equal((await probeFileLock(lockPath)).held, false);
  });
});
