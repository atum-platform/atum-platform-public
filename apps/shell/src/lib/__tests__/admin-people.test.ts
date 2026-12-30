// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  filterPeople,
  loadAdminPeople,
  loadAdminPerson,
  localDay,
  parsePeopleFilters,
  parsePersonCursor,
  peopleQuery,
  resetAdminPeopleCache,
  formatProtons,
  relativeTime,
} from "../admin-people";
import type { AdminRpcClient } from "../admin-dashboard";
import { BAO, CHI, fakeMasRead, ISSUER, LINH, MAS_BAO, peopleReport, personDetail, SUSPENDED } from "../__fixtures__/admin-people";

function client(responses: Record<string, unknown>, calls: string[] = []): AdminRpcClient {
  return { schema: () => ({ rpc: async (fn: string, args: Record<string, unknown>) => {
    calls.push(`${fn}:${JSON.stringify(args)}`);
    const value = responses[fn];
    if (value instanceof Error) return { data: null, error: { message: value.message } };
    return { data: value ?? null, error: null };
  } }) };
}

const mas = (read = fakeMasRead()) => ({ issuer: ISSUER, read, clientLabels: { NATIVE: "Atum for Mac" } });

describe("owner console people loader", () => {
  beforeEach(() => resetAdminPeopleCache());

  it("merges each person's MAS email, username, status and sign-in method from one bulk read", async () => {
    const read = vi.fn(fakeMasRead());
    const directory = await loadAdminPeople(client({ admin_report_people: peopleReport() }), mas(read));
    expect(directory.ok).toBe(true);
    expect(directory.mas).toBe("ok");
    const byId = new Map(directory.rows.map((row) => [row.id, row]));
    expect(byId.get(LINH)).toMatchObject({ email: "linh@example.test", emailSource: "mas", signIn: ["Email"], masUsername: "user-0a1b" });
    expect(byId.get(BAO)).toMatchObject({ email: "bao.nguyen@example.test", signIn: ["Google"] });
    expect(byId.get(CHI)?.masStatus).toBe("locked");
    expect(byId.get(SUSPENDED)).toMatchObject({ email: null, emailSource: null, signIn: [] });
    // One list read per resource, not one per person.
    expect(read).toHaveBeenCalledTimes(4);
  });

  it("never matches a MAS account from another issuer", async () => {
    const report = peopleReport();
    report.people[0]!.issuer = "https://other.example.test/";
    const directory = await loadAdminPeople(client({ admin_report_people: report }), mas());
    expect(directory.rows.find((row) => row.id === LINH)).toMatchObject({ email: "linh.google@example.test", emailSource: "google", signIn: [] });
  });

  it("degrades to pinned Google emails when MAS fails, and does not cache the partial result", async () => {
    const calls: string[] = [];
    const failing = { issuer: ISSUER, read: async () => { throw new Error("mas down"); }, clientLabels: {} };
    const first = await loadAdminPeople(client({ admin_report_people: peopleReport() }, calls), failing);
    expect(first.mas).toBe("unavailable");
    expect(first.rows.find((row) => row.id === LINH)?.email).toBe("linh.google@example.test");
    await loadAdminPeople(client({ admin_report_people: peopleReport() }, calls), failing);
    expect(calls).toHaveLength(2);
  });

  it("caches a complete result for 60 s and reports database failure without its text", async () => {
    const calls: string[] = [];
    let now = 1_000;
    await loadAdminPeople(client({ admin_report_people: peopleReport() }, calls), null, { now: () => now });
    now += 59_000;
    await loadAdminPeople(client({ admin_report_people: peopleReport() }, calls), null, { now: () => now });
    expect(calls).toHaveLength(1);
    now += 2_000;
    const failed = await loadAdminPeople(client({ admin_report_people: new Error("relation atum_private.x does not exist") }, calls), null, { now: () => now });
    expect(failed).toMatchObject({ ok: false, mas: "not_configured", rows: [] });
    expect(JSON.stringify(failed)).not.toContain("atum_private");
    expect(calls[0]).toContain('"p_limit":5000');
  });
});

describe("owner console people filters", () => {
  const rows = () => peopleReport().people.map((facts) => ({ ...facts, email: null, emailSource: null, emails: [] as string[],
    signIn: [] as string[], masStatus: null, masUsername: null }));

  it("searches names without diacritics, @handles, emails, assistants and Team Spaces", () => {
    const people = rows();
    people[3]!.emails = ["bao.nguyen@example.test"];
    const ids = (q: string) => filterPeople(people, { ...parsePeopleFilters({}), q }).map((row) => row.id);
    expect(ids("tran")).toEqual([LINH]);
    expect(ids("@bao")).toEqual([BAO]);
    expect(ids("NGUYEN@EXAMPLE")).toEqual([BAO]);
    expect(ids("mây")).toEqual([CHI]);
    expect(ids("hoa sen")).toEqual([LINH, CHI]);
    expect(ids("43500000-0000-4000-8000-000000000004")).toEqual([SUSPENDED]);
  });

  it("filters by owner-local sign-up dates, cloud presence and activity", () => {
    const people = rows();
    const day = localDay(people[0]!.signed_up_at);
    const ids = (params: Record<string, string>) => filterPeople(people, parsePeopleFilters(params)).map((row) => row.id);
    expect(ids({ from: day, to: day })).toEqual([LINH]);
    expect(ids({ cloud: "yes" })).toEqual([LINH, BAO]);
    expect(ids({ cloud: "no" })).toEqual([CHI, SUSPENDED]);
    expect(ids({ active: "7d" })).toEqual([LINH, CHI]);
    expect(ids({ active: "idle" })).toEqual([SUSPENDED, BAO]);
  });

  it("parses the query defensively and round-trips it", () => {
    const filters = parsePeopleFilters({ q: "  linh ", from: "2026-11-01", to: "nope", cloud: "maybe", billing: "paid", active: "7d", page: "3" });
    expect(filters).toEqual({ q: "linh", from: "2026-11-01", to: null, cloud: "any", active: "7d", page: 3 });
    expect(peopleQuery(filters, { page: 1 })).toBe("?q=linh&from=2026-11-01&active=7d");
    expect(parsePeopleFilters({ page: "-2" }).page).toBe(1);
    expect(peopleQuery(parsePeopleFilters({}))).toBe("");
  });

  it("uses the owner's day for sign-up dates", () => {
    expect(localDay("2026-11-09T17:30:00Z")).toBe("2026-11-10");
    expect(localDay("2026-11-09T16:59:00Z")).toBe("2026-11-09");
  });

  it("formats Protons and relative times", () => {
    expect(formatProtons(100_000_000_000)).toBe("100,000");
    expect(formatProtons(12_340_000)).toBe("12.34");
    expect(relativeTime("2026-11-10T07:00:00Z", Date.parse("2026-11-10T07:30:00Z"))).toBe("30 min ago");
    expect(relativeTime("2026-11-01T07:00:00Z", Date.parse("2026-11-10T07:30:00Z"))).toBe("9 d ago");
  });
});

describe("owner console person loader", () => {
  beforeEach(() => resetAdminPeopleCache());

  it("refuses a malformed id without a database call", async () => {
    const calls: string[] = [];
    expect(await loadAdminPerson(client({}, calls), "../x", null)).toEqual({ ok: false, reason: "not_found" });
    expect(calls).toHaveLength(0);
  });

  it("is not found for a non-person and unavailable on a database error", async () => {
    expect(await loadAdminPerson(client({ admin_user_detail: null }), LINH, null)).toEqual({ ok: false, reason: "not_found" });
    expect(await loadAdminPerson(client({ admin_user_detail: new Error("boom") }), BAO, null)).toEqual({ ok: false, reason: "unavailable" });
  });

  it("passes the cursor and adds MAS facts and sessions for that person only", async () => {
    const calls: string[] = [];
    const read = vi.fn(fakeMasRead());
    const result = await loadAdminPerson(client({ admin_user_detail: personDetail() }, calls), LINH, mas(read),
      { before_at: "2026-11-10T04:30:00.000Z", before_key: "signup:1" });
    expect(calls[0]).toContain('"p_before_key":"signup:1"');
    if (!result.ok) throw new Error("expected a person");
    expect(result.person).toMatchObject({ email: "linh@example.test", masUsername: "user-0a1b" });
    expect(result.sessions?.map((s) => s.device)).toEqual(["Atum for Mac", "Safari on iPhone"]);
    expect(read.mock.calls.every(([route]) => !String(route).includes(MAS_BAO))).toBe(true);
  });

  it("parses only well-formed cursors", () => {
    expect(parsePersonCursor({ before_at: "2026-11-10T04:30:00Z", before_key: "turn:43500000-0000-4000-8000-0000000f0001" }))
      .toEqual({ before_at: "2026-11-10T04:30:00Z", before_key: "turn:43500000-0000-4000-8000-0000000f0001" });
    expect(parsePersonCursor({ before_at: "yesterday", before_key: "turn:1" })).toBeNull();
    expect(parsePersonCursor({ before_at: "2026-11-10T04:30:00Z", before_key: "x'); drop" })).toBeNull();
    expect(parsePersonCursor({})).toBeNull();
  });
});
