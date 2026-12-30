// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { MAS_ADMIN_READ_ROUTE } from "../matrix-authority";
import { masDirectoryFrom, readMasDirectory, readMasPerson, userAgentLabel, type MasAdminRead } from "../admin-people-mas";

const ULID = (n: number) => `01JDRVCMPNXQ7R8S9T0V2W${String(n).padStart(4, "0")}`;
const user = (n: number, extra: Record<string, unknown> = {}) => ({ type: "user", id: ULID(n),
  attributes: { username: `user-${n}`, created_at: "2026-11-01T01:02:03Z", locked_at: null, deactivated_at: null, ...extra } });
const email = (n: number, owner: number, address: string) => ({ type: "user-email", id: ULID(5000 + n),
  attributes: { user_id: ULID(owner), email: address, created_at: "2026-11-01T01:02:03Z" } });
const link = (n: number, owner: number, provider: number) => ({ type: "upstream-oauth-link", id: ULID(7000 + n),
  attributes: { user_id: ULID(owner), provider_id: ULID(9000 + provider), subject: "secret-subject" } });
const provider = (n: number, issuer: string, human?: string) => ({ type: "upstream-oauth-provider", id: ULID(9000 + n),
  attributes: { issuer, human_name: human ?? null } });

/** A fake MAS admin API: lists page by `page[after]` and `page[first]`, like MAS. */
function fakeMas(lists: Record<string, unknown[]>, single: Record<string, unknown> = {}) {
  const calls: string[] = [];
  const read: MasAdminRead = async (route) => {
    calls.push(route);
    expect(MAS_ADMIN_READ_ROUTE.test(route)).toBe(true);
    const url = new URL(route, "https://mas.test");
    const resource = url.pathname.replace("/api/admin/v1/", "");
    if (resource in single) return single[resource];
    let items = lists[resource] ?? [];
    const owner = url.searchParams.get("filter[user]");
    if (owner) items = items.filter((item: any) => item.attributes.user_id === owner);
    const last = url.searchParams.get("page[last]");
    if (last) return { data: items.slice(-Number(last)), links: {} };
    const first = Number(url.searchParams.get("page[first]"));
    const after = url.searchParams.get("page[after]");
    const start = after ? items.findIndex((item: any) => item.id === after) + 1 : 0;
    const page = items.slice(start, start + first);
    const more = start + first < items.length;
    const next = new URLSearchParams(url.searchParams);
    if (more) next.set("page[after]", (page.at(-1) as any).id);
    return { data: page, links: more ? { next: `${url.pathname}?${next}` } : {} };
  };
  return { read, calls };
}

describe("owner console MAS directory", () => {
  it("walks every page of each list once and merges emails and sign-in methods per user", async () => {
    const users = Array.from({ length: 230 }, (_, i) => user(i + 1));
    const { read, calls } = fakeMas({
      users,
      "user-emails": [email(1, 1, "Linh@Example.TEST"), email(2, 1, "linh.work@example.test"), email(3, 2, "bao@example.test")],
      "upstream-oauth-links": [link(1, 2, 1)],
      "upstream-oauth-providers": [provider(1, "https://accounts.google.com")],
    });
    const directory = await readMasDirectory(read);
    expect(calls.filter((call) => call.startsWith("/api/admin/v1/users?"))).toHaveLength(3);
    expect(calls).toHaveLength(6);
    expect(directory.size).toBe(230);
    expect(directory.get(ULID(1))).toMatchObject({ username: "user-1", status: "active",
      emails: ["linh.work@example.test", "linh@example.test"], signIn: ["Email"] });
    expect(directory.get(ULID(2))).toMatchObject({ emails: ["bao@example.test"], signIn: ["Google"] });
    expect(directory.get(ULID(3))).toMatchObject({ emails: [], signIn: [] });
    expect(JSON.stringify([...directory.values()])).not.toContain("secret-subject");
  });

  it("reports locked and deactivated accounts and names custom providers", () => {
    const directory = masDirectoryFrom(
      [{ id: ULID(1), attributes: { locked_at: "2026-11-02T00:00:00Z" } }, { id: ULID(2), attributes: { deactivated_at: "2026-11-02T00:00:00Z" } }],
      [], [{ id: ULID(7001), attributes: { user_id: ULID(1), provider_id: ULID(9002) } }],
      [{ id: ULID(9002), attributes: { issuer: "https://sso.example.test", human_name: "Apple" } }],
    );
    expect(directory.get(ULID(1))).toMatchObject({ status: "locked", signIn: ["Apple"] });
    expect(directory.get(ULID(2))?.status).toBe("deactivated");
  });

  it("refuses a malformed page or a next link that leaves the list", async () => {
    await expect(readMasDirectory(async () => ({ data: [{ type: "user", id: "not-a-ulid", attributes: {} }] }))).rejects.toThrow();
    const full = Array.from({ length: 100 }, (_, i) => user(i + 1));
    await expect(readMasDirectory(async (route) => route.includes("/users?")
      ? { data: full, links: { next: "/api/admin/v1/oauth2-sessions?page[after]=" + ULID(100) } }
      : { data: [], links: {} })).rejects.toThrow();
  });

  it("reads one person with recent sessions, labels devices and keeps no IP address", async () => {
    const session = (type: string, n: number, extra: Record<string, unknown>) => ({ type, id: ULID(8000 + n),
      attributes: { user_id: ULID(1), created_at: `2026-11-0${n}T01:00:00Z`, last_active_at: `2026-11-0${n}T02:00:00Z`,
        finished_at: null, last_active_ip: "203.0.113.9", ...extra } });
    const { read } = fakeMas({
      "user-emails": [email(1, 1, "linh@example.test"), email(2, 2, "other@example.test")],
      "upstream-oauth-links": [], "upstream-oauth-providers": [],
      "user-sessions": [session("user-session", 1, { user_agent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0) AppleWebKit Safari/604.1" })],
      "oauth2-sessions": [session("oauth2-session", 2, { client_id: "NATIVE", user_agent: null })],
      "compat-sessions": [session("compat-session", 3, { human_name: "Element on Linux" })],
    }, { [`users/${ULID(1)}`]: { data: user(1) } });
    const { entry, sessions } = await readMasPerson(read, ULID(1), { NATIVE: "Atum for Mac" });
    expect(entry.emails).toEqual(["linh@example.test"]);
    expect(sessions?.map((s) => s.device)).toEqual(["Element on Linux", "Atum for Mac", "Safari on iPhone"]);
    expect(JSON.stringify(sessions)).not.toContain("203.0.113.9");
  });

  it("still returns the account when the sessions part fails", async () => {
    const read: MasAdminRead = async (route) => {
      if (route.includes("sessions")) throw new Error("mas down");
      if (route.startsWith(`/api/admin/v1/users/${ULID(1)}`)) return { data: user(1) };
      return { data: [], links: {} };
    };
    const { entry, sessions } = await readMasPerson(read, ULID(1));
    expect(entry.username).toBe("user-1");
    expect(sessions).toBeNull();
    await expect(readMasPerson(read, "../users")).rejects.toThrow();
  });

  it("allows only the console's GET routes", () => {
    for (const ok of ["/api/admin/v1/users?page%5Bfirst%5D=100&count=false", `/api/admin/v1/users/${ULID(1)}`,
      "/api/admin/v1/user-sessions?filter%5Buser%5D=X&page%5Blast%5D=20"]) expect(MAS_ADMIN_READ_ROUTE.test(ok)).toBe(true);
    for (const bad of ["/api/admin/v1/users", "/api/admin/v1/users/x/deactivate", `/api/admin/v1/users/${ULID(1)}/set-password`,
      "/api/admin/v1/site-config", "/api/admin/v1/users?x=1#y", "https://evil.test/api/admin/v1/users?x=1",
      "/api/admin/v1/user-registration-tokens?x=1"]) expect(MAS_ADMIN_READ_ROUTE.test(bad)).toBe(false);
  });

  it("labels user agents without echoing them", () => {
    expect(userAgentLabel("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit Chrome/131.0 Safari/537.36")).toBe("Chrome on Mac");
    expect(userAgentLabel("Atum/0.21.3 (Macintosh)")).toBe("Atum app on Mac");
    expect(userAgentLabel("curl/8.0")).toBeNull();
    expect(userAgentLabel(null)).toBeNull();
  });
});
