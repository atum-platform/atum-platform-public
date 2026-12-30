import type { Server } from "node:http";

export const DEFAULT_SHUTDOWN_GRACE_MS = 15_000;

export interface ShutdownOptions {
  servers?: Server[];
  onStop?: () => void | Promise<void>;
  afterClose?: () => void | Promise<void>;
  graceMs?: number;
  target?: Pick<NodeJS.EventEmitter, "on" | "off">;
  exit?: (code: number) => void;
  log?: (line: string) => void;
}

export interface ShutdownController {
  shutdown(signal: string): Promise<void>;
  uninstall(): void;
  isShuttingDown(): boolean;
}

function drainServer(server: Server, graceMs: number): Promise<void> {
  if (!server.listening) return Promise.resolve();
  return new Promise<void>(resolve => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      clearInterval(idleSweeper);
      resolve();
    };
    const timer = setTimeout(() => {
      server.closeAllConnections?.();
      finish();
    }, graceMs);
    timer.unref();
    // Re-sweep idle keep-alive sockets as in-flight requests finish so shutdown completes immediately after drain.
    const idleSweeper = setInterval(() => {
      server.closeIdleConnections?.();
    }, 50);
    idleSweeper.unref();
    server.closeIdleConnections?.();
    server.close(() => finish());
  });
}

/**
 * Registers idempotent SIGTERM/SIGINT graceful shutdown hooks:
 * 1. Invokes `onStop` (clear intervals, abort poll loops).
 * 2. Stops accepting new HTTP connections and drains active requests up to `graceMs`.
 * 3. Invokes `afterClose` (e.g. closing pooled HTTP/2 CS3 sessions).
 * 4. Exits cleanly when `exit` is supplied.
 */
export function installShutdownHandlers(options: ShutdownOptions): ShutdownController {
  const target = options.target ?? process;
  const graceMs = options.graceMs ?? DEFAULT_SHUTDOWN_GRACE_MS;
  const log = options.log ?? (line => console.warn(line));
  let active: Promise<void> | null = null;

  const shutdown = (signal: string): Promise<void> => {
    if (active) return active;
    log(`drive_ingress_shutdown signal=${signal}`);
    active = (async () => {
      try {
        await options.onStop?.();
      } catch {
        log("drive_ingress_shutdown_stop_error");
      }
      await Promise.all((options.servers ?? []).map(server => drainServer(server, graceMs)));
      try {
        await options.afterClose?.();
      } catch {
        log("drive_ingress_shutdown_cleanup_error");
      }
      options.exit?.(0);
    })();
    return active;
  };

  const onSigTerm = () => { void shutdown("SIGTERM"); };
  const onSigInt = () => { void shutdown("SIGINT"); };
  target.on("SIGTERM", onSigTerm);
  target.on("SIGINT", onSigInt);

  return {
    shutdown,
    uninstall: () => {
      target.off("SIGTERM", onSigTerm);
      target.off("SIGINT", onSigInt);
    },
    isShuttingDown: () => active !== null,
  };
}

/** Sleeps up to `ms` milliseconds, resolving immediately if `signal` aborts. */
export function sleepAbortable(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return Promise.resolve();
  return new Promise<void>(resolve => {
    const onAbort = () => {
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal.addEventListener("abort", onAbort, { once: true });
  });
}
