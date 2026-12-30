import { describe, expect, it, vi } from "vitest";
import type { AdminRpcClient } from "@/lib/admin-dashboard";
import type { AdminMasSource } from "@/lib/admin-people";
import type { McCounts, McPersonRow } from "@/lib/admin-mission-control-types";
import { loadMissionControl, parseMissionControlQuery } from "@/lib/admin-mission-control";

vi.mock("@/lib/admin-mas-auth", () => ({ adminMasReader: () => null }));

const userId = "00000000-0000-4000-8000-000000000001";
const subject = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const joinedAt = "2026-11-30T01:00:00.000Z";
const person: McPersonRow = {
  userId, joinedAt, name: "Linh", handle: "linh", email: "google@example.test",
  lastActiveAt: null, activeNow: false, surface: null, assistants: [], turnsToday: 0,
  lastFailure: null, protons: { balance: 5000, spent7d: 0 }, onboarding: "handle",
  stuck: false, googleConnected: true, apps: [],
};
const counts: McCounts = {
  activeNow: 0, activeToday: 0, newToday: 1, turnsToday: 0,
  failedToday: 0, paidToday: 0, people: 1, generatedAt: joinedAt,
};
const page = {
  rows: [person], total: 1, filterCounts: { all: 1, active_now: 0, failing: 0, new_today: 1, stuck: 0, spent_money: 0 },
  nextCursor: null,
};

const missingReleaseSource = { asOf: null, source: "vendor", status: "unavailable" };
const releases = {
  dmgFetches7d: null, dmgRangeRequests7d: null, firstLaunches7d: null,
  activeInstalls7d: null, adoption: null, dailyFetches: [], versions: [],
  freshness: { downloads: missingReleaseSource, installations: missingReleaseSource, crashFree: missingReleaseSource },
};

function fixtures(issuer: string, source: Record<string, unknown> = {}) {
  const reports: Record<string, unknown> = {
    admin_mc_release_snapshot: releases,
    admin_mc_counts: counts, admin_mc_incidents: [], admin_mc_activity: [],
    admin_mc_people: { ...page, rows: [{ ...person, identities: { [issuer]: subject } }] },
    ...source,
  };
  const rpc = vi.fn(async (name: string, _args: Record<string, unknown>) => {
    if (reports[name] instanceof Error) throw reports[name];
    return { data: reports[name], error: null };
  });
  return { client: { schema: () => ({ rpc }) } satisfies AdminRpcClient, rpc };
}

function fakeMas(issuer: string): AdminMasSource {
  return { issuer, clientLabels: {}, read: vi.fn(async (path: string) => {
    if (path.includes("/user-emails?")) return { data: [{
      id: "01JDRVCMPNXQ7R8S9T0V2W3X4Z", type: "user-email", attributes: { user_id: subject, email: "Linh@example.test" },
    }] };
    return { data: [] };
  }) };
}

describe("Mission Control loader", () => {
  it("applies issuer-scoped email matches before server pagination and strips SQL join metadata", async () => {
    const mas = fakeMas("https://mas.test/");
    const { client, rpc } = fixtures(mas.issuer);
    const query = parseMissionControlQuery(new URLSearchParams({
      search: "LINH@", filter: "active_now", sort: "joined", limit: "25",
      cursor: JSON.stringify({ id: userId, sort: "joined", value: "-1796000400.000000" }),
    }));
    const [snapshot] = await Promise.all([
      loadMissionControl(client, query, mas), loadMissionControl(client, query, mas),
    ]);
    expect(snapshot.partial).toEqual([]);
    expect(snapshot.people.rows).toEqual([{ ...person, email: "linh@example.test" }]);
    expect(mas.read).toHaveBeenCalledTimes(4);
    expect(rpc).toHaveBeenCalledWith("admin_mc_people", {
      p_filter: "active_now", p_search: "LINH@", p_sort: "joined", p_limit: 25,
      p_cursor: { id: userId, value: "-1796000400.000000" },
      p_mas_search: { issuer: mas.issuer, subjects: [subject] },
    });
  });

  it("passes the saved name key through for long display names", async () => {
    const { client, rpc } = fixtures("https://mas.test/");
    const sortName = "a".repeat(256);
    const query = parseMissionControlQuery(new URLSearchParams({
      sort: "name", cursor: JSON.stringify({ id: userId, sort: "name", value: "0", sort_name: sortName }),
    }));
    await loadMissionControl(client, query, null);
    expect(rpc).toHaveBeenCalledWith("admin_mc_people", expect.objectContaining({
      p_cursor: { id: userId, value: "0", sort_name: sortName },
    }));
  });

  it("preserves good sections and Google fallback when MAS and the activity RPC fail", async () => {
    const issuer = "https://unavailable.test";
    const { client } = fixtures(issuer, { admin_mc_activity: new Error("private provider diagnostics") });
    const mas = { ...fakeMas(issuer), read: vi.fn().mockRejectedValue(new Error("private MAS diagnostics")) };
    const snapshot = await loadMissionControl(client, parseMissionControlQuery(new URLSearchParams()), mas);
    expect(snapshot.partial).toEqual(["activity", "email"]);
    expect(snapshot.counts).toEqual(counts);
    expect(snapshot.people.rows).toEqual([person]);
    expect(snapshot.activity).toEqual([]);
  });

  it("uses source time for staleness and keeps missing launch data null", async () => {
    const { client } = fixtures("https://mas.test/", {
      admin_mc_freshness: {
        people: { source: "Synapse", asOf: new Date(Date.now() - 181_000).toISOString(), status: "fresh" },
        counts: { source: "Synapse", asOf: new Date(Date.now() - 20_000).toISOString(), status: "fresh" },
      },
    });
    const snapshot = await loadMissionControl(client, parseMissionControlQuery(new URLSearchParams()), null);
    expect(snapshot.freshness?.people.status).toBe("stale");
    expect(snapshot.freshness?.counts.status).toBe("fresh");
    expect(snapshot.freshness?.activity.status).toBe("unavailable");
    expect(snapshot.releases?.firstLaunches7d).toBeNull();
    expect(snapshot.releases?.freshness.installations.status).toBe("unavailable");
  });

  it("returns recorded reconciliation independently of watchdog incidents", async () => {
    const reconciliation = { checkedAt: joinedAt, metrics: [
      { name: "people", classification: "consistency", checkedAt: joinedAt, computed: 1, independent: 2, tolerance: 0, ok: false },
    ] };
    const query = parseMissionControlQuery(new URLSearchParams());
    const { client } = fixtures("https://mas.test/", { admin_mc_reconciliation_snapshot: reconciliation });
    const snapshot = await loadMissionControl(client, query, null);
    expect(snapshot.reconciliation).toEqual(reconciliation);
    expect(snapshot.incidents).toEqual([]);
    const failed = fixtures("https://mas.test/", { admin_mc_reconciliation_snapshot: new Error("private diagnostics") });
    expect((await loadMissionControl(failed.client, query, null)).reconciliation).toBeNull();
  });

  it("never joins identities from another MAS issuer and restarts an invalid cursor", async () => {
    const { client, rpc } = fixtures("https://another.test");
    const query = parseMissionControlQuery(new URLSearchParams({ cursor: "invalid", limit: "999" }));
    const snapshot = await loadMissionControl(client, query, fakeMas("https://issuer-check.test"));
    expect(snapshot.people.rows).toEqual([person]);
    expect(rpc).toHaveBeenCalledWith("admin_mc_people", expect.objectContaining({ p_cursor: null, p_limit: 100 }));
  });
});
