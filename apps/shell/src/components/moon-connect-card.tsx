"use client";

import { useEffect, useState } from "react";
import { DeferredStatus } from "./deferred-status";
import { messages, type Locale } from "@/i18n/messages";

type CardState = "hidden" | "available" | "starting" | "error";

export function MoonConnectCard({ enabled }: { enabled: boolean }) {
  const [state, setState] = useState<CardState>("hidden");
  const [locale, setLocale] = useState<Locale>("vi");
  const copy = messages[locale].moonConnect;

  useEffect(() => {
    const saved = window.localStorage.getItem("atum.locale");
    if (saved === "vi" || saved === "en") setLocale(saved);
  }, []);

  useEffect(() => {
    if (!enabled) return;
    let cancelled = false;
    void fetch("/api/moon/connect/candidate", { method: "POST", cache: "no-store" })
      .then(async (response) => response.ok
        ? response.json() as Promise<{ status?: unknown }>
        : null)
      .then((result) => {
        if (!cancelled && result?.status === "available") setState("available");
      })
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, [enabled]);

  useEffect(() => {
    if (state !== "starting") return;
    const recovery = window.setTimeout(() => setState("error"), 10_000);
    return () => window.clearTimeout(recovery);
  }, [state]);

  if (!enabled || state === "hidden") return null;

  async function dismiss() {
    const response = await fetch("/api/moon/connect/dismiss", { method: "POST" }).catch(() => null);
    if (response?.ok) setState("hidden");
    else setState("error");
  }

  async function connect() {
    setState("starting");
    const response = await fetch("/api/moon/connect/start", { method: "POST" }).catch(() => null);
    const result = response?.ok
      ? await response.json().catch(() => null) as { authorize_url?: unknown } | null
      : null;
    if (typeof result?.authorize_url !== "string") {
      setState("error");
      return;
    }
    try {
      window.location.assign(result.authorize_url);
    } catch {
      setState("error");
    }
  }

  return (
    <aside className="fixed right-4 top-4 z-30 w-[min(22rem,calc(100vw-2rem))] rounded-[var(--r-card)] border border-line bg-card p-4 shadow-lg text-ink">
      <p className="text-xs font-semibold uppercase tracking-[0.12em] text-ink-muted">{copy.eyebrow}</p>
      <h2 className="mt-1 text-sm font-semibold">{copy.title}</h2>
      <p className="mt-2 text-xs leading-relaxed text-ink-muted">{copy.description}</p>
      {state === "error" ? <p role="alert" className="mt-2 text-xs text-danger">{copy.error}</p> : null}
      <DeferredStatus
        message={state === "starting" ? copy.starting : ""}
        revision={state === "starting" ? 1 : 0}
      />
      <div className="mt-3 flex flex-wrap gap-2">
        <button
          type="button"
          disabled={state === "starting"}
          onClick={() => void connect()}
          className="min-h-11 rounded-lg bg-ink px-3 text-xs font-semibold text-white disabled:opacity-60"
        >
          {state === "starting" ? copy.starting : copy.connect}
        </button>
        <button
          type="button"
          disabled={state === "starting"}
          onClick={() => void dismiss()}
          className="min-h-11 rounded-lg px-3 text-xs font-semibold text-ink-muted disabled:opacity-60"
        >
          {copy.notNow}
        </button>
      </div>
    </aside>
  );
}
