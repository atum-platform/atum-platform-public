"use client";

// Shared building blocks of the owner console v2. Every number-bearing block takes a
// `Freshness` and shows "as of …" (amber when stale) plus, with "Show sources" on,
// the exact source. Missing data renders an em dash with the reason, never a zero.
import { createContext, useContext, useEffect, useState, type CSSProperties, type ReactNode } from "react";
import { Icon } from "@/components/admin-v2/icons";
import { Sparkline } from "@/components/admin-v2/charts";
import { asOfLabel, fmtPct, type Freshness } from "@/lib/admin-v2-view";

// ---------- a shared, ticking clock (relative times stay true without a refresh) ----------

const NowContext = createContext<number | null>(null);

export function NowProvider({ initial, tickMs = 15_000, children }: { initial: number; tickMs?: number | undefined; children: ReactNode }) {
  const [now, setNow] = useState(initial);
  useEffect(() => {
    setNow(Date.now());
    const timer = setInterval(() => setNow(Date.now()), tickMs);
    return () => clearInterval(timer);
  }, [tickMs]);
  return <NowContext.Provider value={now}>{children}</NowContext.Provider>;
}

/** Tests and fixture renders can pin the clock with a fixed provider. */
export function FixedNow({ now, children }: { now: number; children: ReactNode }) {
  return <NowContext.Provider value={now}>{children}</NowContext.Provider>;
}

export function useNow(fallback?: number) {
  const now = useContext(NowContext);
  return now ?? fallback ?? Date.now();
}

const localStamp = new Intl.DateTimeFormat("en-GB", {
  timeZone: "Asia/Ho_Chi_Minh", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
});
export const stamp = (iso: string) => `${localStamp.format(new Date(iso))} ICT`;

// ---------- freshness ----------

export function AsOf({ freshness, prefix }: { freshness: Freshness; prefix?: string | undefined }) {
  const now = useNow();
  const label = asOfLabel(freshness, now);
  const title = freshness.asOf ? `${stamp(freshness.asOf)} · ${freshness.source}` : freshness.source;
  if (freshness.stale || freshness.unavailable) {
    return (
      <span className="asof stale" data-stale="true" title={title}>
        <Icon name="clock" />
        {freshness.unavailable ? "Source not reporting" : "Stale"}{freshness.asOf ? " · " + label : ""}{freshness.staleReason ? ` · ${freshness.staleReason}` : ""}
      </span>
    );
  }
  return <span className="asof" title={title}>{prefix ? `${prefix} ` : null}{label}</span>;
}

export function SourceNote({ freshness, extra }: { freshness: Freshness; extra?: ReactNode | undefined }) {
  return (
    <div className="src" data-source>
      Source: {freshness.source}
      {freshness.asOf ? <> · observed <time dateTime={freshness.asOf}>{stamp(freshness.asOf)}</time></> : <> · observation time unknown</>}
      {freshness.sampled ? " · sampled by provider" : null}
      {freshness.coverageFrom ? <> · covers from {freshness.coverageFrom.slice(0, 10)}</> : null}
      {extra ? <> · {extra}</> : null}
    </div>
  );
}

// ---------- states ----------

export function Skeleton({ width = 64, height = 12 }: { width?: number | string | undefined; height?: number | undefined }) {
  return <span className="sk" aria-hidden style={{ width, height }} />;
}

export function EmptyState({ title, children }: { title: string; children?: ReactNode | undefined }) {
  return (
    <div className="state" role="status">
      <b>{title}</b>
      {children}
    </div>
  );
}

export function PartialNotice({ children }: { children: ReactNode }) {
  return (
    <p className="partial-note" role="status">
      <Icon name="warning" />
      <span>{children}</span>
    </p>
  );
}

// ---------- KPI tiles ----------

export interface KpiTileProps {
  label: ReactNode;
  /** Already formatted number; null renders the missing state. */
  value: ReactNode | null;
  unit?: string | undefined;
  delta?: { text: string; down: boolean } | null;
  sub?: ReactNode | undefined;
  spark?: number[] | undefined;
  adoption?: number[] | undefined;
  freshness: Freshness;
  /** Why the value is missing: shown under the em dash. */
  missingReason?: string | undefined;
  loading?: boolean | undefined;
  bad?: boolean | undefined;
  /** Hide the per-tile as-of line when the row shows one shared line instead. */
  hideAsOf?: boolean | undefined;
}

export function KpiTile({ label, value, unit, delta, sub, spark, adoption, freshness, missingReason, loading, bad, hideAsOf }: KpiTileProps) {
  const missing = !loading && (value === null || value === undefined);
  const degraded = freshness.stale || freshness.unavailable;
  return (
    <div className="kpi" data-kpi data-missing={missing || undefined} data-stale={degraded || undefined}>
      <div className="lab">{label}</div>
      {spark && spark.length > 1 && !loading && !missing ? <span className="spark"><Sparkline values={spark} width={72} height={28} /></span> : null}
      {loading ? (
        <div className="val"><Skeleton width={72} height={24} /></div>
      ) : missing ? (
        <div className="val missing" aria-label="No data">—</div>
      ) : (
        <div className={"val" + (degraded ? " missing" : bad ? " bad" : "")}>{value}{unit ? <small>{unit}</small> : null}</div>
      )}
      {loading ? (
        <div className="sub"><Skeleton width={120} /></div>
      ) : missing ? (
        <div className="sub">{missingReason ?? "No data from this source yet"}</div>
      ) : delta || sub ? (
        <div className="sub">
          {delta ? <span className={`delta${delta.down ? " down" : ""}`}>{delta.text}</span> : null}
          {sub ? <span>{sub}</span> : null}
        </div>
      ) : null}
      {adoption && adoption.length > 0 && !missing && !loading ? <AdoptionBar shares={adoption} /> : null}
      {hideAsOf || loading ? null : <div className="foot"><AsOf freshness={freshness} /></div>}
      <SourceNote freshness={freshness} />
    </div>
  );
}

/** Newest version darkest (light) / lightest (dark): the ink ramp. Shares are 0-100. */
export function AdoptionBar({ shares }: { shares: number[] }) {
  const ramp = ["var(--bar)", "var(--bar-2)", "var(--bar-3)", "var(--bar-4)"];
  return (
    <div className="adopt" role="img" aria-label={`Adoption: ${shares.map((share) => fmtPct(share)).join(", ")}`}>
      {shares.map((share, index) => <i key={index} style={{ width: `${Math.max(0, share)}%`, background: ramp[Math.min(index, ramp.length - 1)] }} />)}
    </div>
  );
}

export function KpiRow({ label, link, freshness, children, count, stripe = false, ariaLabel }: {
  label?: string | undefined;
  link?: { href: string; text: string };
  freshness?: Freshness | undefined;
  children: ReactNode;
  count: number;
  stripe?: boolean | undefined;
  ariaLabel?: string | undefined;
}) {
  return (
    <section aria-label={ariaLabel ?? label}>
      {label ? (
        <h2 className="group-label">
          {label}
          {freshness ? <AsOf freshness={freshness} /> : null}
          {link ? <a href={link.href}>{link.text} →</a> : null}
        </h2>
      ) : null}
      <div className={`card kpis${stripe ? " stripe" : ""}${count === 5 ? " five" : ""}`} style={{ "--n": count } as CSSProperties}>
        {children}
      </div>
    </section>
  );
}

/** Six compact KPIs in one card (Today on Mission control, the People summary). */
export function StatStrip(props: Omit<Parameters<typeof KpiRow>[0], "stripe" | "count"> & { count?: number }) {
  return <KpiRow {...props} count={props.count ?? 6} stripe />;
}

// ---------- section card ----------

export function SectionCard({ title, meta, freshness, actions, children, label, sourceExtra }: {
  title: ReactNode;
  meta?: ReactNode | undefined;
  freshness?: Freshness | undefined;
  actions?: ReactNode | undefined;
  children: ReactNode;
  label?: string | undefined;
  sourceExtra?: ReactNode | undefined;
}) {
  return (
    <section className="card" aria-label={label ?? (typeof title === "string" ? title : undefined)} data-stale={freshness && (freshness.stale || freshness.unavailable) || undefined}>
      <div className="sec-head">
        <h2>{title}</h2>
        {meta ? <span className="meta">{meta}</span> : null}
        {freshness ? <AsOf freshness={freshness} /> : null}
        <span className="spacer" />
        {actions}
      </div>
      {children}
      {freshness ? <SourceNote freshness={freshness} extra={sourceExtra} /> : null}
    </section>
  );
}

// ---------- small controls ----------

export function Seg<T extends string>({ options, value, onChange, label }: {
  options: { key: T; label: string; count?: number | null | undefined }[];
  value: T;
  onChange: (key: T) => void;
  label: string;
}) {
  return (
    <div className="seg" role="group" aria-label={label}>
      {options.map((option) => (
        <button key={option.key} type="button" aria-pressed={option.key === value} onClick={() => onChange(option.key)}>
          {option.label}
          {option.count === null || option.count === undefined ? null : <span className="c">{option.count.toLocaleString("en-GB")}</span>}
        </button>
      ))}
    </div>
  );
}

export type PillTone = "ok" | "warn" | "bad" | "idle";

export function StatusPill({ tone, children }: { tone: PillTone; children: ReactNode }) {
  return (
    <span className={`pill${tone === "bad" ? " bad" : ""}`} data-tone={tone}>
      <span className={`dot ${tone}`} aria-hidden />
      {children}
    </span>
  );
}

export function SevPill({ level }: { level: "P1" | "P2" }) {
  return <span className={`pill sev${level === "P1" ? " bad" : ""}`}>{level}</span>;
}

export function ShareBar({ share }: { share: number }) {
  const clamped = Math.max(0, Math.min(100, share));
  return (
    <span className="share">
      <span className="bar"><i style={{ width: `${clamped}%` }} /></span>
      <span className="pct num">{fmtPct(clamped)}</span>
    </span>
  );
}

// ---------- data table ----------

export interface DataColumn {
  key: string;
  label: string;
  align?: "left" | "right" | undefined;
  className?: string | undefined;
}

export function DataTable({ columns, rows, empty = "Nothing here yet.", label, rowKeys }: {
  columns: DataColumn[];
  rows: ReactNode[][];
  empty?: string | undefined;
  label?: string | undefined;
  rowKeys?: string[] | undefined;
}) {
  if (rows.length === 0) return <EmptyState title={empty} />;
  return (
    <div className="scroll-x">
      <table className="dtable" aria-label={label}>
        <thead>
          <tr>{columns.map((column) => <th key={column.key} className={`${column.align === "right" ? "r" : ""} ${column.className ?? ""}`}>{column.label}</th>)}</tr>
        </thead>
        <tbody>
          {rows.map((row, index) => (
            <tr key={rowKeys?.[index] ?? index}>
              {row.map((cell, i) => <td key={columns[i]?.key ?? i} className={`${columns[i]?.align === "right" ? "r" : ""} ${columns[i]?.className ?? ""}`}>{cell}</td>)}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

// ---------- service card, funnel row ----------

export function ServiceCard({ title, freshness, rows }: {
  title: string;
  freshness: Freshness;
  rows: { name: string; state: PillTone | "unknown"; detail: string }[];
}) {
  return (
    <SectionCard title={title} freshness={freshness}>
      {rows.length === 0 ? <EmptyState title="No checks reported" /> : rows.map((row) => (
        <div className="svc" key={row.name}>
          <span className={`dot ${row.state === "unknown" ? "idle" : row.state}`} aria-label={row.state} />
          <b>{row.name}</b>
          <span>{row.detail}</span>
        </div>
      ))}
    </SectionCard>
  );
}

export function FunnelRow({ label, count, top, previous }: { label: string; count: number; top: number; previous: number | null }) {
  const width = top > 0 ? (count / top) * 100 : 0;
  const ofPrevious = previous && previous > 0 ? (count / previous) * 100 : null;
  return (
    <div className="funnel-row" data-funnel-step>
      <span>{label}</span>
      <span className="bar" aria-hidden><i style={{ width: `${width}%` }} /></span>
      <b className="num" style={{ textAlign: "right", fontWeight: 500 }}>{count.toLocaleString("en-GB")}</b>
      <span className="pct num">{ofPrevious === null ? "" : fmtPct(ofPrevious)}</span>
    </div>
  );
}
