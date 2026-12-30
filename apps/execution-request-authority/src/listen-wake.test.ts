import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { runLifecycleWorker } from "./lifecycle-runtime.js";
import { createListenWake, runWithListenWake, type ListenHandle } from "./listen-wake.js";

describe("listen-wake worker coordination", () => {
  it("wakes immediately on notify() and onReconnect well before the 30s fallback timer elapses", async () => {
    const wake = createListenWake();
    let fireNotify: (() => void) | undefined;
    let fireReconnect: (() => void) | undefined;
    let unlistened = 0;

    const listening = await wake.startListen("atum_app_launch_signing", async (channel, onNotify, onListen) => {
      assert.equal(channel, "atum_app_launch_signing");
      fireNotify = onNotify;
      fireReconnect = onListen;
      return {
        async unlisten() {
          unlistened += 1;
        },
      };
    });
    assert.equal(listening, true);

    let polls = 0;
    const startedAt = Date.now();
    const workerPromise = runLifecycleWorker(
      {
        async signNextEnvelope() {
          polls += 1;
          if (polls === 1) {
            setTimeout(() => fireNotify?.(), 10);
            return null;
          }
          if (polls === 2) {
            setTimeout(() => fireReconnect?.(), 10);
            return null;
          }
          wake.requestStop();
          return { signed: true };
        },
      },
      30_000,
      {
        isStopping: wake.isStopping,
        beginCycle: wake.beginCycle,
        idle: wake.idle,
      },
    );

    const result = await workerPromise;
    const elapsedMs = Date.now() - startedAt;
    await wake.close();

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(polls, 3);
    assert.ok(elapsedMs < 2_000, `expected immediate wake well under 30s, got ${elapsedMs}ms`);
    assert.equal(unlistened, 1);
  });

  it("latches wakePending when notify fires during active work before idle() starts", async () => {
    const wake = createListenWake();
    let fireNotify: (() => void) | undefined;

    await wake.startListen("atum_app_lifecycle_signing", async (_channel, onNotify) => {
      fireNotify = onNotify;
      return { async unlisten() {} };
    });

    let polls = 0;
    const startedAt = Date.now();
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          polls += 1;
          if (polls === 1) {
            // Simulate a row committing and NOTIFY arriving AFTER prepareNextEnvelope
            // ran and found nothing, but BEFORE idle() registers its 30s timer.
            fireNotify?.();
            return null;
          }
          wake.requestStop();
          return { signed: true };
        },
      },
      30_000,
      {
        isStopping: wake.isStopping,
        beginCycle: wake.beginCycle,
        idle: wake.idle,
      },
    );

    const elapsedMs = Date.now() - startedAt;
    await wake.close();

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(polls, 2);
    assert.ok(elapsedMs < 1_000, `expected latched wakePending to skip 30s timer, got ${elapsedMs}ms`);
  });

  it("degrades cleanly to fallback polling when listener setup fails", async () => {
    const errors: unknown[] = [];
    const wake = createListenWake({
      onListenError(error) {
        errors.push(error);
      },
    });

    const listenError = Object.assign(new Error("connection dropped"), { code: "ECONNRESET" });
    const listening = await wake.startListen("atum_app_launch_signing", async () => {
      throw listenError;
    });
    assert.equal(listening, false);
    assert.deepEqual(errors, [listenError]);

    let polls = 0;
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          polls += 1;
          if (polls === 1) return null;
          wake.requestStop();
          return { signed: true };
        },
      },
      50,
      {
        isStopping: wake.isStopping,
        beginCycle: wake.beginCycle,
        idle: wake.idle,
      },
    );
    await wake.close();

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(polls, 2);
  });

  it("unblocks idle() immediately on requestStop() and closes listener cleanly even if unlisten throws", async () => {
    const wake = createListenWake();
    let unlistenAttempts = 0;

    await wake.startListen("atum_app_lifecycle_signing", async () => ({
      async unlisten() {
        unlistenAttempts += 1;
        throw new Error("socket already closed");
      },
    }));

    const startedAt = Date.now();
    const idlePromise = wake.idle(30_000);
    setTimeout(() => wake.requestStop(), 10);
    await idlePromise;
    const elapsedMs = Date.now() - startedAt;

    assert.equal(wake.isStopping(), true);
    assert.ok(elapsedMs < 1_000, `expected requestStop() to unblock idle() immediately, got ${elapsedMs}ms`);

    // Subsequent idle() calls return immediately without arming another timer.
    await wake.idle(30_000);
    await wake.close();
    await wake.close(); // idempotent
    assert.equal(unlistenAttempts, 1);
  });

  it("unlistens immediately if requestStop() arrives while startListen() is in flight", async () => {
    const wake = createListenWake();
    let unlistened = 0;

    const listening = await wake.startListen("atum_app_launch_signing", async () => {
      wake.requestStop();
      return {
        async unlisten() {
          unlistened += 1;
        },
      };
    });

    assert.equal(listening, false);
    assert.equal(unlistened, 1);
  });

  it("does not block polling startup when sql.listen() stalls and still completes fallback polling and shutdown cleanly", async () => {
    const listenErrors: unknown[] = [];
    const wake = createListenWake({
      onListenError(error) {
        listenErrors.push(error);
      },
    });

    let rejectStalledListen: ((error: Error) => void) | undefined;
    let listenSettled = false;
    let sqlEnded = 0;
    let firstPollWhileListenPending = false;
    let polls = 0;

    const startedAt = Date.now();
    const result = await runWithListenWake({
      wake,
      channel: "atum_app_launch_signing",
      subscribe() {
        return new Promise<ListenHandle>((_resolve, reject) => {
          rejectStalledListen = (error) => {
            listenSettled = true;
            reject(error);
          };
        });
      },
      run: () =>
        runLifecycleWorker(
          {
            async signNextEnvelope() {
              polls += 1;
              if (polls === 1) {
                firstPollWhileListenPending = !listenSettled;
                return null;
              }
              wake.requestStop();
              return { signed: true };
            },
          },
          25,
          {
            isStopping: wake.isStopping,
            beginCycle: wake.beginCycle,
            idle: wake.idle,
          },
        ),
      async closeDatabase() {
        sqlEnded += 1;
        // Simulate sql.end({ timeout: 5 }) tearing down the stalled listener socket.
        rejectStalledListen?.(Object.assign(new Error("connection destroyed"), { code: "CONNECTION_DESTROYED" }));
      },
    });
    const elapsedMs = Date.now() - startedAt;
    // Allow any rejection microtasks to settle so unhandledRejection would surface if leaked.
    await new Promise((resolve) => setImmediate(resolve));

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(firstPollWhileListenPending, true);
    assert.equal(polls, 2);
    assert.equal(sqlEnded, 1);
    assert.deepEqual(listenErrors, []);
    assert.ok(elapsedMs < 1_000, `expected stalled LISTEN to not block startup or shutdown, got ${elapsedMs}ms`);
  });

  it("wakes an already-idle polling loop when a delayed sql.listen() resolves later", async () => {
    const readyChannels: string[] = [];
    const wake = createListenWake({
      onListenReady(channel) {
        readyChannels.push(channel);
      },
    });

    let resolveListen: ((handle: ListenHandle) => void) | undefined;
    let unlistened = 0;
    let sqlEnded = 0;
    let polls = 0;

    const startedAt = Date.now();
    const result = await runWithListenWake({
      wake,
      channel: "atum_app_lifecycle_signing",
      subscribe() {
        return new Promise<ListenHandle>((resolve) => {
          resolveListen = resolve;
        });
      },
      run: () =>
        runLifecycleWorker(
          {
            async signNextEnvelope() {
              polls += 1;
              if (polls === 1) {
                // First poll executes before LISTEN resolves; resolve LISTEN shortly
                // after entering the 30s idle timer.
                setTimeout(() => {
                  resolveListen?.({
                    async unlisten() {
                      unlistened += 1;
                    },
                  });
                }, 20);
                return null;
              }
              wake.requestStop();
              return { signed: true };
            },
          },
          30_000,
          {
            isStopping: wake.isStopping,
            beginCycle: wake.beginCycle,
            idle: wake.idle,
          },
        ),
      async closeDatabase() {
        sqlEnded += 1;
      },
    });
    const elapsedMs = Date.now() - startedAt;

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(polls, 2);
    assert.deepEqual(readyChannels, ["atum_app_lifecycle_signing"]);
    assert.equal(unlistened, 1);
    assert.equal(sqlEnded, 1);
    assert.ok(elapsedMs < 1_000, `expected late LISTEN resolution to wake 30s idle loop, got ${elapsedMs}ms`);
  });

  it("does not block shutdown or sql.end() when unlisten() stalls, and absorbs late unlisten rejections", async () => {
    const wake = createListenWake({ unlistenTimeoutMilliseconds: 40 });
    let unlistenAttempts = 0;
    let rejectStalledUnlisten: ((error: Error) => void) | undefined;
    let sqlEnded = 0;

    const startedAt = Date.now();
    const result = await runWithListenWake({
      wake,
      channel: "atum_app_lifecycle_signing",
      async subscribe() {
        return {
          unlisten() {
            unlistenAttempts += 1;
            return new Promise<void>((_resolve, reject) => {
              rejectStalledUnlisten = reject;
            });
          },
        };
      },
      run: () =>
        runLifecycleWorker(
          {
            async signNextEnvelope() {
              // Yield once so subscribe() stores listenHandle before shutdown starts.
              await new Promise((resolve) => setImmediate(resolve));
              wake.requestStop();
              return null;
            },
          },
          30_000,
          {
            isStopping: wake.isStopping,
            beginCycle: wake.beginCycle,
            idle: wake.idle,
          },
        ),
      async closeDatabase() {
        sqlEnded += 1;
        // Simulate sql.end({ timeout: 5 }) aborting the hung unlisten query after close() timed out.
        rejectStalledUnlisten?.(Object.assign(new Error("connection destroyed"), { code: "CONNECTION_DESTROYED" }));
      },
    });
    const elapsedMs = Date.now() - startedAt;
    await new Promise((resolve) => setImmediate(resolve));

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(unlistenAttempts, 1);
    assert.equal(sqlEnded, 1);
    assert.ok(elapsedMs < 1_000, `expected bounded unlisten timeout before sql.end(), got ${elapsedMs}ms`);
  });

  it("reconnects LISTEN with bounded exponential backoff after transient startup failures", async () => {
    const errors: unknown[] = [];
    const ready: string[] = [];
    const wake = createListenWake({
      listenRetryBaseMilliseconds: 15,
      listenRetryMaxMilliseconds: 60,
      onListenError(error) {
        errors.push(error);
      },
      onListenReady(channel) {
        ready.push(channel);
      },
    });

    let attempts = 0;
    let fireNotify: (() => void) | undefined;
    let unlistened = 0;
    let polls = 0;

    const startedAt = Date.now();
    const result = await runWithListenWake({
      wake,
      channel: "atum_app_launch_signing",
      async subscribe(_channel, onNotify) {
        attempts += 1;
        if (attempts <= 2) {
          throw new Error(`transient_db_blip_${attempts}`);
        }
        fireNotify = onNotify;
        return {
          async unlisten() {
            unlistened += 1;
          },
        };
      },
      run: () =>
        runLifecycleWorker(
          {
            async signNextEnvelope() {
              polls += 1;
              if (polls === 1) {
                return null;
              }
              if (polls === 2) {
                // Triggered by LISTEN reconnect waking the 30s idle timer; now verify NOTIFY works.
                setTimeout(() => fireNotify?.(), 10);
                return null;
              }
              wake.requestStop();
              return { signed: true };
            },
          },
          30_000,
          {
            isStopping: wake.isStopping,
            beginCycle: wake.beginCycle,
            idle: wake.idle,
          },
        ),
      async closeDatabase() {},
    });
    const elapsedMs = Date.now() - startedAt;

    assert.deepEqual(result, { status: "stopped" });
    assert.equal(attempts, 3);
    assert.equal(errors.length, 2);
    assert.deepEqual(ready, ["atum_app_launch_signing"]);
    assert.equal(polls, 3);
    assert.equal(unlistened, 1);
    assert.ok(elapsedMs < 2_000, `expected LISTEN reconnect and wake well under 30s, got ${elapsedMs}ms`);
  });
});
