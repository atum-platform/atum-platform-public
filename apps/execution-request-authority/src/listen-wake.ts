export type ListenHandle = {
  unlisten(): Promise<void>;
};

export type ListenSubscriber = (
  channel: string,
  onNotify: () => void,
  onListen: () => void,
) => Promise<ListenHandle>;

export type ListenWakeOptions = {
  onListenReady?(channel: string): void;
  onListenError?(error: unknown): void;
  unlistenTimeoutMilliseconds?: number;
  listenRetryBaseMilliseconds?: number;
  listenRetryMaxMilliseconds?: number;
};

export type ListenWake = {
  requestStop(): void;
  isStopping(): boolean;
  beginCycle(): void;
  wake(): void;
  idle(milliseconds: number): Promise<void>;
  startListen(channel: string, subscribe: ListenSubscriber): Promise<boolean>;
  close(): Promise<void>;
};

export type RunWithListenWakeParams<T> = {
  wake: ListenWake;
  channel: string;
  subscribe?: ListenSubscriber;
  run(): Promise<T>;
  closeDatabase(): Promise<void>;
  beforeRun?(): Promise<void>;
};

export const defaultUnlistenTimeoutMilliseconds = 500;
export const defaultListenRetryBaseMilliseconds = 1_000;
export const defaultListenRetryMaxMilliseconds = 30_000;

async function safeUnlisten(
  handle: ListenHandle,
  timeoutMilliseconds: number,
): Promise<void> {
  let unlistenPromise: Promise<void>;
  try {
    unlistenPromise = Promise.resolve(handle.unlisten());
  } catch {
    // Listener connection may already be closed during shutdown; ignore.
    return;
  }
  // Attach a catch handler immediately so a late rejection after timeout
  // never becomes an unhandled promise rejection.
  const settled = unlistenPromise.catch(() => {});

  if (timeoutMilliseconds <= 0) {
    return;
  }

  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    await Promise.race([
      settled,
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, timeoutMilliseconds);
        timer.unref?.();
      }),
    ]);
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }
}

/**
 * Coordinates Postgres LISTEN/NOTIFY wakeups with bounded fallback polling and
 * graceful shutdown for the isolated signing workers.
 *
 * `beginCycle()` clears `wakePending` before the worker queries Postgres, so
 * any notification arriving after `prepareNextEnvelope` returns `null` (and
 * before `idle()` registers its timer) latches `wakePending = true` and causes
 * `idle()` to return immediately on the next wait without losing an event.
 */
export function createListenWake(options: ListenWakeOptions = {}): ListenWake {
  let stopping = false;
  let wakePending = false;
  let cycleStarted = false;
  let cancelIdle: (() => void) | undefined;
  let listenHandle: ListenHandle | null = null;
  let retryTimer: ReturnType<typeof setTimeout> | undefined;
  let listenGeneration = 0;
  const unlistenTimeoutMilliseconds =
    options.unlistenTimeoutMilliseconds !== undefined &&
    Number.isFinite(options.unlistenTimeoutMilliseconds)
      ? Math.max(0, options.unlistenTimeoutMilliseconds)
      : defaultUnlistenTimeoutMilliseconds;
  const listenRetryBaseMilliseconds =
    options.listenRetryBaseMilliseconds !== undefined &&
    Number.isFinite(options.listenRetryBaseMilliseconds)
      ? Math.max(0, options.listenRetryBaseMilliseconds)
      : defaultListenRetryBaseMilliseconds;
  const listenRetryMaxMilliseconds =
    options.listenRetryMaxMilliseconds !== undefined &&
    Number.isFinite(options.listenRetryMaxMilliseconds)
      ? Math.max(listenRetryBaseMilliseconds, options.listenRetryMaxMilliseconds)
      : Math.max(listenRetryBaseMilliseconds, defaultListenRetryMaxMilliseconds);

  function clearRetryTimer(): void {
    if (retryTimer !== undefined) {
      clearTimeout(retryTimer);
      retryTimer = undefined;
    }
  }

  function wake(): void {
    if (stopping) return;
    if (cancelIdle) {
      cancelIdle();
    } else {
      wakePending = true;
    }
  }

  function requestStop(): void {
    stopping = true;
    wakePending = false;
    listenGeneration += 1;
    clearRetryTimer();
    cancelIdle?.();
  }

  function isStopping(): boolean {
    return stopping;
  }

  function beginCycle(): void {
    cycleStarted = true;
    wakePending = false;
  }

  function idle(milliseconds: number): Promise<void> {
    if (stopping) return Promise.resolve();
    if (wakePending) {
      wakePending = false;
      return Promise.resolve();
    }
    return new Promise<void>((resolve) => {
      const timeout = setTimeout(() => {
        cancelIdle = undefined;
        resolve();
      }, milliseconds);
      cancelIdle = () => {
        cancelIdle = undefined;
        clearTimeout(timeout);
        resolve();
      };
    });
  }

  async function attemptListen(
    channel: string,
    subscribe: ListenSubscriber,
    generation: number,
    attempt: number,
  ): Promise<boolean> {
    if (stopping || generation !== listenGeneration) return false;
    let subscribedWakeFired = false;
    const onListen = () => {
      subscribedWakeFired = true;
      wake();
    };
    try {
      const handle = await subscribe(channel, wake, onListen);
      if (stopping || generation !== listenGeneration) {
        await safeUnlisten(handle, unlistenTimeoutMilliseconds);
        return false;
      }
      listenHandle = handle;
      options.onListenReady?.(channel);
      if (!subscribedWakeFired && (cycleStarted || cancelIdle)) {
        wake();
      }
      return true;
    } catch (error) {
      if (!stopping && generation === listenGeneration) {
        options.onListenError?.(error);
        if (listenRetryBaseMilliseconds > 0) {
          const delay = Math.min(
            listenRetryMaxMilliseconds,
            listenRetryBaseMilliseconds * 2 ** Math.min(attempt, 10),
          );
          clearRetryTimer();
          retryTimer = setTimeout(() => {
            retryTimer = undefined;
            void attemptListen(channel, subscribe, generation, attempt + 1);
          }, delay);
          retryTimer.unref?.();
        }
      }
      return false;
    }
  }

  async function startListen(channel: string, subscribe: ListenSubscriber): Promise<boolean> {
    if (stopping) return false;
    listenGeneration += 1;
    clearRetryTimer();
    return attemptListen(channel, subscribe, listenGeneration, 0);
  }

  async function close(): Promise<void> {
    requestStop();
    const handle = listenHandle;
    listenHandle = null;
    if (handle) {
      await safeUnlisten(handle, unlistenTimeoutMilliseconds);
    }
  }

  return {
    requestStop,
    isStopping,
    beginCycle,
    wake,
    idle,
    startListen,
    close,
  };
}

/**
 * Runs a polling worker concurrently with non-blocking LISTEN registration and
 * bounded listener teardown before closing the database pool.
 */
export async function runWithListenWake<T>(
  params: RunWithListenWakeParams<T>,
): Promise<T> {
  const stop = params.wake.requestStop;
  process.on("SIGINT", stop);
  process.on("SIGTERM", stop);
  try {
    await params.beforeRun?.();
    // Initiate LISTEN without awaiting so a stalled listener connection never
    // blocks startup polling. startListen() catches all errors internally.
    if (params.subscribe) void params.wake.startListen(params.channel, params.subscribe);
    return await params.run();
  } finally {
    try {
      await params.wake.close();
      await params.closeDatabase();
    } finally {
      process.off("SIGINT", stop);
      process.off("SIGTERM", stop);
    }
  }
}
