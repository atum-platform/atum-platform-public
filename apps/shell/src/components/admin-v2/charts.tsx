"use client";

// Ink-only charts: inline SVG bars, an HTML x-axis (labels never stretch with the
// viewBox) and a tooltip on every bar. Colour comes from the --bar ramp only.
import { useState, type ReactNode } from "react";
import { dayAxis } from "@/lib/admin-v2-view";

export function Sparkline({ values, width = 56, height = 18, label }: { values: number[]; width?: number | undefined; height?: number | undefined; label?: string | undefined }) {
  if (values.length < 2) return null;
  const max = Math.max(...values);
  const min = Math.min(...values);
  const span = max - min || 1;
  const step = (width - 4) / (values.length - 1);
  const points = values.map((value, index) => [2 + index * step, height - 3 - ((value - min) / span) * (height - 6)] as const);
  const last = points.at(-1)!;
  return (
    <svg viewBox={`0 0 ${width} ${height}`} width={width} height={height} role={label ? "img" : undefined}
      aria-label={label} aria-hidden={label ? undefined : true} style={{ overflow: "visible" }}>
      <polyline points={points.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ")}
        fill="none" stroke="var(--ink-2)" strokeWidth="1.25" strokeLinejoin="round" strokeLinecap="round" />
      <circle cx={last[0]} cy={last[1]} r="1.8" fill="var(--ink)" />
    </svg>
  );
}

interface Tip { x: number; y: number; body: ReactNode }

function useTip() {
  const [tip, setTip] = useState<Tip | null>(null);
  return { tip, show: (next: Tip) => setTip(next), hide: () => setTip(null) };
}

function AxisLabels({ days }: { days: string[] }) {
  if (days.length === 0) return null;
  const mid = days[Math.floor((days.length - 1) / 2)];
  return (
    <div className="xaxis" aria-hidden>
      <span>{dayAxis(days[0]!)}</span>
      {days.length > 2 && mid ? <span>{dayAxis(mid)}</span> : null}
      <span>{dayAxis(days.at(-1)!)}</span>
    </div>
  );
}

export function BarChart({ rows, label, height = 120, tone = "bar", format = (value) => value.toLocaleString("en-GB"), unit = "" }: {
  rows: { day: string; value: number }[];
  label: string;
  height?: number | undefined;
  tone?: "bar" | "alt" | undefined;
  format?: ((value: number) => string) | undefined;
  unit?: string | undefined;
}) {
  const { tip, show, hide } = useTip();
  const width = Math.max(rows.length * 12, 120);
  const max = Math.max(1, ...rows.map((row) => row.value));
  const slot = width / Math.max(rows.length, 1);
  const gap = Math.min(4, slot * 0.18);
  return (
    <div style={{ position: "relative" }} onMouseLeave={hide}>
      <svg className="chart" viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" height={height}
        role="img" aria-label={`${label}: ${rows.map((row) => `${dayAxis(row.day)} ${format(row.value)}${unit}`).join(", ")}`}>
        <line className="grid" x1="0" x2={width} y1={height / 2} y2={height / 2} vectorEffect="non-scaling-stroke" />
        {rows.map((row, index) => {
          const h = row.value > 0 ? Math.max(2, (row.value / max) * (height - 4)) : 1;
          const x = index * slot + gap / 2;
          return (
            <g key={row.day} data-bar={row.day}
              onMouseEnter={(event) => {
                const box = (event.currentTarget.ownerSVGElement as SVGSVGElement).getBoundingClientRect();
                show({ x: ((x + (slot - gap) / 2) / width) * box.width, y: ((height - h) / height) * box.height - 6,
                  body: <><b>{format(row.value)}{unit}</b> · {dayAxis(row.day)}</> });
              }}>
              <rect className="hit" x={index * slot} y={0} width={slot} height={height} />
              <rect className={`bar${tone === "alt" ? " alt" : ""}`} x={x} y={height - h} width={Math.max(1, slot - gap)} height={h} rx={Math.min(3, slot / 6)}>
                <title>{`${dayAxis(row.day)}: ${format(row.value)}${unit}`}</title>
              </rect>
            </g>
          );
        })}
      </svg>
      <AxisLabels days={rows.map((row) => row.day)} />
      {tip ? <div className="tip" role="tooltip" style={{ left: tip.x, top: tip.y }}>{tip.body}</div> : null}
    </div>
  );
}

const RAMP = ["var(--bar)", "var(--bar-2)", "var(--bar-3)", "var(--bar-4)"];

/** Stacked columns, one series per version; `series` is newest first (darkest). */
export function StackedBarChart({ rows, series, label, height = 150 }: {
  rows: { day: string; values: Record<string, number> }[];
  series: string[];
  label: string;
  height?: number | undefined;
}) {
  const { tip, show, hide } = useTip();
  const width = Math.max(rows.length * 24, 160);
  const totals = rows.map((row) => series.reduce((sum, key) => sum + (row.values[key] ?? 0), 0));
  const max = Math.max(1, ...totals);
  const slot = width / Math.max(rows.length, 1);
  const gap = Math.min(4, slot * 0.1);
  return (
    <div style={{ position: "relative" }} onMouseLeave={hide}>
      <svg className="chart" viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" height={height} role="img"
        aria-label={`${label}. ${rows.map((row, i) => `${dayAxis(row.day)}: ${series.map((key) => `${key} ${row.values[key] ?? 0}`).join(", ")} (total ${totals[i]})`).join("; ")}`}>
        {rows.map((row, index) => {
          let y = height;
          const x = index * slot + gap / 2;
          // Draw oldest at the bottom so the newest version sits on top.
          const ordered = [...series].reverse();
          return (
            <g key={row.day} className="col" data-col={row.day}
              onMouseEnter={(event) => {
                const box = (event.currentTarget.ownerSVGElement as SVGSVGElement).getBoundingClientRect();
                show({ x: ((x + (slot - gap) / 2) / width) * box.width, y: ((height - (totals[index]! / max) * (height - 4)) / height) * box.height - 6,
                  body: <><b>{dayAxis(row.day)}</b> · {series.map((key) => `${key} ${(row.values[key] ?? 0).toLocaleString("en-GB")}`).join(" · ")}</> });
              }}>
              <rect className="hit" x={index * slot} y={0} width={slot} height={height} />
              {ordered.map((key) => {
                const value = row.values[key] ?? 0;
                const h = (value / max) * (height - 4);
                y -= h;
                if (h <= 0) return null;
                const colour = RAMP[Math.min(series.indexOf(key), RAMP.length - 1)];
                return <rect key={key} className="seg-rect" x={x} y={y} width={Math.max(1, slot - gap)} height={Math.max(0, h - 1)} fill={colour} />;
              })}
            </g>
          );
        })}
      </svg>
      <AxisLabels days={rows.map((row) => row.day)} />
      {series.length > 1 ? (
        <div className="legend">
          {series.map((key, index) => <span key={key}><i style={{ background: RAMP[Math.min(index, RAMP.length - 1)], boxShadow: "inset 0 0 0 1px var(--line)" }} />{key}</span>)}
        </div>
      ) : null}
      {tip ? <div className="tip" role="tooltip" style={{ left: tip.x, top: tip.y }}>{tip.body}</div> : null}
    </div>
  );
}
