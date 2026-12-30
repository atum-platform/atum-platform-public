import { describe, expect, it, vi } from "vitest";
import { companyBotFleet } from "../company-bot-fleet";
import { MatrixAuthorityError } from "../matrix-authority";

const issuer = "https://mas.example/";
const companyId = "00000000-0000-4000-8000-000000000001";
const botId = "00000000-0000-4000-8000-000000000002";
const channelId = "00000000-0000-4000-8000-000000000003";
const principal = "00000000-0000-4000-8000-000000000004";
const params = { companyId };
const endpoint = `https://atum.example/api/matrix/v1/companies/${companyId}/bots`;
const auth = { authorization: "Bearer native" };
const newBot = { displayName: "Researcher", roleTitle: "Researcher", botKind: "specialist",
  audienceTier: "members", modelAlias: "openai/gpt-6-luna" };

function request(method: string, body?: unknown, headers: HeadersInit = auth) {
  return new Request(endpoint, { method, headers, body: body === undefined ? null : JSON.stringify(body) });
}

function fixture(clientId = "native") {
  const introspect = vi.fn(async () => ({
    active: true, client_id: clientId, scope: "openid", token_type: "access_token", sub: "mas-person",
    exp: Date.now() / 1000 + 100, nbf: Date.now() / 1000 - 100,
  }));
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>): Promise<unknown> => {
    if (name === "company_bot_fleet_admitted") {
      if (args.p_operation === "company_bot_list") return { bots: [], fleet_cap: 3 };
      return { id: botId };
    }
    if (name === "matrix_resolve_principal") return { principal };
    if (name === "company_bot_list") return { bots: [], fleet_cap: 3 };
    return { id: botId };
  });
  const handle = companyBotFleet({ issuer, nativeClientId: "native" }, { introspect }, rpc);
  return { handle, introspect, rpc };
}

describe("company fleet native API", () => {
  it("admits the native MAS identity, resolves it, and returns an explicit list", async () => {
    const { handle, rpc } = fixture();
    const response = await handle(request("GET"), "fleet", params);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.json()).toEqual({ bots: [], fleet_cap: 3 });
    expect(rpc.mock.calls).toEqual([
      ["company_bot_fleet_admitted", { p_issuer: issuer, p_subject: "mas-person", p_operation: "company_bot_list", p_company: companyId }],
    ]);
  });

  it("rejects cookies, Origin, a spoofed principal, and browser tokens", async () => {
    const { handle, introspect, rpc } = fixture("browser");
    for (const header of ["cookie", "origin", "x-atum-principal"]) {
      expect((await handle(request("GET", undefined, { ...auth, [header]: "spoofed" }), "fleet", params)).status).toBe(403);
    }
    expect((await handle(request("GET", undefined, {}), "fleet", params)).status).toBe(401);
    expect(introspect).not.toHaveBeenCalled();
    expect((await handle(request("GET"), "fleet", params)).status).toBe(401);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("rejects extra keys and disallows tier changes before database access", async () => {
    const { handle, rpc } = fixture();
    expect((await handle(request("POST", { ...newBot, createdBy: principal }), "fleet", params)).status).toBe(400);
    expect((await handle(request("POST", { ...newBot, modelAlias: "bad" }), "fleet", params)).status).toBe(400);
    expect((await handle(request("PATCH", { expectedRevision: 1, audienceTier: "members" }), "bot", { ...params, botId })).status).toBe(400);
    expect((await handle(request("DELETE", { expectedRevision: 1.5 }), "bot", { ...params, botId })).status).toBe(400);
    expect((await handle(request("POST", { channelId }), "channels", { ...params, botId })).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("forwards each mutation using the exact server-owned RPC identity and CAS fields", async () => {
    const { handle, rpc } = fixture();
    const base = { p_issuer: issuer, p_subject: "mas-person", p_company: companyId };
    const cases = [
      ["POST", "fleet", params, newBot, "company_bot_create", { ...base, p_operation: "company_bot_create", p_input: newBot }, 201],
      ["POST", "default", params, {}, "company_bot_ensure_default_cos", { ...base, p_operation: "company_bot_ensure_default_cos" }, 200],
      ["PATCH", "bot", { ...params, botId }, { expectedRevision: 2, displayName: "Updated" },
        "company_bot_update", { ...base, p_operation: "company_bot_update", p_bot: botId, p_expected_revision: 2, p_input: { displayName: "Updated" } }, 200],
      ["DELETE", "bot", { ...params, botId }, { expectedRevision: 2 },
        "company_bot_retire", { ...base, p_operation: "company_bot_retire", p_bot: botId, p_expected_revision: 2 }, 200],
      ["POST", "channels", { ...params, botId }, { expectedRevision: 0, channelId },
        "company_bot_channel_admit", { ...base, p_operation: "company_bot_channel_admit", p_bot: botId, p_channel: channelId, p_expected_revision: 0 }, 200],
      ["DELETE", "channels", { ...params, botId }, { expectedRevision: 1, channelId },
        "company_bot_channel_revoke", { ...base, p_operation: "company_bot_channel_revoke", p_bot: botId, p_channel: channelId, p_expected_revision: 1 }, 200],
      ["POST", "leads", { ...params, channelId }, { expectedRevision: 0, memberId: principal },
        "company_channel_lead_set", { ...base, p_operation: "company_channel_lead_set", p_member: principal, p_channel: channelId, p_expected_revision: 0 }, 200],
      ["DELETE", "leads", { ...params, channelId }, { expectedRevision: 1, memberId: principal },
        "company_channel_lead_remove", { ...base, p_operation: "company_channel_lead_remove", p_member: principal, p_channel: channelId, p_expected_revision: 1 }, 200],
    ] as const;
    for (const [method, action, path, body, _rpcName, args, code] of cases) {
      const response = await handle(request(method, body), action, path);
      expect(response.status).toBe(code);
      expect(rpc).toHaveBeenLastCalledWith("company_bot_fleet_admitted", args);
    }
  });

  it("reports denials, conflicts, throttling and malformed backend results explicitly", async () => {
    const { handle, rpc } = fixture();
    for (const status of [403, 409, 429, 503] as const) {
      rpc.mockRejectedValueOnce(new MatrixAuthorityError(status, undefined, status === 429 ? 12 : undefined));
      const response = await handle(request("GET"), "fleet", params);
      expect(response.status).toBe(status);
      expect(response.headers.get("retry-after")).toBe(status === 429 ? "12" : null);
      expect(response.headers.get("cache-control")).toBe("no-store");
    }
    for (const invalid of [null, [], { error: "denied" }, { bots: null }]) {
      rpc.mockResolvedValueOnce(invalid);
      expect((await handle(request("GET"), "fleet", params)).status).toBe(503);
    }
  });

  it("falls back to 2-RPC legacy path only on wrapper-scoped 42883/PGRST202 and never on inner 42883", async () => {
    const { handle, rpc } = fixture();
    rpc.mockRejectedValueOnce(Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "company_bot_fleet_admitted" }));
    const res = await handle(request("GET"), "fleet", params);
    expect(res.status).toBe(200);
    expect(rpc.mock.calls.map(([name]) => name)).toEqual([
      "company_bot_fleet_admitted",
      "matrix_resolve_principal",
      "company_bot_list",
    ]);

    const inner = fixture();
    inner.rpc.mockRejectedValueOnce(Object.assign(new Error("function atum.company_bot_list(uuid, uuid) does not exist"), { code: "42883" }));
    expect((await inner.handle(request("GET"), "fleet", params)).status).toBe(503);
    expect(inner.rpc.mock.calls.map(([name]) => name)).toEqual(["company_bot_fleet_admitted"]);
  });
});
