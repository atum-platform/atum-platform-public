// @vitest-environment node
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  config: vi.fn(), service: vi.fn(), schema: vi.fn(), rpc: vi.fn(),
  authority: vi.fn(), session: vi.fn(), personalSessionStatus: vi.fn(),
}));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: mocks.service }));
vi.mock("@/lib/matrix-authority", async original => ({
  ...await original<typeof import("@/lib/matrix-authority")>(),
  matrixAuthorityConfig: mocks.config, masAuthority: mocks.authority,
}));

import { clearSharedMasAuthorityCache } from "@/lib/shared-mas-authority";
import { GET, POST, maxDuration, runtime } from "./route";

const path = "/api/cron/company-s2-session-withdrawal";
const agent = "a0000000-0000-4000-8000-000000000001";
const id = "SecretSession123";
const claim = { schemaVersion: 1, items: [{ agent, reason: null, revoke: [id] }], next: null, busy: 0 };
const flag = "ATUM_COMPANY_S2_SESSION_WITHDRAWAL_ENABLED";
const request = (token = "secret") => new Request("https://shell.invalid" + path, {
  headers: token ? { authorization: "Bearer " + token } : {},
});

describe("company S2 session withdrawal cron", () => {
  beforeEach(() => {
    vi.resetAllMocks();
    clearSharedMasAuthorityCache();
    vi.stubEnv("CRON_SECRET", "secret");
    vi.stubEnv(flag, "true");
    vi.stubEnv("ATUM_COMPANY_S2_RUNTIME_ENABLED", "false");
    vi.spyOn(console, "info").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    mocks.config.mockReturnValue({});
    mocks.service.mockReturnValue({ schema: mocks.schema });
    mocks.schema.mockReturnValue({ rpc: mocks.rpc });
    mocks.authority.mockReturnValue({ session: mocks.session, personalSessionStatus: mocks.personalSessionStatus });
    mocks.personalSessionStatus.mockResolvedValue("revoked");
    mocks.rpc.mockResolvedValue({ data: claim, error: null });
  });

  afterEach(() => {
    vi.unstubAllEnvs();
    const logs = JSON.stringify([vi.mocked(console.info).mock.calls, vi.mocked(console.warn).mock.calls]);
    expect(logs).not.toContain(agent);
    expect(logs).not.toContain(id);
  });

  it("runs exactly once a minute", () => {
    const config = JSON.parse(readFileSync(new URL("../../../../../vercel.json", import.meta.url), "utf8"));
    expect(config.crons.filter((cron: { path: string }) => cron.path === path)).toEqual([{ path, schedule: "* * * * *" }]);
    expect([runtime, maxDuration]).toEqual(["nodejs", 60]);
  });

  it("authenticates both verbs before the flag", async () => {
    vi.stubEnv(flag, undefined);
    for (const handler of [GET, POST]) {
      for (const token of ["", "wrong"]) expect((await handler(request(token))).status).toBe(401);
    }
    expect(mocks.config).not.toHaveBeenCalled();
  });

  it.each([undefined, "false", " true "])("does no work when disabled (%s)", async value => {
    vi.stubEnv(flag, value);
    const response = await GET(request());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ disabled: true });
    for (const fn of [mocks.config, mocks.service, mocks.authority, mocks.rpc]) expect(fn).not.toHaveBeenCalled();
  });

  it("withdraws independently of issuance and returns only counts and flags", async () => {
    mocks.rpc.mockResolvedValueOnce({ data: claim }).mockResolvedValueOnce({ data: { schemaVersion: 1, revoked: true } });
    const response = await GET(request());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      busy: 0, revoked: 1, unconfirmed: 0, unknownSession: 0, transient: 0, failed: 0, ackFailed: 0,
      ackRefused: 0, circuitOpen: false, deadline: false,
    });
    expect(mocks.schema).toHaveBeenCalledWith("atum");
    expect(mocks.rpc).toHaveBeenLastCalledWith("company_s2_session_revoked", { p_agent: agent, p_session_id: id });
  });

  it("reports a failed ack as partial progress", async () => {
    mocks.rpc.mockResolvedValueOnce({ data: claim }).mockRejectedValueOnce(new Error(agent + id));
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ revoked: 0, ackFailed: 1 });
  });

  async function unavailable(code?: string) {
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "s2_withdrawal_unavailable" });
    if (code) expect(console.warn).toHaveBeenCalledWith("company_s2_session_withdrawal", { code });
  }

  it.each(["config", "service"] as const)("fails before claim without %s", async key => {
    mocks[key].mockReturnValue(null);
    await unavailable("s2_withdrawal_not_configured");
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("redacts store errors, invalid claims and unexpected exceptions", async () => {
    mocks.rpc.mockResolvedValueOnce({ error: { message: agent + id } });
    await unavailable("s2_withdrawal_store_unavailable");
    mocks.rpc.mockResolvedValueOnce({ data: { ...claim, extra: id } });
    await unavailable("s2_withdrawal_claim_invalid");
    clearSharedMasAuthorityCache();
    mocks.authority.mockImplementationOnce(() => { throw new Error(agent + id); });
    await unavailable("s2_withdrawal_internal");
    expect(mocks.session).not.toHaveBeenCalled();
  });

  it("returns 503 when MAS opens the circuit", async () => {
    mocks.rpc.mockResolvedValue({ data: { ...claim, items: [{ agent, reason: null, revoke: [id, "B", "C"] }] } });
    mocks.personalSessionStatus.mockRejectedValue(new DOMException(agent + id, "TimeoutError"));
    await unavailable();
    expect(console.info).toHaveBeenCalledWith("company_s2_session_withdrawal",
      expect.objectContaining({ transient: 3, circuitOpen: true }));
  });
});
