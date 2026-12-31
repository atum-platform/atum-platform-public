// The integration suite's bounds (bounded-brain.mjs), proven offline against a fake
// engine: a normal and a slow stop pass, and a stop or start that cannot finish fails
// with diagnostics in seconds, leaving no service or engine process behind.

import assert from 'node:assert/strict';
import childProcess, { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, mock, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';
import { startLocalBrain } from '../src/client.mjs';
import { reapBrains, startBrain } from './bounded-brain.mjs';
import { runningPids } from './brain-group.mjs';

const fixture = (name) => fileURLToPath(new URL(`./fixtures/${name}`, import.meta.url));
const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;
const BOUNDS = { stopMs: 3_000, reapMs: 5_000 };

let dir;
let count = 0;

function script(name, body) {
  const path = join(dir, name);
  writeFileSync(path, `#!/bin/sh\n${body}\n`);
  chmodSync(path, 0o755);
  return path;
}

/** A GBrain binary in `mode`, its digest for --binary-sha256, and where it writes its pid. */
function engine(mode) {
  count += 1;
  const pidFile = join(dir, `engine-${count}.pid`);
  const binary = script(`gbrain-${count}`, `export FAKE_GBRAIN_MODE=${mode} FAKE_GBRAIN_PIDFILE=${quote(pidFile)}\nexec ${quote(process.execPath)} ${quote(fixture('fake-gbrain.mjs'))} "$@"`);
  const binarySha256 = createHash('sha256').update(readFileSync(binary)).digest('hex');
  return { binary, binarySha256, pid: () => Number(readFileSync(pidFile, 'utf8')) };
}

const root = () => mkdtempSync(join(dir, 'root-'));
function running(pids) {
  const active = runningPids();
  return pids.filter((pid) => active.includes(pid));
}

describe('bounded local brain, against a fake engine', { timeout: 60_000 }, () => {
  before(() => {
    dir = mkdtempSync(join(tmpdir(), 'lb-bounded-'));
  });
  after(async () => {
    await reapBrains();
    rmSync(dir, { recursive: true, force: true });
  });

  test('normal: it answers, stops on stdin EOF, and leaves nothing running', async () => {
    const gbrain = engine('normal');
    const brain = await startBrain({ root: root(), ...gbrain }, BOUNDS);
    assert.equal(typeof (await brain.info()), 'object');
    const pids = [brain.child.pid, gbrain.pid()];
    assert.deepEqual(running(pids), pids);
    assert.deepEqual(await brain.stop(), { code: 0, signal: null });
    assert.deepEqual(running(pids), []);
  });

  test('slow: an engine that takes 1.5 s to exit is still a clean stop', async () => {
    const gbrain = engine('slow');
    const brain = await startBrain({ root: root(), ...gbrain }, BOUNDS);
    const pids = [brain.child.pid, gbrain.pid()];
    const began = Date.now();
    assert.deepEqual(await brain.stop(), { code: 0, signal: null });
    assert.ok(Date.now() - began >= 1_400, 'the stop waited for the engine');
    assert.deepEqual(running(pids), []);
  });

  test('hung stop: signals cannot stop the engine, so the test fails with the tree, and the tree is killed', async () => {
    const gbrain = engine('wedge');
    const node = script(`node-inert-${count}`, `exec ${quote(process.execPath)} --import ${quote(fixture('inert-kill.mjs'))} "$@"`);
    const brainRoot = root();
    const brain = await startBrain({ root: brainRoot, node, ...gbrain }, BOUNDS);
    const pids = [brain.child.pid, gbrain.pid()];
    const began = Date.now();
    await assert.rejects(brain.stop(), (error) => {
      assert.match(error.message, /did not stop within 3000 ms of stdin EOF/);
      assert.match(error.message, new RegExp(`pid ${pids[0]} `));
      assert.match(error.message, new RegExp(`pid ${pids[1]}\\b`), 'the engine is named');
      assert.match(error.message, /all gone after SIGKILL/);
      return true;
    });
    assert.ok(Date.now() - began < BOUNDS.stopMs + BOUNDS.reapMs, `bounded: ${Date.now() - began} ms`);
    assert.deepEqual(running(pids), [], 'no service or engine outlives the failure');
  });

  test('hung start: a service that never becomes ready is killed, and the error names it', async () => {
    const gbrain = engine('mute');
    const brainRoot = root();
    // Force the guard fallback even when normal startup cancellation works.
    const node = script(`node-inert-${count}`, `exec ${quote(process.execPath)} --import ${quote(fixture('inert-kill.mjs'))} "$@"`);
    await assert.rejects(startBrain({ root: brainRoot, node, timeoutMs: 3_000, ...gbrain }, BOUNDS), (error) => {
      assert.match(error.cause.message, /did not become ready in time/);
      assert.match(error.message, /killed its process tree/);
      assert.match(error.message, /all gone after SIGKILL/);
      return true;
    });
    assert.deepEqual(running([gbrain.pid()]), [], 'the engine is gone');
  });

  for (const mode of ['mute', 'mute-init']) {
    test(`unguarded startup timeout reaps ${mode} and releases the owner lock`, async () => {
      const gbrain = engine(mode);
      const brainRoot = root();
      await assert.rejects(startLocalBrain({ root: brainRoot, timeoutMs: 3_000, ...gbrain }), /did not become ready in time/);
      const pid = gbrain.pid();
      try {
        assert.deepEqual(running([pid]), [], 'the client must not depend on the test guard to reap the engine');
        assert.equal(existsSync(join(brainRoot, 'owner.lock')), false);
      } finally {
        if (running([pid]).length) process.kill(pid, 'SIGKILL');
      }
    });
  }

  test('a refusal followed by a successful exit is a protocol failure', async () => {
    const node = script('false-refusal', `echo '{"jsonrpc":"2.0","method":"brain.failed","params":{"code":"refused","message":"refusal"}}'
exit 0`);
    await assert.rejects(startBrain({ root: root(), node }, BOUNDS), /must exit with code 2/);
  });

  test('a start that fails on its own is passed through untouched', async () => {
    const gbrain = engine('normal');
    await assert.rejects(startBrain({ root: root(), binary: gbrain.binary, binarySha256: '0'.repeat(64) }, BOUNDS), (error) => {
      assert.match(error.message, /exited before it was ready/);
      assert.doesNotMatch(error.message, /bounded-brain/);
      return true;
    });
  });

  test('a root_in_synced_folder brain.failed refusal passes through untouched and exits cleanly', async () => {
    const gbrain = engine('normal');
    const synced = root();
    writeFileSync(join(synced, '.sync_0123456789ab.db'), '');
    await assert.rejects(
      startBrain({ root: join(synced, 'Atum', 'brain'), ...gbrain }, BOUNDS),
      (error) => {
        assert.equal(error.code, 'root_in_synced_folder');
        assert.match(error.message, /synced|root_in_synced_folder/);
        assert.doesNotMatch(error.message, /bounded-brain/);
        return true;
      },
    );
  });

  test('a slow guard descendant scan after a natural exit 2 refusal still passes through untouched', async () => {
    const preload = join(dir, 'slow-guard-ps.mjs');
    writeFileSync(preload, `import childProcess from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
const rawSpawnSync = childProcess.spawnSync;
let delayed = false;
childProcess.spawnSync = function spawnSync(command, ...rest) {
  if (!delayed && command === '/bin/ps') {
    delayed = true;
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5_600);
  }
  return rawSpawnSync.call(this, command, ...rest);
};
syncBuiltinESMExports();
`);
    const node = script('clean-refusal', `echo '{"jsonrpc":"2.0","method":"brain.failed","params":{"code":"owner_lock_held","message":"another local brain process owns this root"}}'
exit 2`);
    const rawFork = childProcess.fork;
    const stub = mock.method(childProcess, 'fork', (modulePath, args, opts) => rawFork.call(childProcess, modulePath, args, {
      ...opts, execArgv: ['--import', preload],
    }));
    const began = Date.now();
    let pending;
    try {
      syncBuiltinESMExports();
      pending = startBrain({ root: root(), node }, BOUNDS);
    } finally {
      stub.mock.restore();
      syncBuiltinESMExports();
    }
    await assert.rejects(pending, (error) => {
      assert.match(error.message, /another local brain process|owner_lock_held/);
      assert.equal(error.code, 'owner_lock_held');
      assert.doesNotMatch(error.message, /bounded-brain/);
      return true;
    });
    assert.ok(Date.now() - began >= 5_500, 'the guard scan exceeded client.mjs failure grace');
  });

  test('a coded refusal exiting 2 cannot leave a running descendant or pass as a refusal', async () => {
    const pidFile = join(dir, 'refusal-orphan.pid');
    const node = script('refusal-orphan', `echo '{"jsonrpc":"2.0","method":"brain.failed","params":{"code":"owner_lock_held","message":"another local brain process owns this root"}}'
sleep 30 </dev/null >/dev/null 2>&1 &
echo $! > ${quote(pidFile)}
exit 2`);
    await assert.rejects(startBrain({ root: root(), node }, BOUNDS), /guard failed during start/);
    assert.deepEqual(running([Number(readFileSync(pidFile, 'utf8'))]), []);
  });

  test('a failed start cannot kill a pending sibling on the identical root', async () => {
    const shared = root();
    const stall = script('stall', 'sleep 30; exit 1');
    const sibling = script('sibling', `sleep 1
echo '{"jsonrpc":"2.0","method":"brain.ready","params":{}}'
exec cat >/dev/null`);
    const pending = startBrain({ root: shared, node: sibling, timeoutMs: 5_000 }, BOUNDS);
    const failure = startBrain({ root: shared, node: stall, timeoutMs: 200 }, { ...BOUNDS, strayGraceMs: 100 });
    const [brain] = await Promise.all([pending, assert.rejects(failure, /all gone after SIGKILL/)]);
    assert.deepEqual(await brain.stop(), { code: 0, signal: null });
  });

  test('a service exiting before ready cannot leave a running descendant or pass as a refusal', async () => {
    const pidFile = join(dir, 'orphan.pid');
    const node = script('orphan', `sleep 30 </dev/null >/dev/null 2>&1 &
echo $! > ${quote(pidFile)}
exit 2`);
    await assert.rejects(startBrain({ root: root(), node }, BOUNDS), /guard failed during start/);
    assert.deepEqual(running([Number(readFileSync(pidFile, 'utf8'))]), []);
  });

  test('nonzero shutdown fails even when no processes remain', async () => {
    const node = script('bad-stop', `echo '{"jsonrpc":"2.0","method":"brain.ready","params":{}}'
cat >/dev/null
exit 7`);
    const brain = await startBrain({ root: root(), node }, BOUNDS);
    await assert.rejects(brain.stop(), /failed to stop cleanly.*"code":7/);
  });

  for (const mode of ['timeout', 'worker exit', 'worker cancellation']) {
    test(`nested node:test ${mode} leaves no engine and reports failure`, async () => {
      const gbrain = engine(mode === 'timeout' ? 'mute' : 'wedge');
      const options = { root: root(), ...gbrain };
      const file = join(dir, 'nested.mjs');
      writeFileSync(file, `
        import { after, describe } from 'node:test';
        import { brainTest, startBrain, reapBrains } from '${new URL('./bounded-brain.mjs', import.meta.url)}';
        after(reapBrains);
        describe('outer', () => {
          brainTest('named lifecycle failure', async () => {
            await startBrain(${JSON.stringify(options)});
            ${mode === 'worker cancellation' ? "process.kill(process.pid, 'SIGTERM');" : 'process.exit(17);'}
          }, 3000);
        });
      `);
      const env = { ...process.env };
      delete env.NODE_TEST_CONTEXT;
      const result = spawnSync(process.execPath, ['--test', '--test-reporter=tap', file], {
        encoding: 'utf8', env, timeout: 12_000, killSignal: 'SIGKILL',
      });
      const report = result.stdout + result.stderr;
      assert.ifError(result.error);
      assert.equal(result.status, 1, report);
      if (mode === 'timeout') {
        assert.match(report, /not ok \d+ - named lifecycle failure/);
        assert.match(report, /testTimeoutFailure/);
      } else if (mode === 'worker cancellation') assert.match(report, /SIGTERM/);
      else assert.match(report, /exitCode: 17/);
      const pid = gbrain.pid();
      for (let n = 0; n < 40 && running([pid]).length; n++) await sleep(50);
      assert.deepEqual(running([pid]), [], report);
    });
  }
});
