import type { ReactNode } from "react";
import { AdminShell } from "@/components/admin-v2/shell";
import type { AdminPageKey } from "@/lib/admin-v2-view";

// Shared building blocks of the owner console (/admin/dashboard, /admin/people,
// /admin/people/[id]): one look across its pages, light and dark (the `admin-console`
// class picks up the scoped dark palette in globals.css).

const number = new Intl.NumberFormat("en-GB");

export function fmt(value: number | null | undefined) {
  return value === null || value === undefined ? "n/a" : number.format(value);
}

export function Card({ title, children, action }: { title: string; children: ReactNode; action?: ReactNode }) {
  return (
    <section className="rounded-2xl border border-line bg-card p-4 shadow-[var(--shadow-card)] sm:p-6">
      <div className="flex items-baseline justify-between gap-3">
        <h2 className="text-sm font-semibold uppercase tracking-widest text-ink-muted">{title}</h2>
        {action}
      </div>
      <div className="mt-4 space-y-5">{children}</div>
    </section>
  );
}

export function Unavailable({ children }: { children?: ReactNode }) {
  return <p className="rounded-xl bg-panel p-3 text-sm text-ink-muted">{children ?? "This section is unavailable right now. Refresh in a minute."}</p>;
}

export function Stat({ label, value, hint }: { label: string; value: ReactNode; hint?: ReactNode | undefined }) {
  return (
    <div className="rounded-xl bg-panel p-3">
      <dt className="text-xs text-ink-muted">{label}</dt>
      <dd className="mt-1 text-xl font-semibold tabular-nums">{value}</dd>
      {hint ? <dd className="mt-0.5 text-xs text-ink-muted">{hint}</dd> : null}
    </div>
  );
}

export function Stats({ children, wide = false }: { children: ReactNode; wide?: boolean }) {
  return <dl className={`grid grid-cols-2 gap-2 sm:grid-cols-3 ${wide ? "lg:grid-cols-6" : "lg:grid-cols-4"}`}>{children}</dl>;
}

export function Bars({ title, rows }: { title: string; rows: { day: string; value: number }[] }) {
  const max = Math.max(1, ...rows.map((row) => row.value));
  return (
    <figure>
      <figcaption className="mb-1 text-xs font-medium text-ink-muted">{title}</figcaption>
      <div className="flex h-16 items-end gap-1" role="img" aria-label={`${title}: ${rows.map((row) => `${row.day} ${row.value}`).join(", ")}`}>
        {rows.map((row) => (
          <div key={row.day} className="flex-1 rounded-sm bg-ink/70" style={{ height: `${Math.max(row.value > 0 ? 6 : 1, Math.round((row.value / max) * 100))}%` }} title={`${row.day}: ${row.value}`} />
        ))}
      </div>
      <div className="mt-1 flex justify-between text-[10px] text-ink-muted"><span>{rows[0]?.day.slice(5)}</span><span>{rows.at(-1)?.day.slice(5)}</span></div>
    </figure>
  );
}

export function Table({ head, rows, empty = "None." }: { head: string[]; rows: ReactNode[][]; empty?: string }) {
  if (rows.length === 0) return <p className="text-sm text-ink-muted">{empty}</p>;
  return (
    <div className="overflow-x-auto">
      <table className="w-full min-w-max text-left text-sm">
        <thead><tr className="text-xs text-ink-muted">{head.map((cell) => <th key={cell} className="py-1 pr-4 font-medium">{cell}</th>)}</tr></thead>
        <tbody>{rows.map((row, index) => (
          <tr key={index} className="border-t border-line">{row.map((cell, i) => <td key={i} className="py-1 pr-4 tabular-nums">{cell}</td>)}</tr>
        ))}</tbody>
      </table>
    </div>
  );
}

export type Tone = "good" | "warn" | "bad" | "info" | "muted";

const TONES: Record<Tone, string> = {
  good: "bg-online/12 text-online",
  warn: "bg-progress/14 text-progress",
  bad: "bg-danger/12 text-danger",
  info: "bg-ink/8 text-ink",
  muted: "bg-panel text-ink-muted",
};

export function Badge({ tone = "muted", children, title }: { tone?: Tone; children: ReactNode; title?: string | undefined }) {
  return <span title={title} className={`inline-flex items-center whitespace-nowrap rounded-full px-2 py-0.5 text-xs font-medium ${TONES[tone]}`}>{children}</span>;
}

export type AdminPage = "mission-control" | "dashboard" | "people" | "reports";

const V2_PAGE: Record<AdminPage, AdminPageKey> = { "mission-control": "mission-control", dashboard: "system", people: "people", reports: "people" };

/** The console frame for older pages (person detail): the v2 shell around the page. */
export function AdminConsole({ current, accountLabel, title, subtitle, extraNav, signOutAction, switchAccountAction, children }: {
  current: AdminPage;
  /** Kept for callers; the v2 rail reads its counts from the Mission control snapshot. */
  badges?: Partial<Record<AdminPage, number>>;
  wide?: boolean;
  accountLabel: string;
  title: ReactNode;
  subtitle?: ReactNode;
  extraNav?: ReactNode;
  signOutAction: () => Promise<never>;
  switchAccountAction: () => Promise<never>;
  children: ReactNode;
}) {
  const renderedAt = Date.now();
  return (
    <AdminShell current={V2_PAGE[current]} title={typeof title === "string" ? title : "Person"} accountLabel={accountLabel}
      status={{ kind: "static", at: new Date(renderedAt).toISOString() }} renderedAt={renderedAt}
      signOutAction={signOutAction} switchAccountAction={switchAccountAction}>
      {typeof title === "string" ? null : <h2 className="text-2xl font-semibold">{title}</h2>}
      {subtitle ? <div className="text-sm text-ink-muted">{subtitle}</div> : null}
      {extraNav}
      {children}
    </AdminShell>
  );
}
