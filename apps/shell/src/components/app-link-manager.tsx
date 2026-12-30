"use client";

import { useCallback, useEffect, useRef, useState } from "react";

import { messages, type Locale } from "@/i18n/messages";

type PublicAppState = "never_linked" | "linked" | "unlinked";
type PublicApp = { app_id: string; display_name: string; state: PublicAppState };
type Phase = "loading" | "ready" | "unavailable" | "membership" | "error";
type ActionError = { appId: string; kind: "connect" | "connect_unavailable" | "disconnect" };

const CONNECT_START_PATHS: Record<string, string> = { moon: "/api/moon/connect/start" };

function defaultNavigate(url: string) {
  window.location.assign(url);
}

function publicApps(value: unknown): PublicApp[] | null {
  if (!Array.isArray(value)) return null;
  const apps: PublicApp[] = [];
  for (const item of value) {
    if (item === null || typeof item !== "object" || Array.isArray(item)) return null;
    const record = item as Record<string, unknown>;
    if (
      typeof record.app_id !== "string"
      || typeof record.display_name !== "string"
      || (record.state !== "never_linked" && record.state !== "linked" && record.state !== "unlinked")
    ) return null;
    apps.push({ app_id: record.app_id, display_name: record.display_name, state: record.state });
  }
  return apps;
}

export function AppLinkManager({ navigate = defaultNavigate }: { navigate?: (url: string) => void }) {
  const [locale, setLocale] = useState<Locale>("vi");
  const [phase, setPhase] = useState<Phase>("loading");
  const [apps, setApps] = useState<PublicApp[]>([]);
  const [confirming, setConfirming] = useState<string | null>(null);
  const [pending, setPending] = useState<string | null>(null);
  const [actionError, setActionError] = useState<ActionError | null>(null);
  const disconnectButtons = useRef<Record<string, HTMLButtonElement | null>>({});
  const confirmButton = useRef<HTMLButtonElement | null>(null);
  const copy = messages[locale].appLinks;

  useEffect(() => {
    const saved = window.localStorage.getItem("atum.locale");
    if (saved === "vi" || saved === "en") setLocale(saved);
  }, []);

  const load = useCallback(async () => {
    setPhase("loading");
    setActionError(null);
    try {
      const response = await fetch("/api/identity/apps", { cache: "no-store" });
      if (response.status === 401) {
        navigate("/login?next=%2Flink%2Fapps");
        return;
      }
      if (response.status === 404) { setPhase("unavailable"); return; }
      if (response.status === 403) { setPhase("membership"); return; }
      const body = response.ok ? publicApps(await response.json().catch(() => null)) : null;
      if (!body) { setPhase("error"); return; }
      setApps(body);
      setPhase("ready");
    } catch {
      setPhase("error");
    }
  }, [navigate]);

  useEffect(() => { void load(); }, [load]);

  useEffect(() => {
    if (confirming) confirmButton.current?.focus();
  }, [confirming]);

  function closeConfirmation(appId: string) {
    setConfirming(null);
    window.setTimeout(() => disconnectButtons.current[appId]?.focus(), 0);
  }

  function toggleLocale() {
    const next = locale === "vi" ? "en" : "vi";
    window.localStorage.setItem("atum.locale", next);
    setLocale(next);
  }

  async function disconnect(app: PublicApp) {
    setPending(app.app_id);
    setActionError(null);
    try {
      const response = await fetch(`/api/identity/apps/${encodeURIComponent(app.app_id)}/disconnect`, {
        method: "POST",
        cache: "no-store",
      });
      const body = response.ok
        ? await response.json().catch(() => null) as { state?: unknown } | null
        : null;
      if (body?.state !== "unlinked" && body?.state !== "never_linked") {
        setActionError({ appId: app.app_id, kind: "disconnect" });
        return;
      }
      setApps((current) => current.map((item) => item.app_id === app.app_id
        ? { ...item, state: body.state as "unlinked" | "never_linked" }
        : item));
      setConfirming(null);
    } catch {
      setActionError({ appId: app.app_id, kind: "disconnect" });
    } finally {
      setPending(null);
    }
  }

  async function connect(app: PublicApp) {
    setPending(app.app_id);
    setActionError(null);
    let handedOff = false;
    try {
      const startPath = CONNECT_START_PATHS[app.app_id];
      if (!startPath) {
        setActionError({ appId: app.app_id, kind: "connect_unavailable" });
        return;
      }
      const response = await fetch(startPath, {
        method: "POST",
        cache: "no-store",
      });
      if (response.status === 404 || response.status === 409) {
        setActionError({ appId: app.app_id, kind: "connect_unavailable" });
        return;
      }
      const body = response.ok
        ? await response.json().catch(() => null) as { authorize_url?: unknown } | null
        : null;
      if (typeof body?.authorize_url !== "string") {
        setActionError({ appId: app.app_id, kind: "connect" });
        return;
      }
      navigate(body.authorize_url);
      handedOff = true;
      window.setTimeout(() => setPending((current) => current === app.app_id ? null : current), 10_000);
    } catch {
      setActionError({ appId: app.app_id, kind: "connect" });
    } finally {
      if (!handedOff) setPending(null);
    }
  }

  return (
    <main className="min-h-dvh bg-desk p-5 text-ink sm:p-8">
      <div className="mx-auto w-full max-w-2xl">
        <a href="/" className="inline-flex min-h-11 items-center rounded-lg px-2 text-sm font-medium text-ink-muted hover:bg-hover hover:text-ink">← {copy.back}</a>
        <header className="mt-5">
          <div className="flex items-start justify-between gap-3">
            <div className="flex items-center gap-3">
              <span className="atum-tile h-11 w-11 rounded-[13px]">
                <img src="/brand/atum-mark-on-dark.svg" alt="" className="h-[31px] w-[31px]" />
              </span>
              <div>
                <h1 className="text-xl font-semibold tracking-[-0.02em]">{copy.title}</h1>
                <p className="mt-1 text-sm leading-5 text-ink-muted">{copy.description}</p>
              </div>
            </div>
            <button type="button" onClick={toggleLocale} className="min-h-11 shrink-0 rounded-lg px-3 text-sm font-medium text-ink-muted hover:bg-hover hover:text-ink">{messages[locale].languageToggle}</button>
          </div>
        </header>

        <section className="mt-7">
          {phase === "loading" ? <p role="status" className="rounded-[20px] border border-line bg-card p-5 text-sm text-ink-muted shadow-[var(--shadow-card)]">{copy.loading}</p> : null}
          {phase === "unavailable" ? <Notice message={copy.unavailable} /> : null}
          {phase === "membership" ? <Notice message={copy.membership} /> : null}
          {phase === "error" ? <Notice message={copy.loadError} action={copy.retry} onAction={() => void load()} /> : null}
          {phase === "ready" && apps.length === 0 ? <Notice message={copy.empty} /> : null}
          {phase === "ready" && apps.length > 0 ? (
            <ul className="space-y-3">
              {apps.map((app) => {
                const busy = pending === app.app_id;
                const linked = app.state === "linked";
                return (
                  <li key={app.app_id} className="rounded-[20px] border border-line bg-card p-5 shadow-[var(--shadow-card)]">
                    <div className="flex flex-wrap items-start justify-between gap-4">
                      <div>
                        <h2 className="text-base font-semibold">{app.display_name}</h2>
                        <p className="mt-1 text-sm text-ink-muted">{linked ? copy.connected : app.state === "unlinked" ? copy.disconnected : copy.notConnected}</p>
                      </div>
                      {linked ? (
                        <button
                          ref={(element) => { disconnectButtons.current[app.app_id] = element; }}
                          type="button"
                          disabled={busy || confirming === app.app_id}
                          aria-expanded={confirming === app.app_id}
                          onClick={() => { setConfirming(app.app_id); setActionError(null); }}
                          className="min-h-11 rounded-xl border border-line-strong px-4 text-sm font-semibold text-ink hover:bg-hover disabled:opacity-60"
                        >{copy.disconnect}</button>
                      ) : (
                        <button type="button" disabled={busy} onClick={() => void connect(app)} className="min-h-11 rounded-xl bg-ink px-4 text-sm font-semibold text-white disabled:opacity-60">{busy ? copy.opening : app.state === "unlinked" ? copy.reconnect : copy.connect}</button>
                      )}
                    </div>
                    {confirming === app.app_id && linked ? (
                      <div
                        role="group"
                        aria-labelledby={`disconnect-${app.app_id}-title`}
                        onKeyDown={(event) => { if (event.key === "Escape" && !busy) closeConfirmation(app.app_id); }}
                        className="mt-4 rounded-xl bg-panel p-4"
                      >
                        <p id={`disconnect-${app.app_id}-title`} className="text-sm font-semibold">{copy.disconnectTitle(app.display_name)}</p>
                        <p className="mt-1 text-xs leading-5 text-ink-muted">{copy.disconnectDetail(app.display_name)}</p>
                        <div className="mt-3 flex flex-wrap gap-2">
                          <button ref={confirmButton} type="button" disabled={busy} onClick={() => void disconnect(app)} className="min-h-11 rounded-lg bg-danger px-3 text-sm font-semibold text-white disabled:opacity-60">{busy ? copy.disconnecting : copy.confirmDisconnect}</button>
                          <button type="button" disabled={busy} onClick={() => closeConfirmation(app.app_id)} className="min-h-11 rounded-lg px-3 text-sm font-semibold text-ink-muted hover:bg-hover disabled:opacity-60">{copy.cancel}</button>
                        </div>
                      </div>
                    ) : null}
                    {actionError?.appId === app.app_id ? (
                      <p role="alert" className="mt-3 text-sm text-danger">
                        {actionError.kind === "disconnect" ? copy.disconnectError : actionError.kind === "connect_unavailable" ? copy.connectUnavailable(app.display_name) : copy.connectError}
                      </p>
                    ) : null}
                  </li>
                );
              })}
            </ul>
          ) : null}
        </section>
      </div>
    </main>
  );
}

function Notice({ message, action, onAction }: { message: string; action?: string; onAction?: () => void }) {
  return (
    <div role="status" className="rounded-[20px] border border-line bg-card p-5 shadow-[var(--shadow-card)]">
      <p className="text-sm leading-6 text-ink-muted">{message}</p>
      {action && onAction ? <button type="button" onClick={onAction} className="mt-3 min-h-11 rounded-xl border border-line-strong px-4 text-sm font-semibold hover:bg-hover">{action}</button> : null}
    </div>
  );
}
