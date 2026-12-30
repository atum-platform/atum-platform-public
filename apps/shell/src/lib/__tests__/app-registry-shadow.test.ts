// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  flushAppRegistryShadow,
  recordAppRegistryShadow,
  resetAppRegistryShadow,
  type AppRegistryShadowComparison,
} from "../app-registry-shadow";

const VERSION = "22222222-2222-4222-8222-222222222222";
const DIGEST = "a".repeat(64);

function comparison(overrides: Partial<AppRegistryShadowComparison> = {}): AppRegistryShadowComparison {
  return {
    slug: "moon", entryPoint: "resolve", equal: true, projectionEqual: true,
    bundled: { status: "ready", reason: null, app_version_id: VERSION, manifest_digest: DIGEST },
    db: {
      status: "ready", reason: null, app_version_id: VERSION, manifest_digest: DIGEST, source: "db_approval",
      key_id: "reg-2026-12-a", generation: 3, runtime_url_sha256: "b".repeat(64), declarations_digest: "c".repeat(64),
    },
    ...overrides,
  };
}
const missing = (overrides: Partial<AppRegistryShadowComparison> = {}) => comparison({
  equal: false, projectionEqual: null, detail: "resolution",
  db: { status: "feature_unavailable", reason: "registry_approval_missing", app_version_id: VERSION, manifest_digest: DIGEST,
    source: null, key_id: null, generation: null, runtime_url_sha256: null, declarations_digest: null },
  ...overrides,
});

let warn: { mock: { calls: unknown[][] } };
let info: { mock: { calls: unknown[][] } };
const payloads = (spy: { mock: { calls: unknown[][] } }, prefix: string) => spy.mock.calls
  .map(([line]) => String(line)).filter(line => line.startsWith(prefix)).map(line => JSON.parse(line.slice(prefix.length)));
const mismatches = () => payloads(warn, "[app-registry] shadow_mismatch ");
const counts = () => payloads(info, "[app-registry] shadow_counts ");

beforeEach(() => {
  resetAppRegistryShadow();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  info = vi.spyOn(console, "info").mockImplementation(() => {});
});
afterEach(() => { resetAppRegistryShadow(); vi.useRealTimers(); });

describe("shadow counters", () => {
  it("counts per (slug, entry point, equal) and flushes one line for the window", () => {
    const t0 = Date.parse("2026-12-14T00:00:00Z");
    recordAppRegistryShadow(comparison(), t0);
    recordAppRegistryShadow(comparison(), t0 + 1);
    recordAppRegistryShadow(comparison({ entryPoint: "manifest" }), t0 + 2);
    recordAppRegistryShadow(comparison({ slug: "andy" }), t0 + 3);
    recordAppRegistryShadow(missing(), t0 + 4);
    expect(counts()).toEqual([]);
    flushAppRegistryShadow(t0 + 30_000);
    expect(counts()).toEqual([{
      window_started_at: "2026-12-14T00:00:00.000Z", window_ms: 30_000,
      counts: [
        { slug: "moon", entry_point: "resolve", equal: true, count: 2 },
        { slug: "moon", entry_point: "manifest", equal: true, count: 1 },
        { slug: "andy", entry_point: "resolve", equal: true, count: 1 },
        { slug: "moon", entry_point: "resolve", equal: false, count: 1 },
      ],
    }]);
    // An empty window prints nothing.
    flushAppRegistryShadow(t0 + 31_000);
    expect(info).toHaveBeenCalledTimes(1);
  });

  it("flushes the previous window when a record arrives a minute later", () => {
    const t0 = Date.parse("2026-12-14T00:00:00Z");
    recordAppRegistryShadow(comparison(), t0);
    recordAppRegistryShadow(comparison(), t0 + 59_999);
    expect(counts()).toEqual([]);
    recordAppRegistryShadow(comparison(), t0 + 60_000);
    expect(counts()).toHaveLength(1);
    expect(counts()[0].counts).toEqual([{ slug: "moon", entry_point: "resolve", equal: true, count: 2 }]);
    flushAppRegistryShadow(t0 + 60_500);
    expect(counts()[1]).toMatchObject({ window_started_at: "2026-12-14T00:01:00.000Z", counts: [{ count: 1 }] });
  });

  it("a quiet instance still flushes its window after a minute", () => {
    vi.useFakeTimers();
    recordAppRegistryShadow(comparison());
    vi.advanceTimersByTime(59_999);
    expect(counts()).toEqual([]);
    vi.advanceTimersByTime(1);
    expect(counts()).toHaveLength(1);
    // One line per minute per instance: nothing further without new records.
    vi.advanceTimersByTime(600_000);
    expect(info).toHaveBeenCalledTimes(1);
  });

  it("bounds the counters: slugs past the cap share one bucket", () => {
    const t0 = Date.parse("2026-12-14T00:00:00Z");
    for (let index = 0; index < 600; index += 1) recordAppRegistryShadow(comparison({ slug: `app${index}` }), t0);
    flushAppRegistryShadow(t0 + 1);
    const rows = counts()[0].counts as { slug: string; count: number }[];
    expect(rows).toHaveLength(513);
    expect(rows.find(row => row.slug === "other")).toMatchObject({ entry_point: "resolve", equal: true, count: 88 });
  });
});

describe("shadow mismatch line", () => {
  it("prints a mismatch at once with both sides and the registry's evidence", () => {
    recordAppRegistryShadow(missing());
    expect(mismatches()).toEqual([{
      slug: "moon", entry_point: "resolve", detail: "resolution",
      bundled: { status: "ready", reason: null, app_version_id: VERSION, manifest_digest: DIGEST },
      db: { status: "feature_unavailable", reason: "registry_approval_missing", app_version_id: VERSION, manifest_digest: DIGEST,
        source: null, key_id: null, generation: null, runtime_url_sha256: null, declarations_digest: null },
      projection_equal: null,
    }]);
  });

  it("carries the source, key, generation and digests when the registry side was served", () => {
    recordAppRegistryShadow(comparison({ equal: false, projectionEqual: false, entryPoint: "runtime", detail: "runtime_mismatch:runtime_base_url" }));
    expect(mismatches()[0]).toMatchObject({
      entry_point: "runtime", detail: "runtime_mismatch:runtime_base_url", projection_equal: false,
      db: { source: "db_approval", key_id: "reg-2026-12-a", generation: 3, runtime_url_sha256: "b".repeat(64), declarations_digest: "c".repeat(64) },
    });
  });

  it("is rate-limited to once per (slug, entry point) per minute; counters still count", () => {
    const t0 = Date.parse("2026-12-14T00:00:00Z");
    for (let index = 0; index < 5; index += 1) recordAppRegistryShadow(missing(), t0 + index);
    recordAppRegistryShadow(missing({ entryPoint: "manifest" }), t0 + 10);
    recordAppRegistryShadow(missing({ slug: "andy" }), t0 + 11);
    expect(mismatches().map(line => [line.slug, line.entry_point])).toEqual([["moon", "resolve"], ["moon", "manifest"], ["andy", "resolve"]]);
    recordAppRegistryShadow(missing(), t0 + 59_999);
    expect(mismatches()).toHaveLength(3);
    recordAppRegistryShadow(missing(), t0 + 60_000);
    expect(mismatches()).toHaveLength(4);
    expect(counts()[0].counts).toContainEqual({ slug: "moon", entry_point: "resolve", equal: false, count: 6 });
  });

  it("cycling past the key cap cannot evict live limits, and expired slots recover", () => {
    for (let i = 0; i < 1026; i++) recordAppRegistryShadow(missing({ slug: `app${i % 513}` }), 0);
    expect(warn).toHaveBeenCalledTimes(512);
    recordAppRegistryShadow(missing({ slug: "app512" }), 60_000);
    expect(warn).toHaveBeenCalledTimes(513);
    expect(counts()[0].counts.reduce((total: number, row: { count: number }) => total + row.count, 0)).toBe(1026);
  });

  it("prints no request text: a non-slug, an unknown reason and a raw URL never reach the line", () => {
    recordAppRegistryShadow(missing({
      slug: "moon\n[app-registry] shadow_mismatch {}",
      detail: "x\ninjected",
      bundled: { status: "ready\ninjected", reason: "Free Text", app_version_id: "not-a-uuid", manifest_digest: "https://secret.example/path" },
      db: { status: "feature_unavailable", reason: "registry_approval_missing", app_version_id: null, manifest_digest: null,
        source: "db approval", key_id: "key id with spaces", generation: 1.5, runtime_url_sha256: "https://runtime.example",
        declarations_digest: "short" },
    }));
    const line = String(warn.mock.calls[0]![0]);
    expect(line).not.toMatch(/\n|injected|secret\.example|runtime\.example|Free Text/u);
    expect(mismatches()[0]).toEqual({
      slug: "unknown", entry_point: "resolve", detail: "unknown",
      bundled: { status: "unknown", reason: "unknown", app_version_id: null, manifest_digest: null },
      db: { status: "feature_unavailable", reason: "registry_approval_missing", app_version_id: null, manifest_digest: null,
        source: "unknown", key_id: null, generation: null, runtime_url_sha256: null, declarations_digest: null },
      projection_equal: null,
    });
  });

  it("never throws, whatever it is handed", () => {
    expect(() => recordAppRegistryShadow(null as never)).not.toThrow();
    expect(() => recordAppRegistryShadow({ slug: "moon" } as never)).not.toThrow();
  });
});
