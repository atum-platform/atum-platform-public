"use client";

import { useEffect, useRef } from "react";

/**
 * Runs `task` every `intervalMs` while the tab is visible. A hidden tab makes no
 * requests; when it becomes visible again the task runs at once and the timer restarts.
 */
export function useVisiblePoll(task: () => Promise<void> | void, intervalMs: number) {
  const latest = useRef(task);
  latest.current = task;

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | null = null;
    let stopped = false;
    const stop = () => {
      if (timer !== null) clearTimeout(timer);
      timer = null;
    };
    const schedule = () => {
      stop();
      if (stopped || document.hidden) return;
      timer = setTimeout(() => void run(), intervalMs);
    };
    const run = async () => {
      if (stopped || document.hidden) return;
      try {
        await latest.current();
      } finally {
        schedule();
      }
    };
    const onVisibility = () => {
      if (document.hidden) stop();
      else void run();
    };

    schedule();
    document.addEventListener("visibilitychange", onVisibility);
    return () => {
      stopped = true;
      stop();
      document.removeEventListener("visibilitychange", onVisibility);
    };
  }, [intervalMs]);
}
