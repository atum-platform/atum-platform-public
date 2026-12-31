// Test-only bounds for src/client.mjs. A failed start never returns a child,
// so take ownership synchronously at spawn, before waiting for brain.ready.
import { AsyncLocalStorage } from 'node:async_hooks';
import childProcess, { fork } from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import { mock, test } from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';
import { startLocalBrain } from '../src/client.mjs';
import { runningPids } from './brain-group.mjs';

const live = new Set();
const activeTest = new AsyncLocalStorage();
const guard = new URL('./fixtures/brain-guard.mjs', import.meta.url);
const DEFAULT_BOUNDS = { stopMs: 45_000, reapMs: 10_000, strayGraceMs: 10_000 };

function launch(options) {
  let child;
  let clientKilled = false;
  let killSnapshot = '';
  let starting = true;
  let serviceRefusalExited = false;
  // Only the synchronous spawn in startLocalBrain is replaced. No mock spans
  // an await, even when two starts on the same root are pending together.
  const stub = mock.method(childProcess, 'spawn', (node, args, opts) => {
    child = fork(guard, [node, ...args], {
      ...opts, detached: true, execArgv: [], stdio: [...opts.stdio, 'ipc'],
    });
    child.on('message', (message) => {
      if (message?.type === 'service-refusal-exit') serviceRefusalExited = true;
    });
    // Translating SIGKILL to guard disconnect reaps the whole POSIX process group
    // instead of killing the guard leader alone and orphaning service/gbrain.
    const rawKill = child.kill.bind(child);
    child.kill = (signal) => {
      // After a natural exit 2 of the real service during start, only the guard's
      // post-exit descendant scan remains; let strayGraceMs bound it instead of
      // letting client.mjs's 3 s service grace taint or kill the guard.
      if (starting && serviceRefusalExited && (signal === 'SIGTERM' || signal === 'SIGKILL')) {
        return true;
      }
      clientKilled = true;
      if (!killSnapshot && child.pid) {
        try {
          killSnapshot = runningPids(child.pid).map((pid) => `pid ${pid}`).join(', ');
        } catch {
          /* best effort */
        }
      }
      if (signal === 'SIGKILL') {
        disconnect(child);
        return true;
      }
      return rawKill(signal);
    };
    live.add(child);
    return child;
  });
  try {
    syncBuiltinESMExports();
    const ready = startLocalBrain(options);
    return {
      child,
      ready,
      markStarted: () => { starting = false; },
      killedByClient: () => clientKilled,
      priorSnapshot: () => killSnapshot,
    };
  } finally {
    stub.mock.restore();
    syncBuiltinESMExports();
  }
}

async function bounded(promise, ms) {
  let timer;
  const expiry = new Promise((resolve) => { timer = setTimeout(resolve, ms, null); });
  try {
    return await Promise.race([promise, expiry]);
  } finally {
    clearTimeout(timer);
  }
}

function disconnect(child) {
  if (child.connected) child.disconnect();
}

async function terminate(child, reapMs, priorSnapshot = '') {
  const group = child.pid;
  let snapshot;
  try {
    snapshot = runningPids(group).map((pid) => `pid ${pid}`).join(', ') || priorSnapshot;
  } finally {
    // Only the live group leader signals its group, never this process.
    disconnect(child);
  }
  const deadline = performance.now() + reapMs;
  let left = runningPids(group);
  while (left.length && performance.now() < deadline) {
    await sleep(100);
    left = runningPids(group);
  }
  if (!left.length) live.delete(child);
  else {
    child.unref();
    for (const stream of child.stdio) stream?.destroy();
  }
  const status = left.length ? `still running after SIGKILL: ${left.join(', ')}` : 'all gone after SIGKILL';
  return `group ${group}: ${snapshot}\n  ${status}`;
}

export async function startBrain(options, overrides = {}) {
  // A timed-out body may resume after teardown (e.g. after a file read).
  activeTest.getStore()?.throwIfAborted();
  const { stopMs, reapMs, strayGraceMs } = { ...DEFAULT_BOUNDS, ...overrides };
  const { child, ready, markStarted, killedByClient, priorSnapshot } = launch(options);
  if (!child) return ready; // synchronous argument or spawn failure
  const exited = new Promise((resolve) => child.once('exit', (code, signal) => resolve({ code, signal })));
  let brain;
  try {
    brain = await ready;
  } catch (error) {
    // brain.failed may precede the expected nonzero exit. A guard failure
    // must never satisfy an assert.rejects looking for a service refusal.
    const exit = await bounded(exited, strayGraceMs);
    if (exit && !exit.signal && !killedByClient()) {
      live.delete(child);
      if (error.code && exit.code !== 2) {
        throw new Error(`[bounded-brain] brain.failed must exit with code 2, got ${exit.code}`, { cause: error });
      }
      throw error;
    }
    const status = await terminate(child, reapMs, priorSnapshot());
    if (exit && !killedByClient()) throw new Error(`[bounded-brain] guard failed during start: ${status}`, { cause: error });
    throw new Error(`[bounded-brain] start failed, killed its process tree: ${status}`, { cause: error });
  }
  markStarted();
  const stop = brain.stop.bind(brain);
  let stopping;
  brain.stop = () => stopping ??= (async () => {
    const early = child.exitCode !== null || child.signalCode !== null;
    const exit = await bounded(stop(), stopMs);
    if (exit && !exit.signal) live.delete(child);
    if (exit?.code === 0 && !early) {
      return exit;
    }
    const problem = exit ? `failed to stop cleanly${early ? ' (already exited)' : ''}: ${JSON.stringify(exit)}`
      : `did not stop within ${stopMs} ms of stdin EOF`;
    const status = live.has(child) ? await terminate(child, reapMs) : '';
    throw new Error(`[bounded-brain] local brain pid ${child.pid} ${problem}\n${status}\nlast service log:\n${brain.logs.join('').slice(-2000)}`);
  })();
  return brain;
}

export async function reapBrains() {
  if (!live.size) return;
  const results = await Promise.all([...live].map((child) => terminate(child, DEFAULT_BOUNDS.reapMs)));
  throw new Error(`[bounded-brain] local brains left at file teardown:\n${results.join('\n')}`);
}

// Tests run serially and may use a suite-owned brain. node:test aborts its
// signal on success too, so remove the listener when the body finishes.
// Leave headroom for compact's own 600 s RPC deadline and the bounded stop.
export function brainTest(name, body, timeout = 720_000) {
  return test(name, { timeout }, async (t) => {
    const cancel = () => { for (const child of live) disconnect(child); };
    t.signal.addEventListener('abort', cancel, { once: true });
    try {
      return await activeTest.run(t.signal, body, t);
    } finally {
      t.signal.removeEventListener('abort', cancel);
    }
  });
}
