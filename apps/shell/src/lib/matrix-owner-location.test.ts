import assert from "node:assert/strict";
import { test } from "node:test";

import { matrixDomainHandler, type MatrixAgentDefinitions, type MatrixDiagnosticEvent } from "./matrix-authority.ts";

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browser = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const owner = { issuer: native.issuer, subject: "MAS-OWNER", principal: "33300000-0000-4000-8000-0000000000a1" };
const claims = (client: string) => ({ active: true, client_id: client, token_type: "access_token", scope: "openid",
  sub: owner.subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });
const row = { is_default: true, status: "active", principal: "33300000-0000-4000-8000-0000000000a2", answering: "cloud" };
const view = { enabled: true, city: "Ho Chi Minh City", country: "VN" };

function fixture(options: {
  report?: (args: Record<string, unknown>) => unknown;
  read?: () => unknown;
  setEnabled?: (args: Record<string, unknown>) => unknown;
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
    if (name === "owner_location_report_status") return options.report ? options.report(args) : "accepted";
    if (name === "owner_location_read") return options.read ? options.read() : view;
    if (name === "owner_location_set_enabled") return options.setEnabled ? options.setEnabled(args) : view;
    return null;
  }, undefined, undefined, undefined, agents, report, undefined, options.browser ? browser : undefined);

  return { calls, events, handle };
}

const get = (headers: Record<string, string> = {}) => new Request("https://api.example/api/matrix/v1/agents", {
  headers: { authorization: "Bearer test-only", ...headers } });
const locationRoute = (method = "GET", body?: string, headers: Record<string, string> = {}) =>
  new Request("https://api.example/api/matrix/v1/owner-location", {
    method,
    headers: { authorization: "Bearer test-only", ...(body ? { "content-type": "application/json" } : {}), ...headers },
    ...(body ? { body } : {}) });

test("edge headers make one report with the decoded, bounded place and acknowledge its source", async () => {
  const f = fixture();
  const response = await f.handle(get({
    "x-vercel-ip-city": "Ho%20Chi%20Minh%20City",
    "x-vercel-ip-country-region": "SG",
    "x-vercel-ip-country": "vn",
    "Atum-Time-Zone": "Asia/Ho_Chi_Minh",
  }), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), [row]);
  assert.equal(response.headers.get("Atum-Location-Ack"), "edge");
  assert.deepEqual(f.calls.filter(call => call.name === "owner_location_report_status"),
    [{ name: "owner_location_report_status", args: { p_owner: owner.principal, p_city: "Ho Chi Minh City",
      p_region: "SG", p_country: "VN", p_zone: "Asia/Ho_Chi_Minh", p_source: "edge" } }]);
  assert.equal(f.calls.filter(call => call.name === "owner_location_read").length, 0);
  assert.deepEqual(f.events.filter(event => event.event === "atum_owner_location"),
    [{ event: "atum_owner_location", fields: { outcome: "accepted", source: "edge" } }]);
});

test("a country alone is a usable edge fact; the missing city and region stay null", async () => {
  const f = fixture();
  const response = await f.handle(get({ "x-vercel-ip-country": "VN" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Location-Ack"), "edge");
  assert.deepEqual(f.calls.filter(call => call.name === "owner_location_report_status"),
    [{ name: "owner_location_report_status", args: { p_owner: owner.principal, p_city: null, p_region: null,
      p_country: "VN", p_zone: null, p_source: "edge" } }]);
});

test("without a usable edge fact the stored zone is reported as a city-only source", async () => {
  const f = fixture();
  const response = await f.handle(get({ "Atum-Time-Zone": "Asia/Ho_Chi_Minh" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Location-Ack"), "zone");
  assert.deepEqual(f.calls.filter(call => call.name === "owner_location_report_status"),
    [{ name: "owner_location_report_status", args: { p_owner: owner.principal, p_city: null, p_region: null,
      p_country: null, p_zone: "Asia/Ho_Chi_Minh", p_source: "zone" } }]);
});

test("no geo headers and no valid zone take no call and set no ack", async () => {
  for (const headers of [{}, { "x-vercel-ip-country": "VNM" }, { "x-vercel-ip-country": "VN", "x-vercel-ip-city": "x".repeat(97) }]) {
    const f = fixture();
    const response = await f.handle(get(headers), "agents");
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("Atum-Location-Ack"), null);
    assert.ok(!f.calls.some(call => call.name === "owner_location_report_status"), JSON.stringify(headers));
  }
});

test("the browser roster read never reports location", async () => {
  const f = fixture({ browser: true });
  const response = await f.handle(new Request("https://api.example/api/matrix/web/v1/agents", {
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only",
      "x-vercel-ip-city": "Hanoi", "x-vercel-ip-country": "VN" } }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Location-Ack"), null);
  assert.ok(!f.calls.some(call => call.name === "owner_location_report_status"));
});

test("an rpc failure or timeout answers 200 with no ack and no place in diagnostics", async () => {
  const failing = fixture({ report: () => { throw new Error("database down"); } });
  const failed = await failing.handle(get({ "x-vercel-ip-city": "Hanoi", "x-vercel-ip-country": "VN" }), "agents");
  assert.equal(failed.status, 200);
  assert.equal(failed.headers.get("Atum-Location-Ack"), null);
  assert.deepEqual(await failed.json(), [row]);
  assert.deepEqual(failing.events, [{ event: "atum_owner_location", fields: { outcome: "failed", source: "edge" } }]);
  assert.equal(failing.calls.filter(call => call.name === "owner_location_read").length, 0);

  const slow = fixture({ report: () => new Promise(resolve => setTimeout(() => resolve("accepted"), 1500)) });
  const timedOut = await slow.handle(get({ "x-vercel-ip-city": "Hanoi", "x-vercel-ip-country": "VN" }), "agents");
  assert.equal(timedOut.status, 200);
  assert.equal(timedOut.headers.get("Atum-Location-Ack"), null);
  assert.deepEqual(slow.events, [{ event: "atum_owner_location", fields: { outcome: "failed", source: "edge" } }]);
  assert.equal(slow.calls.filter(call => call.name === "owner_location_read").length, 0);

  const diagnostic = JSON.stringify(failing.events) + JSON.stringify(slow.events);
  assert.ok(!diagnostic.includes("Hanoi"), "diagnostics never carry the place");
});

test("a refused report while the owner turned it off says disabled in 1 RPC with zero owner_location_read calls", async () => {
  const off = fixture({ report: () => "disabled" });
  const response = await off.handle(get({ "x-vercel-ip-city": "Hanoi", "x-vercel-ip-country": "VN" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Location-Ack"), null);
  assert.deepEqual(await response.json(), [row]);
  assert.deepEqual(off.events, [{ event: "atum_owner_location", fields: { outcome: "disabled", source: "edge" } }]);
  assert.equal(off.calls.filter(call => call.name === "owner_location_report_status").length, 1);
  assert.equal(off.calls.filter(call => call.name === "owner_location_read").length, 0);

  const invalid = fixture({ report: () => "invalid" });
  const refused = await invalid.handle(get({ "x-vercel-ip-city": "Hanoi", "x-vercel-ip-country": "VN" }), "agents");
  assert.equal(refused.status, 200);
  assert.deepEqual(invalid.events, [{ event: "atum_owner_location", fields: { outcome: "invalid", source: "edge" } }]);
  assert.equal(invalid.calls.filter(call => call.name === "owner_location_report_status").length, 1);
  assert.equal(invalid.calls.filter(call => call.name === "owner_location_read").length, 0);
});

test("the owner's own Settings read returns only the switch and the coarse label", async () => {
  const f = fixture();
  const response = await f.handle(locationRoute(), "owner-location");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), view);
  assert.deepEqual(f.calls.filter(call => call.name === "owner_location_read"),
    [{ name: "owner_location_read", args: { p_owner: owner.principal } }]);

  const closed = fixture({ read: () => ({ enabled: true, city: "Hanoi", source: "edge" }) });
  const refused = await closed.handle(locationRoute(), "owner-location");
  assert.equal(refused.status, 503, "an open or unknown key is never returned");

  const stale = fixture({ read: () => ({ enabled: false, city: "Hanoi", region: "Hanoi", country: "VN" }) });
  const stripped = await stale.handle(locationRoute(), "owner-location");
  assert.equal(stripped.status, 200);
  assert.deepEqual(await stripped.json(), { enabled: false }, "an off view never carries a place");
});

test("the switch route accepts exactly one boolean and returns the new view", async () => {
  const f = fixture({ setEnabled: () => ({ enabled: false }) });
  const response = await f.handle(locationRoute("PUT", JSON.stringify({ enabled: false })), "owner-location");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { enabled: false });
  assert.deepEqual(f.calls.filter(call => call.name === "owner_location_set_enabled"),
    [{ name: "owner_location_set_enabled", args: { p_owner: owner.principal, p_enabled: false } }]);

  for (const body of [JSON.stringify({}), JSON.stringify({ enabled: "no" }), JSON.stringify({ enabled: true, extra: 1 }), "null"]) {
    const rejected = fixture();
    const result = await rejected.handle(locationRoute("PUT", body), "owner-location");
    assert.equal(result.status, 400, body);
    assert.ok(!rejected.calls.some(call => call.name === "owner_location_set_enabled"), body);
  }
});

test("the location route is native only and refuses other methods", async () => {
  const f = fixture();
  const deleted = await f.handle(locationRoute("DELETE"), "owner-location");
  assert.equal(deleted.status, 400);

  const web = fixture({ browser: true });
  const refused = await web.handle(new Request("https://api.example/api/matrix/web/v1/owner-location", {
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only" } }), "owner-location");
  assert.equal(refused.status, 404, "the browser allow-list never admits the owner's location");
});
