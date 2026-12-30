import { describe, expect, it, vi } from "vitest";
import { companyBoardWaveA } from "../company-board-wave-a";
import { MatrixAuthorityError } from "../matrix-authority";

const company = "00000000-0000-4000-8000-000000000001";
const card = "00000000-0000-4000-8000-000000000002";
const actor = "00000000-0000-4000-8000-000000000003";
const approval = "00000000-0000-4000-8000-000000000004";
const issuer = "https://mas.example/";
const endpoint = `https://api.atum.test/api/matrix/v1/companies/${company}/board/wave-a`;
const defaultHeaders = { authorization: "Bearer native", "content-type": "application/json" };

function request(input: unknown, headers = defaultHeaders) {
  return new Request(endpoint, { method: "POST", headers, body: JSON.stringify(input) });
}
function fixture(enabled = true, execution = true, client = "native") {
  const introspect = vi.fn(async () => ({
    active: true, client_id: client, scope: "openid", token_type: "access_token", sub: "mas-person",
    exp: Date.now() / 1000 + 100, nbf: Date.now() / 1000 - 100,
  }));
  const rpc = vi.fn(async (name: string, _args: Record<string, unknown>): Promise<unknown> =>
    name === "matrix_resolve_principal" ? { principal: actor } : {});
  const handler = companyBoardWaveA({ issuer, nativeClientId: "native" }, { introspect }, rpc,
    () => enabled, () => execution);
  return { rpc, introspect, send: (input: unknown) => handler(request(input), company), handler };
}
const admittedBase = { p_issuer: issuer, p_subject: "mas-person", p_company: company };

describe("Wave A board routes", () => {
  it("defaults off and requires native introspection before a company read", async () => {
    const disabled = fixture(false);
    expect((await disabled.send({ operation: "list" })).status).toBe(404);
    expect(disabled.introspect).not.toHaveBeenCalled();
    const browser = fixture(true, true, "browser");
    expect((await browser.send({ operation: "list" })).status).toBe(401);
    expect(browser.rpc).not.toHaveBeenCalled();
    const native = fixture();
    for (const key of ["cookie", "origin", "x-atum-principal"]) {
      expect((await native.handler(request({ operation: "list" }, { ...defaultHeaders, [key]: "forged" }), company)).status).toBe(403);
    }
    expect(native.introspect).not.toHaveBeenCalled();
  });

  it("preserves explicit empty groups and routes filters, keys and backlinks with the server actor", async () => {
    const { rpc, send } = fixture();
    const filters = { priority: "high" };
    const cursors = { backlog: `U/${card}` };
    for (const [input, body] of [
      [{ operation: "list", lens: "needs_me", filters, cursors }, { groups: [] }],
      [{ operation: "key", shortKey: "OPS-42" }, { card: { shortKey: "OPS-42" } }],
      [{ operation: "backlinks", docPath: "/Shared/notes.md" }, { cards: [] }],
    ] as const) {
      rpc.mockResolvedValueOnce(body);
      const response = await send(input);
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual(body);
      const { operation: _op, ...p_input } = input;
      expect(rpc).toHaveBeenLastCalledWith("company_board_wave_a_admitted", { ...admittedBase, p_method: "read", p_input });
    }
  });

  it("rejects caller-set authority and nested view filters before database access", async () => {
    const { rpc, send } = fixture();
    for (const input of [
      { operation: "patch", cardId: card, expectedRevision: 1, patch: { ballReason: "done" } },
      { operation: "approve", cardId: card, id: approval, decidedBy: actor },
      { operation: "request", cardId: card, expectedRevision: 1, kind: "external_send",
        payload: { agentId: card, category: "send" }, summary: "Send", payloadDigest: "f".repeat(64) },
      { operation: "create_view", scope: "personal", name: "test",
        definition: { layout: "board", group_by: "state_group", sort: "rank", filters: { or: [] }, display_properties: [] } },
    ]) expect((await send(input)).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("forwards named action bytes and enforces the execution flag", async () => {
    const input = { operation: "assign", cardId: card, dispatchId: approval, cardRevision: 1, agentId: actor,
      category: "review", action: { approvalId: approval, approvalKind: "workspace_tools",
        actionPayload: { agentId: actor, category: "review", path: "/Shared/notes.md" } } };
    const disabled = fixture(true, false);
    expect((await disabled.send(input)).status).toBe(503);
    expect(disabled.rpc).not.toHaveBeenCalled();
    const { rpc, send } = fixture();
    rpc.mockResolvedValueOnce({ dispatchId: approval });
    expect((await send(input)).status).toBe(200);
    const { cardId, ...fields } = input;
    expect(rpc).toHaveBeenLastCalledWith("company_board_wave_a_admitted", { ...admittedBase, p_method: "dispatch", p_card: cardId, p_input: fields });
  });

  it("keeps private, denied, conflicted, expired and unavailable states distinct", async () => {
    const { send, rpc } = fixture();
    for (const status of [403, 404, 409, 503] as const) {
      rpc.mockRejectedValueOnce(new MatrixAuthorityError(status));
      expect((await send({ operation: "card", cardId: card })).status).toBe(status);
    }
    rpc.mockResolvedValueOnce({ state: "expired" });
    expect((await send({ operation: "approve", cardId: card, id: approval })).status).toBe(409);
    for (const malformed of [null, { groups: null }, { groups: [], error: "partial" }]) {
      rpc.mockResolvedValueOnce(malformed);
      expect((await send({ operation: "list" })).status).toBe(503);
    }
  });

  it("falls back to legacy 2-RPC path only on wrapper-scoped 42883/PGRST202 and never on inner 42883", async () => {
    const { send, rpc } = fixture();
    rpc
      .mockRejectedValueOnce(Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "company_board_wave_a_admitted" }))
      .mockResolvedValueOnce({ principal: actor })
      .mockResolvedValueOnce({ groups: [] });
    expect((await send({ operation: "list" })).status).toBe(200);
    expect(rpc.mock.calls.map(([name]) => name)).toEqual([
      "company_board_wave_a_admitted",
      "matrix_resolve_principal",
      "company_board_wave_a_read",
    ]);

    const inner = fixture();
    inner.rpc.mockRejectedValueOnce(Object.assign(new Error("function atum.company_board_wave_a_read(uuid, uuid, jsonb) does not exist"), { code: "42883" }));
    expect((await inner.send({ operation: "list" })).status).toBe(503);
    expect(inner.rpc.mock.calls.map(([name]) => name)).toEqual(["company_board_wave_a_admitted"]);
  });
});
