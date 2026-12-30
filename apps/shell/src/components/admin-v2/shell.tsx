"use client";

// The owner console frame: left rail + one rounded main card with a sticky title band.
// The band carries the live status, the "Data checks" summary of the loader's
// reconciliation, the "Show sources" toggle (off by default) and people search.
import { createContext, useContext, useEffect, useMemo, useState, type ReactNode } from "react";
import { useRouter } from "next/navigation";
import "@/components/admin-v2/admin-v2.css";
import { useVisiblePoll } from "@/components/use-visible-poll";
import { AtumMark, Icon, type IconName } from "@/components/admin-v2/icons";
import { NowProvider, stamp, useNow } from "@/components/admin-v2/primitives";
import type { McReconciliation } from "@/lib/admin-mission-control-types";
import {
  ADMIN_PAGES, PEOPLE_TABS, peopleTabHref, relativeAge, summariseChecks,
  type AdminPageKey, type PeopleTab,
} from "@/lib/admin-v2-view";

export type Theme = "system" | "light" | "dark";

export interface LiveStatus {
  kind: "live" | "stale" | "loading" | "static";
  /** ISO time of the newest successful load. */
  at: string | null;
  note?: string | null | undefined;
}

interface BandState {
  status: LiveStatus;
  reconciliation: McReconciliation | null | undefined;
}

const BandContext = createContext<((next: Partial<BandState>) => void) | null>(null);

/** Live page bodies push their refresh status and newest reconciliation to the band. */
export function useBandUpdate() {
  return useContext(BandContext);
}

function readPref<T extends string>(key: string, allowed: readonly T[], fallback: T): T {
  try {
    const value = window.localStorage.getItem(key);
    return allowed.includes(value as T) ? (value as T) : fallback;
  } catch {
    return fallback;
  }
}

function writePref(key: string, value: string) {
  try { window.localStorage.setItem(key, value); } catch { /* private window: keep in memory */ }
}

const THEME_KEY = "atum-admin-theme";
const SOURCES_KEY = "atum-admin-sources";

const NAV_ICON: Record<AdminPageKey, IconName> = {
  "mission-control": "pulse", people: "people", releases: "box", money: "coins", system: "server",
};

export interface AdminShellProps {
  current: AdminPageKey;
  peopleTab?: PeopleTab | undefined;
  title: string;
  accountLabel: string;
  status: LiveStatus;
  reconciliation?: McReconciliation | null | undefined;
  /** Small counts beside nav entries: open incidents, people, latest version. */
  navCounts?: Partial<Record<AdminPageKey, string | number | null>> | undefined;
  /** Open watchdog items for the rail's health line. */
  watch?: { open: number; titles: string[] } | null;
  openReports?: number | null | undefined;
  renderedAt: number;
  /** Tests and fixture renders start with sources shown / a fixed theme. */
  initialSources?: boolean | undefined;
  initialTheme?: Theme | undefined;
  signOutAction?: (() => Promise<void>) | undefined;
  switchAccountAction?: (() => Promise<void>) | undefined;
  children: ReactNode;
}

export function AdminShell(props: AdminShellProps) {
  const { current, peopleTab, title, accountLabel, navCounts, watch, openReports, renderedAt, signOutAction, switchAccountAction, children } = props;
  const [theme, setTheme] = useState<Theme>(props.initialTheme ?? "system");
  const [sources, setSources] = useState(props.initialSources ?? false);
  const [menu, setMenu] = useState(false);
  // Server props drive the band; a live page body overrides it with its own refresh state.
  const [override, setOverride] = useState<Partial<BandState>>({});

  useEffect(() => {
    if (props.initialTheme === undefined) setTheme(readPref<Theme>(THEME_KEY, ["system", "light", "dark"], "system"));
    if (props.initialSources === undefined) setSources(readPref(SOURCES_KEY, ["on", "off"], "off") === "on");
  }, [props.initialTheme, props.initialSources]);


  const update = useMemo(() => (next: Partial<BandState>) => setOverride((current) => ({ ...current, ...next })), []);
  const band: BandState = { status: override.status ?? props.status, reconciliation: "reconciliation" in override ? override.reconciliation : props.reconciliation };

  const chooseTheme = (next: Theme) => { setTheme(next); writePref(THEME_KEY, next); };
  const toggleSources = () => setSources((value) => { writePref(SOURCES_KEY, value ? "off" : "on"); return !value; });

  return (
    <NowProvider initial={renderedAt}>
      <BandContext.Provider value={update}>
        <div className={`adm admin-console${sources ? " show-src" : ""}`} data-theme={theme === "system" ? undefined : theme}>
          <div className="app">
            <aside className="rail" aria-label="Console">
              <div className="brand"><AtumMark /><b>Atum</b><span className="tag">Admin</span></div>
              <nav className="nav" aria-label="Console pages">
                {ADMIN_PAGES.map((page) => {
                  const count = navCounts?.[page.key];
                  const alert = page.key === "mission-control" && typeof count === "number" && count > 0;
                  return (
                    <div key={page.key} style={{ display: "contents" }}>
                      <a href={page.href} aria-current={page.key === current ? "page" : undefined}>
                        <Icon name={NAV_ICON[page.key]} />
                        {page.label}
                        {count === null || count === undefined || count === "" ? null : (
                          <span className={`count num${alert ? " alert" : ""}`} aria-label={alert ? `${count} open` : undefined}>
                            {typeof count === "number" ? count.toLocaleString("en-GB") : count}
                          </span>
                        )}
                      </a>
                      {page.key === "people" && current === "people" ? PEOPLE_TABS.map((tab) => (
                        <a key={tab.key} className="sub" href={peopleTabHref(tab.key)} aria-current={peopleTab === tab.key ? "page" : undefined}>
                          {tab.label}
                          {tab.key === "reports" && openReports ? <span className="count num">{openReports}</span> : null}
                        </a>
                      )) : null}
                    </div>
                  );
                })}
              </nav>
              <div className="rail-foot">
                {watch && watch.open > 0 ? (
                  <a className="health" href="/admin/mission-control#watchdog">
                    <span className="dot bad" aria-hidden />
                    <span><b>{watch.open} need{watch.open === 1 ? "s" : ""} a look</b>{watch.titles.slice(0, 2).join(" · ")}</span>
                  </a>
                ) : watch ? (
                  <div className="health"><span className="dot ok" aria-hidden /><span><b>All quiet</b>No open watchdog items</span></div>
                ) : null}
                <div className="me">
                  <span className="av sm" aria-hidden>{accountLabel.slice(0, 1).toUpperCase()}</span>
                  <span className="who"><b title={accountLabel}>{accountLabel}</b><span>Owner</span></span>
                  <button type="button" className="iconbtn" aria-label="Account and appearance" aria-expanded={menu} onClick={() => setMenu((open) => !open)}>
                    <Icon name={theme === "dark" ? "moon" : "sun"} />
                  </button>
                  {menu ? (
                    <div className="menu" role="menu" aria-label="Account and appearance">
                      <span className="menu-label">Appearance</span>
                      {(["system", "light", "dark"] as const).map((option) => (
                        <button key={option} type="button" role="menuitemradio" aria-checked={theme === option} onClick={() => chooseTheme(option)}>
                          <Icon name={option === "dark" ? "moon" : option === "light" ? "sun" : "monitor"} className="" />
                          {option === "system" ? "Match system" : option === "light" ? "Light" : "Dark"}
                        </button>
                      ))}
                      {switchAccountAction || signOutAction ? <hr /> : null}
                      {switchAccountAction ? <form action={switchAccountAction}><button type="submit" role="menuitem">Switch account</button></form> : null}
                      {signOutAction ? <form action={signOutAction}><button type="submit" role="menuitem">Sign out</button></form> : null}
                    </div>
                  ) : null}
                </div>
              </div>
            </aside>
            <div className="main">
              <TitleBand title={title} status={band.status} reconciliation={band.reconciliation} sources={sources} onToggleSources={toggleSources} />
              <div className="content">{children}</div>
            </div>
          </div>
        </div>
      </BandContext.Provider>
    </NowProvider>
  );
}

export function LiveStatusLine({ status }: { status: LiveStatus }) {
  const now = useNow();
  if (status.kind === "loading") return <span className="livepill" role="status"><span className="dot idle" aria-hidden />Loading…</span>;
  const when = status.at ? <time dateTime={status.at} title={stamp(status.at)}>{relativeAge(status.at, now)}</time> : "unknown";
  if (status.kind === "stale") {
    return (
      <span className="livepill stale" role="status" data-stale="true">
        <span className="dot warn" aria-hidden />
        Not updating · last good load {when}{status.note ? ` · ${status.note}` : ""}
      </span>
    );
  }
  if (status.kind === "static") {
    return <span className="livepill" role="status"><span className="dot idle" aria-hidden />Loaded {when}{status.note ? ` · ${status.note}` : ""}</span>;
  }
  return (
    <span className="livepill" role="status">
      <span className="dot live" aria-hidden />
      Live · updated {when}{status.note ? ` · ${status.note}` : ""}
    </span>
  );
}

export function DataChecks({ reconciliation }: { reconciliation: McReconciliation | null | undefined }) {
  const now = useNow();
  const summary = summariseChecks(reconciliation, now);
  const icon: IconName = summary.tone === "ok" ? "checkCircle" : summary.tone === "warn" ? "warning" : "clock";
  const body = <><Icon name={icon} /><span>{summary.label}</span></>;
  // A mismatch links to System, where the full reconciliation table lives.
  return summary.tone === "warn" ? (
    <a className="checks-pill warn" href="/admin/system#data-checks" title={summary.title} data-checks="warn">{body}</a>
  ) : (
    <a className={`checks-pill ${summary.tone}`} href="/admin/system#data-checks" title={summary.title} data-checks={summary.tone}>{body}</a>
  );
}

export function TitleBand({ title, status, reconciliation, sources, onToggleSources }: {
  title: string;
  status: LiveStatus;
  reconciliation: McReconciliation | null | undefined;
  sources: boolean;
  onToggleSources: () => void;
}) {
  return (
    <header className="band">
      <h1>{title}</h1>
      <LiveStatusLine status={status} />
      <DataChecks reconciliation={reconciliation} />
      <span className="spacer" />
      <button type="button" className="switch" role="switch" aria-checked={sources} onClick={onToggleSources}>
        <i aria-hidden />Show sources
      </button>
      <form className="field search-hint" role="search" method="get" action="/admin/people">
        <Icon name="search" />
        <input type="search" name="search" placeholder="Find a person by name, @handle or email" aria-label="Find a person" maxLength={100} />
      </form>
    </header>
  );
}

/** Server-rendered console pages re-read their data every minute while visible. */
export function AutoRefresh({ intervalMs = 60_000 }: { intervalMs?: number | undefined }) {
  const router = useRouter();
  useVisiblePoll(() => { router.refresh(); }, intervalMs);
  return null;
}
