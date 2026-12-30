import { describe, expect, it, vi } from "vitest";
import { bypassesBrowserSession } from "../browser-session-paths";
import { parseMessageSearch, teamSpaceWave2, teamSpaceWave2Bridge } from "../team-space-wave2";

const company = "00000000-0000-4000-8000-000000000001";
const target = "00000000-0000-4000-8000-000000000002";
const post = "00000000-0000-4000-8000-000000000003";
const path = `https://shell.test/api/matrix/v1/companies/${company}`;
const room = { roomId: "!research:test", targetId: target, displayName: "User Research", kind: "channel" };
const env = {
  ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED: "true", ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED: "true",
  ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED: "true", ATUM_TEAM_SPACE_MESSAGE_SEARCH: "true",
  ATUM_TEAM_SPACE_FILE_SEARCH: "true", ATUM_TEAM_SPACE_SCHEDULED_POSTS: "true", ATUM_TEAM_SPACE_MODERATION: "true",
  ATUM_TEAM_SPACE_CONTROLLER_SCHEMA_6_READY: "true",
  ATUM_MATRIX_HOMESERVER_URL: "https://matrix.test", ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN: "a".repeat(32),
};
const owner = { principal: target, issuer: "https://mas.test", subject: "subject" };
const allowedScope = {
  matrixUser: "@member:test", rooms: [room], members: [{ matrixUser: "@member:test", memberRef: "ref", handle: "alias" }],
};

function request(suffix: string, body?: unknown, matrixToken?: string, companyWire = "1.13") {
  return new Request(path + suffix, {
    method: body === undefined ? "GET" : "POST",
    headers: { "Atum-Company-Wire": companyWire, ...(body === undefined ? {} : { "Content-Type": "application/json" }),
      ...(matrixToken === undefined ? {} : { "X-Atum-Matrix-Authorization": `Bearer ${matrixToken}` }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}
function matrixFetch(who = "@member:test") {
  return vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
    const route = new URL(String(url));
    if (route.pathname.endsWith("whoami")) return Response.json({ user_id: who });
    if (route.pathname.endsWith("search-scope")) return Response.json({ rooms: [room.roomId], partial: true });
    if (route.pathname.endsWith("search-history")) {
      return Response.json({ items: [{ event_id: "$old", room_id: room.roomId, sender: "@member:test",
        origin_server_ts: 1775001600000, content: { body: "violet nebula" } }], next: "more" });
    }
    throw Error(`unexpected request ${route.pathname} ${init?.method}`);
  });
}

describe("Team Space Wave 2 Shell", () => {
  it("parses repeated identity filters, exact phrases, negative terms and UTC days", () => {
    expect(parseMessageSearch('from:@alice from:@bob -from:@eve in:"User Research" on:2026-04-01 "violet nebula" -blue'))
      .toEqual({ from: [{ value: "@alice", exclude: false }, { value: "@bob", exclude: false }, { value: "@eve", exclude: true }],
        in: [{ value: "User Research", exclude: false }], before: Date.parse("2026-04-02"), after: Date.parse("2026-04-01"),
        terms: [{ value: "violet nebula", phrase: true, exclude: false }, { value: "blue", phrase: false, exclude: true }] });
    expect(parseMessageSearch("on: 2026-04-01", "Asia/Ho_Chi_Minh")).toMatchObject({
      after: Date.parse("2026-03-31T17:00:00Z"), before: Date.parse("2026-04-01T17:00:00Z"),
    });
    expect(parseMessageSearch("on:2026-03-08", "America/New_York")).toMatchObject({
      after: Date.parse("2026-03-08T05:00:00Z"), before: Date.parse("2026-03-09T04:00:00Z"),
    });
    expect(() => parseMessageSearch('on:2026-02-30')).toThrow();
    expect(() => parseMessageSearch('in:"unclosed')).toThrow();
  });

  it("searches joined rooms through the bounded Synapse history route", async () => {
    const rpc = vi.fn().mockResolvedValue(allowedScope);
    const fetcher = matrixFetch();
    const response = await teamSpaceWave2(rpc, env, fetcher)(owner,
      request("/search", { query: "nebula" }, "matrix"), "team-space-search", company);
    expect(await response.json()).toMatchObject({ items: [{ roomId: room.roomId, eventId: "$old" }], nextCursor: expect.any(String), partial: true });
    const native = JSON.parse(fetcher.mock.calls[2]![1]!.body as string);
    expect(native.rooms).toEqual([room.roomId]);
    expect(fetcher.mock.calls[2]![1]!.headers).toHaveProperty("x-atum-team-space-bridge", env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN);
    expect(rpc.mock.calls).toHaveLength(2);
  });

  it("passes filter-only search to native history with date and resolved sender bounds", async () => {
    const fetcher = matrixFetch();
    const response = await teamSpaceWave2(async () => allowedScope, env, fetcher)(owner,
      request("/search", { query: 'from:@alias in:"User Research" on:2026-04-01' }, "matrix"), "team-space-search", company);
    expect(await response.json()).toMatchObject({ items: [{ eventId: "$old" }], nextCursor: expect.any(String) });
    expect(JSON.parse(fetcher.mock.calls[2]![1]!.body as string)).toMatchObject({
      rooms: [room.roomId], senders: ["@member:test"], after: Date.parse("2026-04-01"),
      before: Date.parse("2026-04-02"), terms: [],
    });
    expect(fetcher.mock.calls[2]![1]!.headers).toHaveProperty("x-atum-team-space-bridge", env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN);
  });

  it("discards results if the channel admission ends during the native request", async () => {
    const rpc = vi.fn().mockResolvedValueOnce(allowedScope).mockResolvedValueOnce({ ...allowedScope, rooms: [] });
    const response = await teamSpaceWave2(rpc, env, matrixFetch())(owner,
      request("/search", { query: "nebula" }, "matrix"), "team-space-search", company);
    expect(await response.json()).toMatchObject({ items: [] });
  });

  it("refuses a mismatched Matrix bearer before searching", async () => {
    const fetcher = matrixFetch("@different:test");
    await expect(teamSpaceWave2(async () => allowedScope, env, fetcher)(owner,
      request("/search", { query: "nebula" }, "foreign"), "team-space-search", company)).rejects.toMatchObject({ status: 401 });
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("advertises negotiated capabilities and closes unsupported wires", async () => {
    const api = teamSpaceWave2(vi.fn().mockResolvedValue(true), env);
    const result = await api(owner, request(""), "team-space-capabilities");
    expect(result.headers.get("Atum-Team-Space-Scheduled-Posts")).toBe("1");
    expect(result.headers.get("Atum-Team-Space-Channel-Moderation")).toBe("1");
    const schema5 = teamSpaceWave2(vi.fn(), { ...env, ATUM_TEAM_SPACE_CONTROLLER_SCHEMA_6_READY: "false" });
    expect((await schema5(owner, request(""), "team-space-capabilities")).headers.get("Atum-Team-Space-Channel-Moderation")).toBe("0");
    expect(result.headers.get("Cache-Control")).toBe("private, no-store");
    await expect(api(owner, request("", undefined, undefined, "1.8"), "team-space-capabilities")).rejects.toMatchObject({ status: 404 });
  });

  it("maps only author input and server-owned native content into the scheduled journal", async () => {
    const rpc = vi.fn().mockResolvedValue({ state: "scheduled" });
    await teamSpaceWave2(rpc, env)(owner, request("/scheduled-posts", { requestId: post, targetKind: "channel",
      targetId: target, sendAt: "2027-01-01T09:00:00+07:00", body: "hello", threadRootEventId: "$root" }),
    "team-space-scheduled", company);
    expect(rpc).toHaveBeenCalledWith("team_space_scheduled_command", expect.objectContaining({
      p_actor: owner.principal, p_company: company, p_action: "create", p_id: null,
      p_input: expect.objectContaining({ targetId: target, content: { msgtype: "m.text", body: "hello",
        "m.relates_to": { rel_type: "m.thread", event_id: "$root", is_falling_back: true, "m.in_reply_to": { event_id: "$root" } } } }),
    }));
    await expect(teamSpaceWave2(rpc, env)(owner, request("/scheduled-posts", { sender: "@forged:test" }),
      "team-space-scheduled", company)).rejects.toMatchObject({ status: 400 });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("refuses bridge calls from user bearers", async () => {
    const rpc = vi.fn().mockResolvedValue({ failure: null });
    const bridge = teamSpaceWave2Bridge(rpc, env);
    const body = { operation: "delivery", id: post, lease: target };
    const call = (token: string, payload: unknown) => bridge(new Request("https://shell.test/api/matrix/v1/team-space/bridge", {
      method: "POST", headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` }, body: JSON.stringify(payload),
    }));
    expect((await call("client", body)).status).toBe(401);
    expect((await call(env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN, { operation: "posting" })).status).toBe(400);
    expect(await (await call(env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN, body)).json()).toEqual({ delivery: { failure: null } });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("admits the Team Space Matrix routes at the middleware bearer boundary", () => {
    const prefix = `/api/matrix/v1/companies/${company}`;
    for (const route of ["/search", "/files/search", `/channels/${target}/moderation`, "/scheduled-posts",
      `/scheduled-posts/${post}`, `/scheduled-posts/${post}/cancel`]) {
      expect(bypassesBrowserSession(prefix + route)).toBe(true);
    }
    expect(bypassesBrowserSession("/api/matrix")).toBe(false);
    expect(bypassesBrowserSession("/api/matrixfoo")).toBe(false);
  });
});
