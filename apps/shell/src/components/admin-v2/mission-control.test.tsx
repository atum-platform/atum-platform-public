import { act, cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { httpMcFetchers, MissionControlLive, PeopleDirectoryLive, type McFetchers } from "@/components/admin-v2/mission-control";
import { FixedNow } from "@/components/admin-v2/primitives";
import { AdminShell } from "@/components/admin-v2/shell";
import { MC_EVENTS, MC_FIXTURE_NOW, MC_PEOPLE, mcFixturePeople } from "@/lib/__fixtures__/mission-control";
import { V2_FRESHNESS, v1Snapshot, v2Snapshot } from "@/lib/__fixtures__/admin-v2";
import type { V2Snapshot } from "@/lib/admin-v2-adapter";
import { MC_ACTIVITY_POLL_MS, MC_SNAPSHOT_POLL_MS, type McQuery } from "@/lib/admin-mission-control-view";
import { freshness } from "@/lib/admin-v2-view";

const baseQuery: McQuery = { filter: "all", search: "", sort: "last_active", cursor: null };
const clockNow = () => MC_FIXTURE_NOW;

function fakeFetchers(overrides: Partial<McFetchers> = {}) {
  return {
    snapshot: vi.fn(async (query: McQuery) => v2Snapshot(query)),
    people: vi.fn(async (query: McQuery) => mcFixturePeople(query)),
    activity: vi.fn(async () => MC_EVENTS),
    ...overrides,
  } satisfies McFetchers;
}

function mount(initial: V2Snapshot = v2Snapshot(), fetchers = fakeFetchers(), query = baseQuery) {
  render(
    <AdminShell current="mission-control" title="Mission control" accountLabel="Atum account · 11111111" renderedAt={MC_FIXTURE_NOW}
      status={{ kind: "live", at: initial.counts.generatedAt }} initialTheme="light" initialSources={false}>
      <FixedNow now={MC_FIXTURE_NOW}>
        <MissionControlLive initial={initial} initialQuery={query} fetchers={fetchers} clockNow={clockNow} />
      </FixedNow>
    </AdminShell>,
  );
  return fetchers;
}

const peopleRegion = () => screen.getByRole("region", { name: "People" });
const peopleRows = () => within(peopleRegion()).getAllByRole("row").slice(1);
const rowFor = (name: string) => peopleRows().find((row) => row.textContent?.includes(name))!;
const activity = () => screen.getByRole("region", { name: "Activity" });
const events = () => Array.from(activity().querySelectorAll<HTMLElement>("[data-event]"));

let hidden = false;
beforeEach(() => {
  hidden = false;
  Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("Mission control v2", () => {
  it("polls all reports inside the owner session cookie path", async () => {
    const fetch = vi.fn(async () => Response.json({}));
    vi.stubGlobal("fetch", fetch);
    const query = { ...baseQuery, cursor: "next" };
    await httpMcFetchers.snapshot(query);
    await httpMcFetchers.people(query);
    await httpMcFetchers.activity();
    expect(fetch.mock.calls).toEqual([
      ["/admin/mission-control/api/snapshot", expect.objectContaining({ credentials: "same-origin" })],
      ["/admin/mission-control/api/people?cursor=next", expect.objectContaining({ credentials: "same-origin" })],
      ["/admin/mission-control/api/activity", expect.objectContaining({ credentials: "same-origin" })],
    ]);
  });

  it("shows the watchdog P1 first with a profile link, the live counts and each person once", () => {
    mount();
    const watch = screen.getByRole("region", { name: "Watchdog" });
    const rows = within(watch).getAllByRole("listitem");
    expect(rows[0]!.textContent).toContain("P1");
    expect(rows[0]!.querySelector("a")!.getAttribute("href")).toBe(`/admin/people/${MC_PEOPLE[0]!.userId}`);
    expect(within(watch).getByText("2 open")).toBeTruthy();
    expect(screen.getByRole("region", { name: "Live counts" }).textContent).toContain("2,877");
    expect(peopleRows()).toHaveLength(MC_PEOPLE.length);
    expect(rowFor("Linh A.").getAttribute("href")).toBe(`/admin/people/${MC_PEOPLE[0]!.userId}`);
    expect(rowFor("Linh A.").textContent).toContain("linh@example.com");
    expect(rowFor("Linh A.").textContent).toContain("−12,900 · 7d");
    expect(rowFor("Linh A.").textContent).toContain("provider timeout");
  });

  it("renders unknowns as a quiet dash, never as invented values", () => {
    mount();
    const tuan = rowFor("Tuấn B.");
    expect(tuan.querySelector(".c-dev")!.textContent).toBe("—");
    expect(tuan.querySelector(".c-ag")!.textContent).toBe("—");
    expect(tuan.textContent).toContain("no handle yet");
    expect(tuan.textContent).toContain("No handle yet");
    const unknown = within(rowFor("@namd.sample")).getByLabelText("Nam, status —");
    expect(unknown.querySelector("[data-status]")).toBeNull();
    expect(within(rowFor("Linh A.")).getByLabelText("Mai, down").querySelector("[data-status='down']")).toBeTruthy();
  });

  it("puts 'as of' on every tile and section, and sources only when the toggle is on", () => {
    mount();
    const tiles = document.querySelectorAll("[data-kpi]");
    expect(tiles.length).toBe(10);
    for (const section of ["Watchdog", "People", "Activity"]) {
      expect(within(screen.getByRole("region", { name: section })).getAllByText(/as of /).length).toBeGreaterThan(0);
    }
    expect(screen.getByRole("region", { name: "Live counts" }).textContent).toContain("as of just now");
    const root = document.querySelector(".adm")!;
    expect(root.classList.contains("show-src")).toBe(false);
    fireEvent.click(screen.getByRole("switch", { name: "Show sources" }));
    expect(root.classList.contains("show-src")).toBe(true);
    expect(document.body.textContent).toContain(V2_FRESHNESS.counts.source);
    expect(document.body.textContent).toContain("Cloudflare zone GraphQL");
  });

  it("marks a section stale when the loader says so, and says why tiles are missing", () => {
    mount(v2Snapshot({}, {
      freshness: { ...V2_FRESHNESS, counts: { ...V2_FRESHNESS.counts, status: "stale", asOf: new Date(MC_FIXTURE_NOW - 3 * 3_600_000).toISOString() } },
      releases: null,
    }));
    const today = screen.getByRole("region", { name: "Live counts" });
    expect(today.querySelector("[data-stale='true']")!.textContent).toContain("Stale · as of 3 h ago");
    const releases = screen.getByRole("region", { name: "Releases" });
    expect(releases.querySelectorAll("[data-missing]").length).toBe(4);
    expect(releases.textContent).toContain("Download collector not reporting yet");
    expect(releases.textContent).not.toMatch(/\b0\b/);
  });

  it("shows the Data checks result in the title band, linking a mismatch to System", () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(MC_FIXTURE_NOW);
    const checkedAt = new Date(MC_FIXTURE_NOW).toISOString();
    mount(v2Snapshot({}, { incidents: [], reconciliation: { checkedAt, metrics: [
      { name: "Active today", classification: "independent", checkedAt, computed: 12, independent: 11, tolerance: 0, ok: false },
    ] } }));
    const pill = document.querySelector("[data-checks]")!;
    expect(pill.textContent).toBe("1 independent check mismatched · Active today");
    expect(pill.getAttribute("href")).toBe("/admin/system#data-checks");
    cleanup();
    mount();
    expect(document.querySelector("[data-checks]")!.textContent).toMatch(/^Checks matched /);
    cleanup();
    mount(v2Snapshot({}, { reconciliation: null }));
    expect(document.querySelector("[data-checks]")!.textContent).toBe("Data checks not run yet");
  });

  it("de-emphasizes unavailable sources and explains failure and answer coverage", () => {
    const unavailable = (source: string) => ({ source, asOf: null, status: "unavailable" as const });
    mount(v2Snapshot({}, {
      freshness: { ...V2_FRESHNESS, counts: unavailable("counts"), people: unavailable("people"), activity: unavailable("activity") },
      releases: null,
    }));
    const today = screen.getByRole("region", { name: "Live counts" });
    expect(today.querySelector(".kpi[data-stale] .val.missing")).not.toBeNull();
    expect(today.textContent).toContain("Source not reporting");
    expect(today.textContent).toContain("App + legacy failures · native not measured");
    expect(today.textContent).toContain("Answers in encrypted rooms not measured");
    expect(today.textContent).not.toContain("% of turns");
    for (const name of ["People", "Activity", "Releases"]) {
      expect(screen.getByRole("region", { name }).textContent).toContain("Source not reporting");
    }
  });

  it("judges source freshness by the collector cadence and independent checks by age", () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(MC_FIXTURE_NOW);
    const checkedAt = new Date(MC_FIXTURE_NOW - 90_000).toISOString();
    const older = new Date(MC_FIXTURE_NOW - 16 * 60_000).toISOString();
    const metric = { name: "wallet balance", checkedAt, classification: "independent" as const, computed: 2, independent: 2, tolerance: 0, ok: true };
    const snapshot = v2Snapshot({}, {
      freshness: { ...V2_FRESHNESS, activity: { ...V2_FRESHNESS.activity, asOf: checkedAt } },
      reconciliation: { checkedAt, metrics: [metric, { ...metric, name: "People", checkedAt: older, classification: "consistency", ok: false }] },
    });
    mount(snapshot);
    expect(screen.getByRole("region", { name: "Activity" }).getAttribute("data-stale")).toBeNull();
    expect(document.querySelector("[data-checks]")?.textContent).toMatch(/^Checks matched /);
    cleanup();
    mount({ ...snapshot, reconciliation: { checkedAt, metrics: [metric, { ...metric, name: "DMG fetches", checkedAt: older }] } });
    expect(document.querySelector("[data-checks]")?.textContent).toBe("Data checks not running");
    expect(document.querySelector("[data-checks]")?.getAttribute("data-checks")).toBe("warn");
  });

  it("falls back to the legacy sources when the loader has no freshness yet", () => {
    mount(v1Snapshot());
    fireEvent.click(screen.getByRole("switch", { name: "Show sources" }));
    expect(document.body.textContent).toContain("atum.admin_mc_counts (Supabase)");
    expect(screen.getByRole("region", { name: "Releases" }).querySelectorAll("[data-missing]").length).toBe(4);
  });

  it("filters through the server with counts on every chip and keeps the URL in step", async () => {
    const fetchers = mount();
    const failing = within(peopleRegion()).getByRole("button", { name: /Failing/ });
    expect(failing.textContent).toContain("2");
    expect(within(peopleRegion()).getByRole("button", { name: /Paid top-up/ })).toBeTruthy();
    expect(within(peopleRegion()).queryByRole("button", { name: /Spent money/ })).toBeNull();
    await act(async () => { fireEvent.click(failing); });
    expect(fetchers.snapshot).toHaveBeenLastCalledWith({ ...baseQuery, filter: "failing" });
    expect(failing.getAttribute("aria-pressed")).toBe("true");
    expect(peopleRows().map((row) => row.querySelector(".nm b")!.textContent)).toEqual(["Linh A.", "Hà C."]);
    expect(window.location.search).toBe("?filter=failing");
  });

  it("debounces search and sends it with the current filter", async () => {
    vi.useFakeTimers();
    const fetchers = mount();
    fireEvent.change(screen.getByLabelText("Search people"), { target: { value: "minhk" } });
    expect(fetchers.snapshot).not.toHaveBeenCalled();
    await act(async () => { await vi.advanceTimersByTimeAsync(350); });
    expect(fetchers.snapshot).toHaveBeenLastCalledWith({ ...baseQuery, search: "minhk" });
    expect(peopleRows()).toHaveLength(1);
  });

  it("sorts by the clicked column and marks it", async () => {
    const fetchers = mount();
    await act(async () => { fireEvent.click(screen.getByRole("button", { name: "Protons" })); });
    expect(fetchers.snapshot).toHaveBeenLastCalledWith({ ...baseQuery, sort: "protons" });
    expect(screen.getByRole("button", { name: /Protons ↓/ }).closest("[role=columnheader]")!.getAttribute("aria-sort")).toBe("descending");
    expect(peopleRows()[0]!.querySelector(".nm b")!.textContent).toBe("Minh K.");
  });

  it("shows a partial note for sections the loader could not read, and keeps the rest working", () => {
    mount(v2Snapshot({}, { partial: ["activity", "counts", "incidents", "email"], activity: [], incidents: [] }));
    expect(screen.getByText(/Couldn.t load activity/).textContent).toContain("14:30");
    expect(screen.getByText(/Couldn.t load the live counts/)).toBeTruthy();
    expect(screen.getByText(/emails come from MAS/)).toBeTruthy();
    expect(screen.getByText(/Couldn.t load the watchdog/)).toBeTruthy();
    expect(screen.queryByText("All quiet")).toBeNull();
    expect(screen.getByRole("region", { name: "Live counts" }).textContent).not.toContain("2,877");
    expect(peopleRows().length).toBeGreaterThan(0);
  });

  it("filters the activity stream, groups it, and highlights only the newest event", () => {
    mount();
    expect(events()).toHaveLength(MC_EVENTS.length);
    expect(within(activity()).getByText("Now")).toBeTruthy();
    expect(within(activity()).getByText("Moon")).toBeTruthy();
    expect(events().filter((item) => item.dataset.fresh)).toHaveLength(1);
    fireEvent.click(within(activity()).getByRole("button", { name: "Money" }));
    expect(events().map((item) => item.textContent)).toEqual([expect.stringContaining("topped up"), expect.stringContaining("top-up not credited")]);
    fireEvent.click(within(activity()).getByRole("button", { name: "Problems" }));
    expect(events()).toHaveLength(MC_EVENTS.filter((event) => event.problem).length);
  });

  it("polls activity every 15 s and the snapshot every 60 s, and stops while the tab is hidden", async () => {
    vi.useFakeTimers();
    const newer = { ...MC_EVENTS[0]!, id: "e0", at: new Date(MC_FIXTURE_NOW).toISOString(), detail: "quota" };
    const fetchers = mount(undefined, fakeFetchers({ activity: vi.fn(async () => [newer, ...MC_EVENTS]) }));

    await act(async () => { await vi.advanceTimersByTimeAsync(MC_ACTIVITY_POLL_MS); });
    expect(fetchers.activity).toHaveBeenCalledTimes(1);
    expect(events().filter((item) => item.dataset.fresh).map((item) => item.textContent)).toEqual([expect.stringContaining("quota")]);

    await act(async () => { await vi.advanceTimersByTimeAsync(MC_SNAPSHOT_POLL_MS - MC_ACTIVITY_POLL_MS); });
    expect(fetchers.snapshot).toHaveBeenCalledTimes(1);
    const activityCalls = vi.mocked(fetchers.activity).mock.calls.length;

    hidden = true;
    await act(async () => { document.dispatchEvent(new Event("visibilitychange")); });
    await act(async () => { await vi.advanceTimersByTimeAsync(MC_SNAPSHOT_POLL_MS * 3); });
    expect(fetchers.activity).toHaveBeenCalledTimes(activityCalls);
    expect(fetchers.snapshot).toHaveBeenCalledTimes(1);

    hidden = false;
    await act(async () => { document.dispatchEvent(new Event("visibilitychange")); });
    expect(fetchers.activity).toHaveBeenCalledTimes(activityCalls + 1);
    expect(fetchers.snapshot).toHaveBeenCalledTimes(2);
  });

  it("keeps the last data and turns the band stale when the snapshot refresh fails", async () => {
    vi.useFakeTimers();
    mount(undefined, fakeFetchers({ snapshot: vi.fn(async () => { throw new Error("down"); }), activity: vi.fn(async () => { throw new Error("down"); }) }));
    await act(async () => { await vi.advanceTimersByTimeAsync(MC_SNAPSHOT_POLL_MS); });
    expect(screen.getByText(/Couldn.t load activity/)).toBeTruthy();
    expect(events()).toHaveLength(MC_EVENTS.length);
    const band = document.querySelector(".band")!;
    expect(band.querySelector("[data-stale='true']")!.textContent).toContain("Not updating");
    expect(screen.getByRole("region", { name: "Live counts" }).textContent).toContain("2,877");
  });
});

describe("People directory", () => {
  const peopleF = freshness(V2_FRESHNESS.people, { asOf: null, source: "x" });

  it("loads more people with the cursor, appends them, and refreshes the first page every 60 s until hidden", async () => {
    vi.useFakeTimers();
    const fetchers = fakeFetchers({ people: vi.fn(async (query: McQuery) => mcFixturePeople({ ...query, pageSize: 4 })) });
    render(<FixedNow now={MC_FIXTURE_NOW}><PeopleDirectoryLive initial={mcFixturePeople({ pageSize: 4 })} initialQuery={baseQuery} initialFreshness={peopleF} fetchers={fetchers} /></FixedNow>);
    expect(peopleRows()).toHaveLength(4);
    await act(async () => { fireEvent.click(screen.getByRole("button", { name: "Show more" })); });
    expect(fetchers.people).toHaveBeenCalledWith({ ...baseQuery, cursor: "4" });
    expect(peopleRows()).toHaveLength(MC_PEOPLE.length);
    expect(screen.queryByRole("button", { name: "Show more" })).toBeNull();

    await act(async () => { await vi.advanceTimersByTimeAsync(MC_SNAPSHOT_POLL_MS); });
    expect(fetchers.people).toHaveBeenCalledTimes(2);
    expect(peopleRows()).toHaveLength(MC_PEOPLE.length); // a refresh keeps the extra pages
    hidden = true;
    await act(async () => { document.dispatchEvent(new Event("visibilitychange")); });
    await act(async () => { await vi.advanceTimersByTimeAsync(MC_SNAPSHOT_POLL_MS * 3); });
    expect(fetchers.people).toHaveBeenCalledTimes(2);
  });

  it("shows the empty state when nobody matches", () => {
    render(<FixedNow now={MC_FIXTURE_NOW}><PeopleDirectoryLive initial={mcFixturePeople({ search: "nobody-at-all" })} initialQuery={baseQuery} initialFreshness={peopleF} fetchers={fakeFetchers()} /></FixedNow>);
    expect(screen.getByText("No one matches")).toBeTruthy();
  });
});

describe("Console shell", () => {
  it("switches appearance from the account menu and offers switch account and sign out", () => {
    const signOut = vi.fn(async () => undefined);
    render(
      <AdminShell current="system" title="System" accountLabel="@minh" renderedAt={MC_FIXTURE_NOW} status={{ kind: "static", at: null }}
        initialTheme="system" initialSources={false} signOutAction={signOut} switchAccountAction={signOut}>
        <p>body</p>
      </AdminShell>,
    );
    const root = document.querySelector(".adm")!;
    expect(root.getAttribute("data-theme")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Account and appearance" }));
    fireEvent.click(screen.getByRole("menuitemradio", { name: "Dark" }));
    expect(root.getAttribute("data-theme")).toBe("dark");
    expect(screen.getByRole("menuitem", { name: "Sign out" })).toBeTruthy();
    expect(screen.getByRole("menuitem", { name: "Switch account" })).toBeTruthy();
    expect(screen.getByRole("link", { name: /System/ }).getAttribute("aria-current")).toBe("page");
    expect(document.querySelector("[data-checks]")!.textContent).toBe("Data checks not run yet");
  });
});
