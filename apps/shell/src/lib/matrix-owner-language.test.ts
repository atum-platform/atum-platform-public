import assert from "node:assert/strict";
import { test } from "node:test";

import { matrixDomainHandler, type MatrixAgentDefinitions, type MatrixDiagnosticEvent } from "./matrix-authority.ts";

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browser = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const owner = { issuer: native.issuer, subject: "MAS-OWNER", principal: "43900000-0000-4000-8000-0000000000a1" };
const claims = (client: string) => ({ active: true, client_id: client, token_type: "access_token", scope: "openid",
  sub: owner.subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });
const row = { is_default: true, status: "active", principal: "43900000-0000-4000-8000-0000000000a2", answering: "cloud" };

function fixture(options: { report?: (args: Record<string, unknown>) => unknown; browser?: boolean } = {}) {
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
    if (name === "owner_language_report") return options.report ? options.report(args) : (args as { p_language: string }).p_language;
    return null;
  }, undefined, undefined, undefined, agents, report, undefined, options.browser ? browser : undefined);
  return { calls, events, handle };
}

const get = (headers: Record<string, string> = {}) => new Request("https://api.example/api/matrix/v1/agents", {
  headers: { authorization: "Bearer test-only", ...headers } });
const reports = (f: ReturnType<typeof fixture>) => f.calls.filter(call => call.name === "owner_language_report");
const outcomes = (f: ReturnType<typeof fixture>) => f.events.filter(event => event.event === "atum_owner_language");

test("every shipped language reports once, is acknowledged with the stored value and leaves the roster body unchanged", async () => {
  for (const language of ["en", "vi", "ja", "zh", "zh-hant"]) {
    const f = fixture();
    const response = await f.handle(get({ "Atum-Language": language, "Atum-Language-Source": "explicit" }), "agents");
    assert.equal(response.status, 200, language);
    assert.deepEqual(await response.json(), [row], language);
    assert.equal(response.headers.get("Atum-Language-Ack"), language);
    assert.deepEqual(reports(f), [{ name: "owner_language_report",
      args: { p_owner: owner.principal, p_language: language, p_source: "explicit" } }]);
    assert.deepEqual(outcomes(f), [{ event: "atum_owner_language", fields: { outcome: "accepted" } }]);
  }
});

test("the ack is the language now stored: a report that lost to an explicit choice elsewhere is told so", async () => {
  const f = fixture({ report: () => "ja" });
  const response = await f.handle(get({ "Atum-Language": "en", "Atum-Language-Source": "reported" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), "ja");
  assert.deepEqual(reports(f).map(call => (call.args as Record<string, unknown>).p_source), ["reported"]);
});

test("a value outside the closed sets, or a missing source, takes no rpc and sets no ack", async () => {
  const cases: Array<Record<string, string>> = [
    { "Atum-Language": "fr", "Atum-Language-Source": "explicit" },
    { "Atum-Language": "zh-Hant", "Atum-Language-Source": "explicit" },
    { "Atum-Language": "zh-CN", "Atum-Language-Source": "explicit" },
    { "Atum-Language": "", "Atum-Language-Source": "explicit" },
    { "Atum-Language": "en", "Atum-Language-Source": "guess" },
    { "Atum-Language": "en", "Atum-Language-Source": "" },
    { "Atum-Language": "en" },
  ];
  for (const headers of cases) {
    const f = fixture();
    const response = await f.handle(get(headers), "agents");
    assert.equal(response.status, 200, JSON.stringify(headers));
    assert.equal(response.headers.get("Atum-Language-Ack"), null, JSON.stringify(headers));
    assert.deepEqual(await response.json(), [row]);
    assert.equal(reports(f).length, 0, JSON.stringify(headers));
    assert.deepEqual(outcomes(f), [{ event: "atum_owner_language", fields: { outcome: "invalid" } }], JSON.stringify(headers));
  }
  const none = fixture();
  const response = await none.handle(get(), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), null);
  assert.equal(reports(none).length, 0);
  assert.deepEqual(outcomes(none), []);
});

test("a database refusal (null) or an unexpected stored value is invalid and never acknowledged", async () => {
  for (const stored of [null, false, "fr", 7]) {
    const f = fixture({ report: () => stored });
    const response = await f.handle(get({ "Atum-Language": "en", "Atum-Language-Source": "explicit" }), "agents");
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("Atum-Language-Ack"), null, JSON.stringify(stored));
    assert.deepEqual(outcomes(f), [{ event: "atum_owner_language", fields: { outcome: "invalid" } }]);
  }
});

test("the browser roster read never reports and never acknowledges", async () => {
  const f = fixture({ browser: true });
  const response = await f.handle(new Request("https://api.example/api/matrix/web/v1/agents", {
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only",
      "Atum-Language": "en", "Atum-Language-Source": "explicit" } }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), null);
  assert.equal(reports(f).length, 0);
  assert.deepEqual(outcomes(f), []);
});

test("an rpc failure or timeout answers 200 with no ack and no language in diagnostics", async () => {
  const failing = fixture({ report: () => { throw new Error("database down"); } });
  const failed = await failing.handle(get({ "Atum-Language": "ja", "Atum-Language-Source": "explicit" }), "agents");
  assert.equal(failed.status, 200);
  assert.equal(failed.headers.get("Atum-Language-Ack"), null);
  assert.deepEqual(await failed.json(), [row]);
  assert.deepEqual(outcomes(failing), [{ event: "atum_owner_language", fields: { outcome: "failed" } }]);

  const slow = fixture({ report: () => new Promise(resolve => setTimeout(() => resolve("zh-hant"), 1500)) });
  const timedOut = await slow.handle(get({ "Atum-Language": "zh-hant", "Atum-Language-Source": "reported" }), "agents");
  assert.equal(timedOut.status, 200);
  assert.equal(timedOut.headers.get("Atum-Language-Ack"), null);
  assert.deepEqual(outcomes(slow), [{ event: "atum_owner_language", fields: { outcome: "failed" } }]);

  for (const f of [failing, slow]) {
    const diagnostic = JSON.stringify(f.events);
    assert.ok(!diagnostic.includes("zh-hant") && !diagnostic.includes('"ja"'), "diagnostics never carry the language");
  }
});

test("the language report is independent of the time zone report and neither blocks the other", async () => {
  const f = fixture();
  const response = await f.handle(get({ "Atum-Language": "en", "Atum-Language-Source": "reported", "Atum-Time-Zone": "Asia/Ho_Chi_Minh" }), "agents");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), "en");
  assert.equal(response.headers.get("Atum-Time-Zone-Ack") === null, true, "the fixture's rpc stub answers the language only");
  assert.equal(reports(f).length, 1);
});
