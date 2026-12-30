// @vitest-environment node
import { createHmac } from "node:crypto";
import { beforeEach, describe, expect, it, vi } from "vitest";

const requestId = "12800000-0000-4000-8000-000000000001";

const state = vi.hoisted(() => ({
  result: { data: null, error: null } as { data: unknown; error: unknown },
  calls: [] as { name: string; args: Record<string, unknown> }[],
  authorizationResponse: null as Response | null,
  rpcCalls: 0,
  limit: { allowed: true, retryAfterSeconds: 0 },
  limitThrows: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/desktop-http", () => ({
  authorizeDesktop: async () => state.authorizationResponse
    ? { response: state.authorizationResponse }
    : { userId: "owner", token: "owner-token", identity: {} },
  uuidPattern: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
  desktopNoStoreHeaders: { "cache-control": "no-store, max-age=0", "content-type": "application/json; charset=utf-8" },
  sharedDeviceCredential: () => "fixture-credential",
}));
vi.mock("@/lib/supabase/config", () => ({ getSupabaseConfig: () => ({ url: "https://atum.test", anonKey: "anon" }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({schema: () => ({rpc:async (name:string,args:Record<string,unknown>) => {
  state.calls.push({name,args});state.rpcCalls++;return state.result;
}})}) }));
vi.mock("@/lib/rate-limit", () => ({ consumeManagedReservation: async () => {
  if (state.limitThrows) throw new Error("down");
  return state.limit;
} }));
vi.mock("@supabase/supabase-js", () => ({
  createClient: () => ({ schema: () => ({ rpc: async (name: string, args: Record<string, unknown>) => {
    state.calls.push({ name, args });
    state.rpcCalls += 1;
    return state.result;
  } }) }),
}));

import { POST, DELETE } from "./route";

describe("managed reservation route", () => {
  const request = (model: unknown = "binh-minh") => new Request("https://atum.test/api/managed-model/reservations", {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ model, request_id: requestId }),
  });

  beforeEach(() => {
    state.result = { data: null, error: null };
    state.calls = [];
    state.authorizationResponse = null;
    state.rpcCalls = 0;
    state.limit = { allowed: true, retryAfterSeconds: 0 };
    state.limitThrows = false;
  });

  it("binds a shared reservation before provider I/O and preserves existing financial errors", async () => {
    const pepper = "p".repeat(32);
    vi.stubEnv("ATUM_DEVICE_SECRET_PEPPER", pepper);
    const expectedDigest = `\\x${createHmac("sha256", pepper).update("device-credential\0fixture-credential", "utf8").digest("hex")}`;
    try {
      const shared = () => new Request("https://atum.test/api/managed-model/reservations", {method:"POST",
        headers:{"content-type":"application/json","x-atum-device-credential":"a".repeat(43)},
        body:JSON.stringify({request_id:requestId,model:"binh-minh",shared_job_id:"11111111-1111-4111-8111-111111111111",lease_token:"22222222-2222-4222-8222-222222222222"})});
      state.result={data:{reservation_id:"reservation",claim_id:"claim"},error:null};
      expect((await POST(shared())).status).toBe(201);
      expect(state.calls.at(-1)).toEqual({name:"reserve_shared_group_model_request",args:{actor:"owner",credential:expectedDigest,
        job_id:"11111111-1111-4111-8111-111111111111",lease:"22222222-2222-4222-8222-222222222222",model_alias:"binh-minh",request_id:requestId}});
      state.result={data:null,error:{message:"insufficient_protons"}};
      const exhausted=await POST(shared());expect(exhausted.status).toBe(402);expect(await exhausted.json()).toEqual({error:"insufficient_protons"});
      state.result={data:{state:"reconciliation_pending"},error:null};
      expect((await POST(shared())).status).toBe(409);
      state.result={data:null,error:{message:"shared_execution_denied",code:"42501"}};
      expect((await POST(shared())).status).toBe(403);
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it.each(["hire_paused", "hire_task_required"])("preserves %s before holding money or queueing a model call", async code => {
    state.result = { data: null, error: { message: code } };
    const supplied = request();
    supplied.headers.set("x-atum-assistant-identity-id", requestId);
    supplied.headers.set("x-atum-conversation-id", "employee-conversation");
    const response = await POST(supplied);
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: code });
    expect(state.calls.map(call => call.name)).toEqual(["authorize_agent_execution"]);
  });

  it.each([["funding_required", 403], ["model_reserved", 403], ["managed_model_disabled", 409], ["workspace_route_required", 403]])("preserves a selector denial %s without reserving an ordinary turn", async (code, status) => {
    state.result = { data: { candidates: [], policies: [], pin: null, denials: { "binh-minh": code } }, error: null };
    const supplied = request();
    supplied.headers.set("x-atum-assistant-identity-id", requestId);
    supplied.headers.set("x-atum-conversation-id", "employee-conversation");
    const response = await POST(supplied);
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error: code });
    expect(state.calls.map(call => call.name)).toEqual(["authorize_agent_execution", "execution_model_options"]);
  });

  it("fails closed when the reservation limiter is unavailable", async () => {
    state.limitThrows = true;
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "rate_limit_unavailable" });
  });

  it("returns retry-after when reservations are limited", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 13 };
    const response = await POST(request());
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("13");
  });

  it("stops before reservation authority when desktop beta access is denied", async () => {
    state.authorizationResponse = new Response(JSON.stringify({ error: { code: "forbidden" } }), {
      status: 403,
      headers: { "content-type": "application/json" },
    });
    const response = await POST(new Request("https://atum.test/api/managed-model/reservations", { method: "POST" }));
    expect(response.status).toBe(403);
    expect(state.rpcCalls).toBe(0);
  });

  for (const [message, code] of [["owner_managed_denied", "denied"],
    ['funding_required','funding_required'], ['model_reserved','model_reserved']]) {
    it(`preserves ${code} as an authorization state`, async () => {
      state.result = { data: null, error: { message } };
      const response = await POST(request());
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: code });
      expect(response.headers.get("cache-control")).toBe("no-store, max-age=0");
    });
  }

  it("projects a persisted stale-dispatch hold as a conflict", async () => {
    state.result = { data: { state: "reconciliation_pending" }, error: null };
    const response = await POST(request("nhat-thuc"));
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "reconciliation_pending" });
    expect(state.calls[0]).toEqual({ name: "reserve_managed_turn", args: { target_access_alias: "nhat-thuc", target_request_id: requestId } });
  });

  it("cancels a turn by durable request identity when the reserve response was lost", async () => {
    state.result = { data: { state: "cancelled" }, error: null };
    const response = await DELETE(new Request("https://atum.test/api/managed-model/reservations", {
      method: "DELETE", body: JSON.stringify({ request_id: requestId }),
    }));
    expect(response.status).toBe(200);
    expect(state.calls[0]).toEqual({ name: "cancel_managed_turn", args: {
      target_subject_id: "owner", target_request_id: requestId, target_reservation_id: null,
    } });
  });

  it("preserves an expired authentication state", async () => {
    state.result = { data: null, error: { message: "authentication_required" } };
    const response = await POST(request());
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: "authentication_expired" });
  });

  it("rejects a missing or unknown alias before authority lookup", async () => {
    const missing = await POST(new Request("https://atum.test/api/managed-model/reservations", { method: "POST" }));
    expect(missing.status).toBe(400);
    const unknown = await POST(request("provider-internal"));
    expect(unknown.status).toBe(400);
    expect(state.calls).toEqual([]);
  });
});
