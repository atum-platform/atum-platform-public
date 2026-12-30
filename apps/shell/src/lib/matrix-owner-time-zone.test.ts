import assert from "node:assert/strict";
import { test } from "node:test";

import { matrixDomainHandler, type MatrixAgentDefinitions, type MatrixDiagnosticEvent } from "./matrix-authority.ts";

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browser = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const owner = { issuer: native.issuer, subject: "MAS-OWNER", principal: "24800000-0000-4000-8000-0000000000a1" };
const claims = (client: string) => ({ active: true, client_id: client, token_type: "access_token", scope: "openid",
  sub: owner.subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });
const row = { is_default: true, status: "active", principal: "24800000-0000-4000-8000-0000000000a2", answering: "cloud" };

function fixture(options: {
  report?: (args: Record<string, unknown>) => unknown;
  browser?: boolean;
} = {}) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const events: Array<{ event: MatrixDiagnosticEvent; fields: Record<string, string | boolean | number> }> = [];
  const agents: MatrixAgentDefinitions = async () => {
    calls.push({ name: "agents", args: null });
    return [row] as never;
  };
  const report = (event: MatrixDiagnosticEvent, fields: Record<string, string | boolean | number>) => {
    events.push({ event, fields });
  };
  const handle = matrixDomainHandler(native, {
    async introspect() { return claims(options.browser ? browser.clientId : native.nativeClientId); },
    async session() { return null as never; },
    async userStatus() { return "active"; },
    async agentUser() { return { id: "x", matrixUser: "@x:example" }; },
  }, async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "owner_time_zone_report") return options.report ? options.report(args) : true;
    return null;
  }, undefined, undefined, undefined, agents, report, undefined, options.browser ? browser : undefined);

  return { calls, events, handle };
}

const get = (headers: Record<string, string> = {}) => new Request("https://api.example/api/matrix/v1/agents", {
  headers: { authorization: "Bearer test-only", ...headers } });

test("a valid report makes exactly one rpc, acknowledges it, and leaves the roster body unchanged", async () => {
  const f = fixture();
  const response = await f.handle(get({ "Atum-Time-Zone": "Asia/Ho_Chi_Minh" }), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), [row]);
  assert.equal(response.headers.get("Atum-Time-Zone-Ack"), "Asia/Ho_Chi_Minh");
  assert.deepEqual(f.calls.filter(call => call.name === "owner_time_zone_report"),
    [{ name: "owner_time_zone_report", args: { p_owner: owner.principal, p_zone: "Asia/Ho_Chi_Minh" } }]);
  assert.deepEqual(f.events.filter(event => event.event === "atum_owner_time_zone"), [{ event: "atum_owner_time_zone", fields: { outcome: "accepted" } }]);
});

test("the ack echoes the sent zone only when the rpc accepted it", async () => {
  const rejected = fixture({ report: () => false });
  const response = await rejected.handle(get({ "Atum-Time-Zone": "Mars/Olympus" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Time-Zone-Ack"), null);
  assert.deepEqual(await response.json(), [row]);
  assert.deepEqual(rejected.events.filter(event => event.event === "atum_owner_time_zone"), [{ event: "atum_owner_time_zone", fields: { outcome: "invalid" } }]);
});

test("invalid and missing headers take no rpc and set no ack", async () => {
  for (const zone of ["+07:00", "asia/tokyo", "", "A".repeat(65), "Asia/Ho_Chi_Minh/Extra/Part/Too"]) {
    const f = fixture();
    const response = await f.handle(get({ "Atum-Time-Zone": zone }), "agents");
    assert.equal(response.status, 200, JSON.stringify(zone));
    assert.equal(response.headers.get("Atum-Time-Zone-Ack"), null, JSON.stringify(zone));
    assert.ok(!f.calls.some(call => call.name === "owner_time_zone_report"), JSON.stringify(zone));
    assert.deepEqual(f.events.filter(event => event.event === "atum_owner_time_zone"), [{ event: "atum_owner_time_zone", fields: { outcome: "invalid" } }], JSON.stringify(zone));
  }
  const missing = fixture();
  const response = await missing.handle(get(), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Time-Zone-Ack"), null);
  assert.ok(!missing.calls.some(call => call.name === "owner_time_zone_report"));
  assert.deepEqual(missing.events.filter(event => event.event === "atum_owner_time_zone"), []);
});

test("the browser roster read never reports and never acknowledges", async () => {
  const f = fixture({ browser: true });
  const response = await f.handle(new Request("https://api.example/api/matrix/web/v1/agents", {
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only", "Atum-Time-Zone": "Asia/Tokyo" } }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Time-Zone-Ack"), null);
  assert.ok(!f.calls.some(call => call.name === "owner_time_zone_report"));
  assert.deepEqual(f.events.filter(event => event.event === "atum_owner_time_zone"), []);
});

test("an rpc failure or timeout answers 200 with no ack and no zone in diagnostics", async () => {
  const failing = fixture({ report: () => { throw new Error("database down"); } });
  const failed = await failing.handle(get({ "Atum-Time-Zone": "Asia/Tokyo" }), "agents");
  assert.equal(failed.status, 200);
  assert.equal(failed.headers.get("Atum-Time-Zone-Ack"), null);
  assert.deepEqual(await failed.json(), [row]);
  assert.deepEqual(failing.events.filter(event => event.event === "atum_owner_time_zone"), [{ event: "atum_owner_time_zone", fields: { outcome: "failed" } }]);

  const slow = fixture({ report: () => new Promise(resolve => setTimeout(() => resolve(true), 1500)) });
  const timedOut = await slow.handle(get({ "Atum-Time-Zone": "America/New_York" }), "agents");
  assert.equal(timedOut.status, 200);
  assert.equal(timedOut.headers.get("Atum-Time-Zone-Ack"), null);
  assert.deepEqual(await timedOut.json(), [row]);
  assert.deepEqual(slow.events.filter(event => event.event === "atum_owner_time_zone"), [{ event: "atum_owner_time_zone", fields: { outcome: "failed" } }]);

  for (const f of [failing, slow]) {
    const diagnostic = JSON.stringify(f.events);
    assert.ok(!diagnostic.includes("Asia/Tokyo") && !diagnostic.includes("America/New_York"),
      "diagnostics never carry the zone value");
  }
});
