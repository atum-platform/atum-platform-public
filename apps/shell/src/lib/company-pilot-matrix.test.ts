import { describe, it, mock } from "node:test";
import assert from "node:assert/strict";
function fn(result?: any) {
 const f: any = mock.fn(() => { if(f.failure) throw f.failure; return f.result; });
 f.result = result;
 f.mockResolvedValue = (v: any) => { f.result=v; return f; };
 f.mockRejectedValue = (e: any) => { f.failure=e; return f; };
 return f;
}
import { refreshCompanyPilotMatrix } from "./company-pilot-matrix.ts";
const agent = "00000000-0000-4000-8000-000000000001";
function setup() {
  const binding = { masUser: "COS", deviceId: `ATUM_HERMES_${agent.replaceAll("-", "")}` };
  const rpc = fn().mockResolvedValue(binding);
  const mas: any = { personalSessions: fn().mockResolvedValue([]), personalSessionStatus: fn().mockResolvedValue("revoked"), session: fn().mockResolvedValue({
    data: { id: "session", attributes: { access_token: "secret", expires_at: new Date(Date.now() + 3600_000).toISOString() } }
  }) };
  return { rpc, mas, company: "company", agent, writeSecret: fn().mockResolvedValue(undefined), binding };
}
describe("company pilot native Matrix adapter", () => {
  it("writes token directly and returns only rotation metadata", async () => {
    const o = setup(); const receipt = await refreshCompanyPilotMatrix(o);
    assert.deepEqual(o.writeSecret.mock.calls[0].arguments, ["secret"]);
    assert.ok(!JSON.stringify(receipt).includes("secret"));
    assert.deepEqual(o.mas.session.mock.calls[0].arguments, ["create", { masUser: "COS", deviceId: o.binding.deviceId, kind: "hermes", executorId: agent }]);
  });
  it("never revokes a session from another device", async () => {
    const o = setup(); o.mas.personalSessions.mockResolvedValue([{ id: "owner", scope: "urn:matrix:org.matrix.msc2967.client:device:OWNER" }]);
    await refreshCompanyPilotMatrix(o);
    assert.equal(o.mas.session.mock.callCount(), 1);
    assert.equal(o.mas.session.mock.calls[0].arguments[0], "create");
  });
  it("revokes newly created session when custody write fails", async () => {
    const o = setup(); o.writeSecret.mockRejectedValue(new Error("disk"));
    await assert.rejects(refreshCompanyPilotMatrix(o), /disk/);
    assert.deepEqual(o.mas.session.mock.calls.at(-1).arguments, ["revoke", { sessionId: "session" }]);
  });
  it("rechecks company authority before writing", async () => {
    const o = setup(); o.rpc = fn(); let calls=0; o.rpc = async () => { if(calls++) throw new Error("denied"); return o.binding; };
    await assert.rejects(refreshCompanyPilotMatrix(o), /denied/);
    assert.equal(o.writeSecret.mock.callCount(), 0);
  });
});

import { masAuthority } from "./matrix-authority.ts";
it("uses the real MAS device validator and transport", async () => {
  const paths: string[] = [];
  const fakeFetch: typeof fetch = async input => {
    const url = new URL(String(input)); paths.push(url.pathname);
    const body = url.pathname.endsWith("openid-configuration") ? {
      issuer: "https://mas.example/", token_endpoint: "https://mas.example/oauth2/token"
    } : url.pathname.endsWith("oauth2/token") ? {
      access_token: "fake", token_type: "Bearer", expires_in: 60
    } : { data: [], links: {} };
    return new Response(JSON.stringify(body), {headers:{"content-type":"application/json"}});
  };
  const mas = masAuthority({issuer:"https://mas.example/",nativeClientId:"native",introspectionClientId:"reader",
    introspectionClientSecret:"fake",operatorClientId:"operator",operatorClientSecret:"fake",adminBaseUrl:"https://admin.example/"},
    {pooledFetch:fakeFetch,freshFetch:fakeFetch});
  await assert.rejects(mas.personalSessions!({masUser:"COS",deviceId:`ATUM-COS-${agent}`}));
  assert.equal(paths.length,0);
  assert.deepEqual(await mas.personalSessions!({masUser:"COS",deviceId:setup().binding.deviceId}),[]);
  assert.ok(paths.includes("/api/admin/v1/personal-sessions"));
});
it("preserves old token on create failure and publishes before revoke", async () => {
  const o = setup(); const order: string[] = [];
  o.mas.personalSessions.mockResolvedValue([{id:"OLD",scope:`urn:matrix:org.matrix.msc2967.client:device:${o.binding.deviceId}`}]);
  const create = o.mas.session;
  o.mas.session = async (action: string, args: any) => {order.push(action); return create(action,args);};
  o.writeSecret = async () => {order.push("write");};
  await refreshCompanyPilotMatrix(o);
  assert.deepEqual(order,["create","write","revoke"]);
  const failed = setup(); failed.mas.personalSessions.mockResolvedValue([{id:"OLD",scope:`urn:matrix:org.matrix.msc2967.client:device:${failed.binding.deviceId}`}]);
  failed.mas.session.mockRejectedValue(new Error("create failed"));
  await assert.rejects(refreshCompanyPilotMatrix(failed),/create failed/);
  assert.equal(failed.mas.session.mock.callCount(),1);
  assert.equal(failed.writeSecret.mock.callCount(),0);
});
it("fails rotation on unconfirmed revoke without revoking the published replacement", async () => {
  const o = setup(); o.mas.personalSessions.mockResolvedValue([{id:"OLD",scope:`urn:matrix:org.matrix.msc2967.client:device:${o.binding.deviceId}`}]);
  o.mas.personalSessionStatus.mockResolvedValue("active");
  await assert.rejects(refreshCompanyPilotMatrix(o),/revoke_unconfirmed/);
  assert.deepEqual(o.mas.session.mock.calls.at(-1).arguments,["revoke",{sessionId:"OLD"}]);
  assert.equal(o.writeSecret.mock.callCount(),1);
});
