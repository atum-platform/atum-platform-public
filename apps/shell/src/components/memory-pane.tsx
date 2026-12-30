"use client";

import { useCallback, useEffect, useId, useMemo, useRef, useState, type KeyboardEvent as ReactKeyboardEvent } from "react";
import { createPortal } from "react-dom";
import { DeferredStatus } from "./deferred-status";

import { getSpecialistConfig } from "@/lib/specialists/config";

export type MemoryPaneCopy = {
  sharedMemory: string;
  close: string;
  memoryAllApps: string;
  memoryScopeQuestion: (app: string) => string;
  memoryScopeSummary: (entries: number, categories: number) => string;
  memoryManageAccess: (app: string) => string;
  memoryLoading: string;
  memoryEmpty: string;
  memoryLoadFailure: string;
  memoryShowingPrevious: string;
  memoryRetry: string;
  memorySignIn: string;
  memorySignInAction: string;
  memoryOffline: string;
  memoryPartial: (entries: number) => string;
  memoryVersionSkew: string;
  memoryRecordedAt: (time: string, date: string) => string;
  memoryAppClaimedDate: (app: string, date: string) => string;
  memoryAppClaimHint: (app: string) => string;
  memorySource: (app: string, category: string) => string;
  memorySensitiveKicker: string;
  memoryReveal: string;
  memoryHide: string;
  memorySensitiveHidden: string;
  memoryReadOnce: (app: string, date: string) => string;
  memoryReadMany: (app: string, count: number, date: string) => string;
  memoryReadManyAtLeast: (app: string, count: number, date: string) => string;
  memoryNoRecentRead: string;
  memoryDelete: string;
  memoryDeleteTitle: string;
  memoryDeleteBody: string;
  memoryDeleteConfirm: string;
  memoryDeleteFailure: string;
  memoryDeleteRetry: string;
  memoryGrants: string;
  memoryZeroGrantsTitle: string;
  memoryZeroGrantsBody: string;
  memoryChooseGrant: string;
  memoryCategory: (category: string) => string;
  normalMemory: string;
  sensitiveMemory: string;
  sensitiveMemoryConfirm: string;
  memoryGrantFailure: (app: string) => string;
  memoryGrantConfirmed: (app: string) => string;
  memoryReturnConversation: string;
  memoryScopeUnavailable: (app: string) => string;
  memoryRevokeFailure: (app: string, category: string) => string;
  memoryRevokeRetry: string;
  memoryRevokeTitle: (app: string, category: string) => string;
  memoryRevokeNone: (app: string, category: string) => string;
  memoryRevokeMeasured: (app: string, count: number, category: string, date: string) => string;
  memoryRevokeUnknown: string;
  memoryRevokeFuture: string;
  memoryRevokeIrreversible: (app: string) => string;
  memoryGoBack: string;
  memoryRevokeConfirm: string;
  memoryRevokedHeading: string;
  memoryRevokedAt: (time: string, date: string) => string;
  memoryRevokedBlocked: (app: string) => string;
  memoryRevokedNotRecalled: (app: string, count: number) => string;
  memoryRevokedNotRecalledAtLeast: (app: string, count: number) => string;
  memoryRegrant: string;
};

type Entry = {
  id: string;
  content: string;
  category: string;
  sensitivity: string;
  source_app_id: string;
  source_specialist: string;
  source_kind: string;
  source_date: string | null;
  created_at: string;
};
type Grant = {
  app_id: string;
  category: string;
  sensitivity_ceiling: "normal" | "sensitive";
  grant_version: number;
  granted_at: string;
  revoked_at: string | null;
};
type App = { id: string; slug: string; display_name: string; verification_tier: string; status: string };
type Access = { entry_id: string; target_app_id: string; category: string; grant_version: number; read_at: string };
type Payload = { entries: Entry[]; grants: Grant[]; apps: App[]; accesses: Access[] };
type Failure =
  | { kind: "load" }
  | { kind: "delete"; entryId: string }
  | { kind: "grant"; appId: string }
  | { kind: "revoke"; appId: string; category: string };
type Dialog = { kind: "delete"; entry: Entry } | { kind: "revoke"; app: App; grant: Grant };

const KNOWN_CATEGORIES = new Set(["career", "life_event", "preference", "relationship", "concern", "fact", "health", "spiritual"]);
const ENTRY_CAP = 200;
const ACCESS_CAP = 500;

function payloadFrom(value: unknown): Payload | null {
  if (!value || typeof value !== "object") return null;
  const candidate = value as Partial<Payload>;
  if (!Array.isArray(candidate.entries) || !Array.isArray(candidate.grants)
    || !Array.isArray(candidate.apps) || !Array.isArray(candidate.accesses)) return null;
  const record = (item: unknown): item is Record<string, unknown> => Boolean(item) && typeof item === "object";
  const string = (item: Record<string, unknown>, key: string) => typeof item[key] === "string";
  const nullableString = (item: Record<string, unknown>, key: string) => item[key] === null || string(item, key);
  const integer = (item: Record<string, unknown>, key: string) => Number.isSafeInteger(item[key]) && Number(item[key]) >= 0;
  const date = (item: Record<string, unknown>, key: string, nullable = false) => {
    if (nullable && item[key] === null) return true;
    return string(item, key) && !Number.isNaN(Date.parse(item[key] as string));
  };
  if (!candidate.entries.every((item) => record(item)
    && ["id", "content", "category", "sensitivity", "source_app_id", "source_specialist", "source_kind"].every((key) => string(item, key))
    && nullableString(item, "source_date") && date(item, "source_date", true) && date(item, "created_at"))) return null;
  if (!candidate.grants.every((item) => record(item)
    && ["app_id", "category"].every((key) => string(item, key))
    && (item.sensitivity_ceiling === "normal" || item.sensitivity_ceiling === "sensitive")
    && integer(item, "grant_version") && date(item, "granted_at") && nullableString(item, "revoked_at") && date(item, "revoked_at", true))) return null;
  if (!candidate.apps.every((item) => record(item)
    && ["id", "slug", "display_name", "verification_tier", "status"].every((key) => string(item, key)))) return null;
  if (!candidate.accesses.every((item) => record(item)
    && ["entry_id", "target_app_id", "category"].every((key) => string(item, key))
    && integer(item, "grant_version") && date(item, "read_at"))) return null;
  return candidate as Payload;
}

function activeGrant(grants: Grant[], appId: string, category: string): Grant | null {
  return grants.find((grant) => grant.app_id === appId && grant.category === category && grant.revoked_at === null) ?? null;
}

function canRead(entry: Entry, grants: Grant[], appId: string): boolean {
  const grant = activeGrant(grants, appId, entry.category);
  if (!grant) return false;
  return entry.sensitivity === "normal" || grant.sensitivity_ceiling === "sensitive";
}

export function MemoryPane({ copy, locale, scopeRequest, onClose, onReturnToConversation, onModalChange }: {
  copy: MemoryPaneCopy;
  locale: "vi" | "en";
  scopeRequest?: { appSlug: string; appName: string; requestId: number } | null;
  onClose: () => void;
  onReturnToConversation?: () => void;
  onModalChange?: (open: boolean) => void;
}) {
  const [payload, setPayload] = useState<Payload | null>(null);
  const [phase, setPhase] = useState<"loading" | "ready" | "error" | "denied" | "offline">("loading");
  const [failure, setFailure] = useState<Failure | null>(null);
  const [pendingKey, setPendingKey] = useState<string | null>(null);
  const [grantConfirmed, setGrantConfirmed] = useState<string | null>(null);
  const [scopeRequestUnavailable, setScopeRequestUnavailable] = useState(false);
  const [scope, setScope] = useState("all");
  const [revealed, setRevealed] = useState<Set<string>>(() => new Set());
  const [dialog, setDialog] = useState<Dialog | null>(null);
  const payloadRef = useRef<Payload | null>(null);
  const dialogReturnRef = useRef<HTMLElement | null>(null);
  const failureRef = useRef<HTMLElement | null>(null);
  const grantControlsRef = useRef<HTMLDivElement | null>(null);
  const consumedScopeRequestRef = useRef<number | null>(null);
  const headingRef = useRef<HTMLHeadingElement | null>(null);
  const dialogRef = useRef<HTMLDivElement | null>(null);
  const tabRefs = useRef<Record<string, HTMLButtonElement | null>>({});
  const headingId = useId();
  const tabIdPrefix = useId();
  const panelId = `${tabIdPrefix}-panel`;

  const load = useCallback(async () => {
    setPhase((current) => payloadRef.current ? current : "loading");
    setFailure(null);
    const response = await fetch("/api/memory", { cache: "no-store" }).catch(() => null);
    if (!response) {
      setPhase(navigator.onLine === false ? "offline" : "error");
      setFailure({ kind: "load" });
      return;
    }
    if (response.status === 401) {
      payloadRef.current = null;
      setPayload(null);
      setPhase("denied");
      return;
    }
    const parsed = payloadFrom(await response.json().catch(() => null));
    if (!response.ok || !parsed) {
      setPhase("error");
      setFailure({ kind: "load" });
      return;
    }
    payloadRef.current = parsed;
    setPayload(parsed);
    setPhase("ready");
  }, []);

  useEffect(() => {
    const saved = window.localStorage.getItem("atum.memory.scope");
    if (saved) setScope(saved);
    void load();
  }, [load]);
  useEffect(() => {
    const online = () => { void load(); };
    const offline = () => setPhase("offline");
    window.addEventListener("online", online);
    window.addEventListener("offline", offline);
    return () => {
      window.removeEventListener("online", online);
      window.removeEventListener("offline", offline);
    };
  }, [load]);
  useEffect(() => {
    onModalChange?.(Boolean(dialog));
    return () => onModalChange?.(false);
  }, [dialog, onModalChange]);
  useEffect(() => {
    if (!failure || failure.kind === "load") return;
    window.setTimeout(() => failureRef.current?.focus(), 0);
  }, [failure]);

  const apps = useMemo(() => (payload?.apps ?? []).filter((app) => app.status === "active"), [payload]);
  useEffect(() => {
    if (!payload) return;
    if (scope !== "all" && !apps.some((app) => app.id === scope)) {
      setScope("all");
      window.localStorage.removeItem("atum.memory.scope");
    }
  }, [apps, payload, scope]);
  useEffect(() => {
    if (!dialog) return;
    const keepDialogModal = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        setDialog(null);
        return;
      }
      if (event.key !== "Tab") return;
      const focusable = [...(dialogRef.current?.querySelectorAll<HTMLElement>("button:not([disabled]), [href], [tabindex]:not([tabindex='-1'])") ?? [])];
      if (!focusable.length) return;
      const first = focusable[0]!;
      const last = focusable.at(-1)!;
      if (!dialogRef.current?.contains(document.activeElement)) {
        event.preventDefault();
        first.focus();
      } else if (event.shiftKey && document.activeElement === first) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus();
      }
    };
    document.addEventListener("keydown", keepDialogModal, true);
    return () => {
      document.removeEventListener("keydown", keepDialogModal, true);
      window.setTimeout(() => dialogReturnRef.current?.focus(), 0);
    };
  }, [dialog]);
  const appById = useMemo(() => new Map((payload?.apps ?? []).map((app) => [app.id, app])), [payload]);
  const scopedApp = scope === "all" ? null : appById.get(scope) ?? null;
  const entries = useMemo(() => {
    const all = payload?.entries ?? [];
    return scopedApp ? all.filter((entry) => canRead(entry, payload?.grants ?? [], scopedApp.id)) : all;
  }, [payload, scopedApp]);
  const entriesCapped = (payload?.entries.length ?? 0) === ENTRY_CAP;
  const accessesCapped = (payload?.accesses.length ?? 0) === ACCESS_CAP;
  const capped = entriesCapped || accessesCapped;
  const versionSkew = (payload?.entries ?? []).some((entry) => !KNOWN_CATEGORIES.has(entry.category)
    || (entry.sensitivity !== "normal" && entry.sensitivity !== "sensitive"));
  const activeGrants = (payload?.grants ?? []).filter((grant) => grant.revoked_at === null);
  const visibleApps = scopedApp ? [scopedApp] : apps;
  const visibleActiveGrants = activeGrants.filter((grant) => visibleApps.some((app) => app.id === grant.app_id));
  const revokedGrants = (payload?.grants ?? []).filter((grant) => grant.revoked_at !== null && (scope === "all" || grant.app_id === scope));

  useEffect(() => {
    if (!payload || !scopeRequest || consumedScopeRequestRef.current === scopeRequest.requestId) return;
    const app = apps.find((candidate) => candidate.slug === scopeRequest.appSlug);
    consumedScopeRequestRef.current = scopeRequest.requestId;
    setGrantConfirmed(null);
    setScopeRequestUnavailable(false);
    if (!app) {
      setScopeRequestUnavailable(true);
      window.requestAnimationFrame(() => headingRef.current?.focus());
      return;
    }
    setScope(app.id);
    setRevealed(new Set());
    window.requestAnimationFrame(() => {
      const control = [...(grantControlsRef.current?.querySelectorAll<HTMLSelectElement>("select[data-memory-app]") ?? [])]
        .find((candidate) => candidate.dataset.memoryApp === app.id);
      if (control && !control.disabled) control.focus();
      else {
        setScopeRequestUnavailable(true);
        headingRef.current?.focus();
      }
    });
  }, [apps, payload, scopeRequest]);

  function selectScope(next: string) {
    setGrantConfirmed(null);
    setScopeRequestUnavailable(false);
    setScope(next);
    setRevealed(new Set());
    window.localStorage.setItem("atum.memory.scope", next);
  }

  function openDialog(next: Dialog) {
    dialogReturnRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    setDialog(next);
  }

  function onTabKeyDown(event: ReactKeyboardEvent<HTMLButtonElement>, current: string) {
    const ids = ["all", ...apps.map((app) => app.id)];
    const index = ids.indexOf(current);
    const next = event.key === "ArrowRight" ? ids[(index + 1) % ids.length]
      : event.key === "ArrowLeft" ? ids[(index - 1 + ids.length) % ids.length]
        : event.key === "Home" ? ids[0]
          : event.key === "End" ? ids.at(-1)
            : null;
    if (!next) return;
    event.preventDefault();
    selectScope(next);
    tabRefs.current[next]?.focus();
  }

  const formatDate = (value: string) => new Intl.DateTimeFormat(locale, { dateStyle: "medium" }).format(new Date(value));
  const formatTime = (value: string) => new Intl.DateTimeFormat(locale, { timeStyle: "short" }).format(new Date(value));

  function receiptLines(entry: Entry): Array<{ key: string; line: string }> {
    const grouped = new Map<string, Access[]>();
    for (const access of payload?.accesses ?? []) {
      if (access.entry_id !== entry.id) continue;
      const list = grouped.get(access.target_app_id) ?? [];
      list.push(access);
      grouped.set(access.target_app_id, list);
    }
    return [...grouped.entries()].map(([appId, reads]) => {
      const app = appById.get(appId)?.display_name ?? appId;
      const latest = [...reads].sort((left, right) => right.read_at.localeCompare(left.read_at))[0]!;
      const line = accessesCapped ? copy.memoryReadManyAtLeast(app, reads.length, formatDate(latest.read_at))
        : reads.length === 1
        ? copy.memoryReadOnce(app, formatDate(latest.read_at))
        : copy.memoryReadMany(app, reads.length, formatDate(latest.read_at));
      return { key: appId, line };
    });
  }

  async function writeGrant(app: App, category: string, ceiling: "normal" | "sensitive" | null, kind: "grant" | "revoke") {
    const key = `grant:${app.id}:${category}`;
    setGrantConfirmed(null);
    setPendingKey(key);
    setFailure(null);
    const response = await fetch("/api/memory/grants", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ specialist: app.slug, category, sensitivity_ceiling: ceiling }),
    }).catch(() => null);
    setPendingKey(null);
    if (!response?.ok) {
      if (!response && navigator.onLine === false) setPhase("offline");
      setFailure(kind === "revoke" ? { kind: "revoke", appId: app.id, category } : { kind: "grant", appId: app.id });
      return;
    }
    setDialog(null);
    await load();
    if (kind === "grant") setGrantConfirmed(app.display_name);
  }

  async function deleteEntry(entry: Entry) {
    setPendingKey(`delete:${entry.id}`);
    setFailure(null);
    const response = await fetch(`/api/memory/${encodeURIComponent(entry.id)}`, { method: "DELETE" }).catch(() => null);
    setPendingKey(null);
    if (!response?.ok) {
      if (!response && navigator.onLine === false) setPhase("offline");
      setFailure({ kind: "delete", entryId: entry.id });
      setDialog(null);
      return;
    }
    setPayload((current) => {
      const next = current ? { ...current, entries: current.entries.filter((item) => item.id !== entry.id) } : current;
      payloadRef.current = next;
      return next;
    });
    setDialog(null);
  }

  function revocationFacts(app: App, grant: Grant) {
    const matching = (payload?.accesses ?? []).filter((access) => access.target_app_id === app.id && access.category === grant.category);
    return {
      count: new Set(matching.map((access) => access.entry_id)).size,
      latest: [...matching].sort((left, right) => right.read_at.localeCompare(left.read_at))[0]?.read_at ?? null,
    };
  }

  const writesDisabled = phase === "offline";

  return (
    <section aria-labelledby={headingId} className="flex min-h-full flex-col">
      <DeferredStatus message={scopeRequestUnavailable && scopeRequest
        ? copy.memoryScopeUnavailable(scopeRequest.appName)
        : grantConfirmed ? copy.memoryGrantConfirmed(grantConfirmed) : ""} />
      <header aria-hidden={dialog ? true : undefined} inert={dialog ? true : undefined} className="flex items-center justify-between border-b border-line px-[18px] py-[18px]">
        <h1 ref={headingRef} tabIndex={-1} id={headingId} className="text-base font-semibold tracking-[-0.02em] outline-none">{copy.sharedMemory}</h1>
        <button type="button" onClick={onClose} aria-label={copy.close} className="icon-button h-8 w-8">×</button>
      </header>

      <div aria-hidden={dialog ? true : undefined} inert={dialog ? true : undefined} role="tablist" aria-label={copy.sharedMemory} className="dock-tabs mx-3 mt-3 overflow-x-auto">
        {[{ id: "all", name: copy.memoryAllApps }, ...apps.map((app) => ({ id: app.id, name: app.display_name }))].map((tab) => (
          <button
            key={tab.id}
            id={`${tabIdPrefix}-${tab.id}`}
            ref={(node) => { tabRefs.current[tab.id] = node; }}
            type="button"
            role="tab"
            aria-selected={scope === tab.id}
            aria-controls={panelId}
            tabIndex={scope === tab.id ? 0 : -1}
            disabled={phase === "loading" && !payload}
            onClick={() => selectScope(tab.id)}
            onKeyDown={(event) => onTabKeyDown(event, tab.id)}
            className="dock-tab"
          >{tab.name}</button>
        ))}
      </div>

      <div id={panelId} aria-labelledby={`${tabIdPrefix}-${scope}`} aria-hidden={dialog ? true : undefined} inert={dialog ? true : undefined} role="tabpanel" className="min-h-0 flex-1 space-y-3 overflow-y-auto p-3">
        {scopedApp ? (
          <section className="dock-card p-3">
            <h2 className="text-sm font-semibold">{copy.memoryScopeQuestion(scopedApp.display_name)}</h2>
            <p className="mt-1 text-xs text-ink-muted">{copy.memoryScopeSummary(entries.length, activeGrants.filter((grant) => grant.app_id === scopedApp.id).length)}</p>
            <a href="#memory-grants" className="mt-2 inline-block min-h-9 text-xs font-semibold underline underline-offset-2">{copy.memoryManageAccess(scopedApp.display_name)}</a>
          </section>
        ) : null}

        {phase === "loading" && !payload ? <div aria-label={copy.memoryLoading} role="status" className="space-y-2">{[0, 1, 2].map((item) => <div key={item} className="shimmer h-28 rounded-[var(--r-card)]" />)}</div> : null}
        {phase === "denied" ? <div role="status" className="dock-card p-4"><p className="text-sm font-medium">{copy.memorySignIn}</p><a href="/login" className="mt-3 inline-flex min-h-11 items-center font-semibold underline underline-offset-2">{copy.memorySignInAction}</a></div> : null}
        {phase === "offline" ? <p role="status" className="rounded-[var(--r-card)] bg-sunk p-3 text-xs text-ink-muted">{copy.memoryOffline}</p> : null}
        {phase === "error" ? <div role="alert" className="rounded-[var(--r-card)] border border-danger/30 bg-sunk p-3 text-xs text-danger"><p>{copy.memoryLoadFailure}</p>{payload ? <p className="mt-1 text-ink-muted">{copy.memoryShowingPrevious}</p> : null}<button type="button" onClick={() => void load()} className="mt-2 min-h-9 font-semibold underline underline-offset-2">{copy.memoryRetry}</button></div> : null}
        {versionSkew ? <p role="alert" className="rounded-[var(--r-card)] bg-sunk p-3 text-xs text-ink-muted">{copy.memoryVersionSkew}</p> : null}
        {capped ? <p role="status" className="rounded-[var(--r-card)] bg-sunk p-3 text-xs text-ink-muted">{copy.memoryPartial(payload?.entries.length ?? 0)}</p> : null}
        {scopeRequestUnavailable && scopeRequest ? <p className="rounded-[var(--r-card)] border border-line bg-sunk p-3 text-xs leading-relaxed">{copy.memoryScopeUnavailable(scopeRequest.appName)}</p> : null}

        {payload && entries.length === 0 && !scopedApp ? <p className="dock-empty">{copy.memoryEmpty}</p> : null}
        {payload && entries.length > 0 ? <ul className="space-y-2">{entries.map((entry) => {
          const sourceApp = appById.get(entry.source_app_id)?.display_name ?? entry.source_specialist;
          const isSensitive = entry.sensitivity !== "normal";
          const isRevealed = revealed.has(entry.id);
          const receipts = receiptLines(entry);
          const contentId = `memory-content-${entry.id}`;
          return <li key={entry.id} className={`rounded-[var(--r-card)] border p-3 ${isSensitive ? "border-line-strong bg-sunk" : "border-line bg-card"}`}>
            {isSensitive ? <p className="text-[10px] font-semibold uppercase tracking-[0.08em] text-[var(--verify)]">{copy.memorySensitiveKicker}</p> : null}
            <div id={contentId} className="mt-1 grid min-h-12 transition-opacity duration-[var(--dur-fast)] ease-[var(--ease)] motion-reduce:transition-none">
              <p aria-hidden={isSensitive && !isRevealed ? true : undefined} className={`col-start-1 row-start-1 text-sm leading-relaxed ${isSensitive && !isRevealed ? "invisible" : ""}`}>{entry.content}</p>
              {isSensitive && !isRevealed ? <p className="col-start-1 row-start-1 text-xs text-ink-muted">{copy.memorySensitiveHidden}</p> : null}
            </div>
            {isSensitive ? <button type="button" aria-expanded={isRevealed} aria-controls={contentId} onClick={() => setRevealed((current) => { const next = new Set(current); if (next.has(entry.id)) next.delete(entry.id); else next.add(entry.id); return next; })} className="min-h-9 text-xs font-semibold underline underline-offset-2">{isRevealed ? copy.memoryHide : copy.memoryReveal}</button> : null}
            <p className="mt-2 text-[11px] text-ink-muted">{copy.memoryRecordedAt(formatTime(entry.created_at), formatDate(entry.created_at))}</p>
            <p className="mt-1 text-[11px] text-ink-muted">{copy.memorySource(sourceApp, copy.memoryCategory(entry.category))}</p>
            {entry.source_date ? <p title={copy.memoryAppClaimHint(sourceApp)} className="mt-1 text-[11px] text-ink-faint"><span aria-hidden className="mr-1 text-[var(--verify)]">●</span>{copy.memoryAppClaimedDate(sourceApp, formatDate(entry.source_date))}<span className="sr-only"> {copy.memoryAppClaimHint(sourceApp)}</span></p> : null}
            <div className="mt-2 space-y-1">{receipts.length ? receipts.map((receipt) => <p key={receipt.key} className="text-[11px] text-ink-muted">{receipt.line}</p>) : <p className="text-[11px] text-ink-muted">{copy.memoryNoRecentRead}</p>}</div>
            <button type="button" disabled={writesDisabled || pendingKey === `delete:${entry.id}`} onClick={() => openDialog({ kind: "delete", entry })} className="mt-2 min-h-9 text-xs font-semibold text-danger disabled:opacity-50">{copy.memoryDelete}</button>
            {failure?.kind === "delete" && failure.entryId === entry.id ? <div ref={(node) => { failureRef.current = node; }} tabIndex={-1} role="alert" className="mt-2 text-xs text-danger"><p>{copy.memoryDeleteFailure}</p><button type="button" disabled={writesDisabled} onClick={() => openDialog({ kind: "delete", entry })} className="min-h-9 font-semibold underline underline-offset-2 disabled:opacity-50">{copy.memoryDeleteRetry}</button></div> : null}
          </li>;
        })}</ul> : null}

        {payload ? <section id="memory-grants" className="space-y-3 pt-2">
          <h2 className="text-xs font-semibold uppercase tracking-[0.08em] text-ink-muted">{copy.memoryGrants}</h2>
          {grantConfirmed ? <div className="rounded-[var(--r-card)] border border-line bg-sunk p-3 text-xs leading-relaxed"><p>{copy.memoryGrantConfirmed(grantConfirmed)}</p>{onReturnToConversation ? <button type="button" onClick={onReturnToConversation} className="mt-2 min-h-11 font-semibold underline underline-offset-2">{copy.memoryReturnConversation}</button> : null}</div> : null}
          {visibleActiveGrants.length === 0 ? <div className="dock-card p-4"><p className="text-sm font-semibold">{copy.memoryZeroGrantsTitle}</p><p className="mt-2 text-xs leading-relaxed text-ink-muted">{copy.memoryZeroGrantsBody}</p><a href="#memory-grant-controls" className="mt-3 inline-block min-h-9 text-xs font-semibold underline underline-offset-2">{copy.memoryChooseGrant}</a></div> : null}
          <div ref={grantControlsRef} id="memory-grant-controls" className="space-y-3">{visibleApps.map((app) => {
            const configured = getSpecialistConfig(app.slug)?.sharedMemoryCategories ?? [];
            const categories = [...new Set<string>([
              ...configured,
              ...payload.entries.map((entry) => entry.category),
              ...payload.grants.filter((grant) => grant.app_id === app.id).map((grant) => grant.category),
            ])];
            if (!categories.length) return null;
            const appHeadingId = `${tabIdPrefix}-grant-${app.id}`;
            return <div key={app.id} role="group" aria-labelledby={appHeadingId} className="rounded-[var(--r-card)] border border-line p-3"><p id={appHeadingId} className="text-sm font-semibold">{app.display_name}</p>{categories.map((category) => {
              const grant = activeGrant(payload.grants, app.id, category);
              const key = `grant:${app.id}:${category}`;
              return <label key={category} className="mt-2 flex min-h-11 items-center justify-between gap-2 text-xs"><span>{copy.memoryCategory(category)}</span><select value={grant?.sensitivity_ceiling ?? ""} disabled={writesDisabled || pendingKey === key} onChange={(event) => {
                const next = event.target.value as "" | "normal" | "sensitive";
                if (!next && grant) { openDialog({ kind: "revoke", app, grant }); return; }
                if (next === "sensitive" && !window.confirm(copy.sensitiveMemoryConfirm)) return;
                void writeGrant(app, category, next || null, "grant");
              }} data-memory-app={app.id} className="rounded-lg border border-line bg-card px-2 py-1.5"><option value="">—</option><option value="normal">{copy.normalMemory}</option><option value="sensitive">{copy.sensitiveMemory}</option></select></label>;
            })}{failure?.kind === "grant" && failure.appId === app.id ? <p ref={(node) => { failureRef.current = node; }} tabIndex={-1} role="alert" className="mt-2 text-xs text-danger">{copy.memoryGrantFailure(app.display_name)}</p> : null}</div>;
          })}</div>

          {revokedGrants.length ? <div className="space-y-2"><h3 className="text-xs font-semibold uppercase tracking-[0.08em] text-ink-muted">{copy.memoryRevokedHeading}</h3>{revokedGrants.map((grant) => {
            const app = appById.get(grant.app_id);
            if (!app || !grant.revoked_at) return null;
            const facts = revocationFacts(app, grant);
            return <div key={`${grant.app_id}:${grant.category}:${grant.grant_version}`} className="rounded-[var(--r-card)] border border-line bg-sunk p-3"><p className="text-sm font-semibold">{app.display_name} · {copy.memoryCategory(grant.category)}</p><p className="mt-1 text-[11px] text-ink-muted">{copy.memoryRevokedAt(formatTime(grant.revoked_at), formatDate(grant.revoked_at))}</p><p className="mt-1 text-xs">{copy.memoryRevokedBlocked(app.display_name)}</p><p className="mt-1 text-xs text-ink-muted">{accessesCapped ? copy.memoryRevokedNotRecalledAtLeast(app.display_name, facts.count) : copy.memoryRevokedNotRecalled(app.display_name, facts.count)}</p><button type="button" disabled={writesDisabled} onClick={() => { if (grant.sensitivity_ceiling === "sensitive" && !window.confirm(copy.sensitiveMemoryConfirm)) return; void writeGrant(app, grant.category, grant.sensitivity_ceiling, "grant"); }} className="mt-2 min-h-9 text-xs font-semibold underline underline-offset-2 disabled:opacity-50">{copy.memoryRegrant}</button></div>;
          })}</div> : null}
        </section> : null}
      </div>

      {dialog && typeof document !== "undefined" ? createPortal(<div ref={dialogRef} onMouseDown={(event) => { if (event.target === event.currentTarget) event.preventDefault(); }} className="fixed inset-0 z-[60] flex items-center justify-center bg-ink-deep/30 p-3"><section role="alertdialog" aria-modal="true" aria-labelledby="memory-dialog-title" className="w-full max-w-sm rounded-[var(--r-card)] border border-line bg-card p-4 shadow-[var(--lifted-shadow)]">
        {dialog.kind === "delete" ? <><h2 id="memory-dialog-title" className="text-sm font-semibold">{copy.memoryDeleteTitle}</h2><p className="mt-2 text-xs leading-relaxed text-ink-muted">{copy.memoryDeleteBody}</p><div className="mt-4 flex justify-end gap-2"><button autoFocus type="button" onClick={() => setDialog(null)} className="min-h-11 px-3 text-sm font-semibold">{copy.memoryGoBack}</button><button disabled={writesDisabled || pendingKey === `delete:${dialog.entry.id}`} type="button" onClick={() => void deleteEntry(dialog.entry)} className="min-h-11 rounded-lg bg-danger px-3 text-sm font-semibold text-card disabled:opacity-50">{copy.memoryDeleteConfirm}</button></div></>
          : (() => { const facts = revocationFacts(dialog.app, dialog.grant); const retrying = failure?.kind === "revoke" && failure.appId === dialog.app.id && failure.category === dialog.grant.category; return <><h2 id="memory-dialog-title" className="text-sm font-semibold">{copy.memoryRevokeTitle(dialog.app.display_name, copy.memoryCategory(dialog.grant.category))}</h2><p className="mt-2 text-xs leading-relaxed">{accessesCapped ? copy.memoryRevokeUnknown : facts.count === 0 ? copy.memoryRevokeNone(dialog.app.display_name, copy.memoryCategory(dialog.grant.category)) : copy.memoryRevokeMeasured(dialog.app.display_name, facts.count, copy.memoryCategory(dialog.grant.category), formatDate(facts.latest!))}</p><p className="mt-2 text-xs text-ink-muted">{copy.memoryRevokeFuture}</p>{accessesCapped || facts.count > 0 ? <p className="mt-2 text-xs text-ink-muted">{copy.memoryRevokeIrreversible(dialog.app.display_name)}</p> : null}{retrying ? <p ref={(node) => { failureRef.current = node; }} tabIndex={-1} role="alert" className="mt-2 text-xs text-danger">{copy.memoryRevokeFailure(dialog.app.display_name, copy.memoryCategory(dialog.grant.category))}</p> : null}<div className="mt-4 flex justify-end gap-2"><button autoFocus type="button" onClick={() => setDialog(null)} className="min-h-11 px-3 text-sm font-semibold">{copy.memoryGoBack}</button><button disabled={writesDisabled || pendingKey === `grant:${dialog.app.id}:${dialog.grant.category}`} type="button" onClick={() => void writeGrant(dialog.app, dialog.grant.category, null, "revoke")} className="min-h-11 rounded-lg bg-danger px-3 text-sm font-semibold text-card disabled:opacity-50">{retrying ? copy.memoryRevokeRetry : copy.memoryRevokeConfirm}</button></div></>; })()}
      </section></div>, document.body) : null}
    </section>
  );
}
