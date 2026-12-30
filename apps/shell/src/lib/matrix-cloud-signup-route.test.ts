import assert from "node:assert/strict";
import { mock, test } from "node:test";

import { signupOutcome, type CloudSignup, type CloudSignupState } from "./cloud-signup.ts";
import { matrixDomainHandler, type MatrixAgentDefinitions, type MatrixResource } from "./matrix-authority.ts";

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browser = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const owner = { issuer: native.issuer, subject: "MAS-OWNER", principal: "24600000-0000-4000-8000-0000000000a1" };
const agentPrincipal = "24600000-0000-4000-8000-0000000000a2";
const claims = (client: string) => ({ active: true, client_id: client, token_type: "access_token", scope: "openid",
  sub: owner.subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });

type Row = Record<string, unknown>;
const row = (answering: "local" | "cloud"): Row => ({ is_default: true, status: "active", principal: agentPrincipal, answering });

function fixture(options: { reads?: Row[][]; bound?: boolean; provisionFails?: boolean; outcomes?: CloudSignupState[]; browser?: boolean; reportLanguage?: (args: unknown) => string } = {}) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const ensured: Array<{ agent: string; options: unknown }> = [];
  const languageAtEnrollment: string[] = [];
  let ownerLanguage = "en";
  const reads = [...(options.reads ?? [[]])];
  const outcomes = [...(options.outcomes ?? ["no_consent"])];
  const signup: CloudSignup = {
    async ensure(_owner, agent, call) {
      ensured.push({ agent, options: call });
      languageAtEnrollment.push(ownerLanguage);
      const state = outcomes.shift() ?? "no_consent";
      const outcome = signupOutcome(state);
      return outcome ? { state, outcome } : { state };
    },
  };
  const agents: MatrixAgentDefinitions = async () => {
    calls.push({ name: "agents", args: null });
    return (reads.length > 1 ? reads.shift() : reads[0]) as never;
  };
  const handle = matrixDomainHandler(native, {
    async introspect() { return claims(options.browser ? browser.clientId : native.nativeClientId); },
    async session() { throw new Error("no session"); },
    async userStatus() { return "active"; },
    async agentUser(username) { calls.push({ name: "agentUser", args: username }); return { id: "01MASAGENT", matrixUser: `@${username}:example` }; },
  }, async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "owner_language_report" && options.reportLanguage) {
      ownerLanguage = options.reportLanguage(args);
      return ownerLanguage;
    }
    if (name === "matrix_agent_provision_begin") {
      if (options.provisionFails) throw new Error("db down");
      return options.bound ? { state: "bound", agentPrincipal, matrixUser: "@agent:example" }
        : { state: "create", username: "agent-0123456789abcdef0123" };
    }
    if (name === "matrix_agent_provision_finish") return { state: "bound", agentPrincipal, matrixUser: args.p_matrix_user };
    if (name === "matrix_starter_grant") return { state: "granted", amount: 1 };
    return null;
  }, undefined, undefined, undefined, agents, undefined, undefined, options.browser ? browser : undefined,
  undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, signup);
  return { calls, ensured, handle, languageAtEnrollment, names: () => calls.map(call => call.name) };
}

const post = (body: unknown, headers: Record<string, string> = {}) => new Request("https://api.example/api/matrix/v1/assistant", { method: "POST",
  headers: { authorization: "Bearer test-only", "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
const get = () => new Request("https://api.example/api/matrix/v1/agents", { headers: { authorization: "Bearer test-only" } });

test("POST /assistant with {} runs server service-policy signup without client consent", async () => {
  const f = fixture();
  const response = await f.handle(post({}), "assistant");
  assert.equal(response.status, 200);
  assert.deepEqual(f.ensured, [{ agent: agentPrincipal, options: {} }]);
  assert.deepEqual(await response.json(), { agentPrincipal, matrixUser: "@agent-0123456789abcdef0123:example", starter: { state: "granted", amount: 1 } });
});

test("POST /assistant with {disclosureVersion} runs the cloud sign-up after the starter, and answers exactly as before", async () => {
  const f = fixture({ outcomes: ["preparing"] });
  const response = await f.handle(post({ disclosureVersion: 3 }), "assistant");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { agentPrincipal, matrixUser: "@agent-0123456789abcdef0123:example", starter: { state: "granted", amount: 1 } });
  assert.deepEqual(f.ensured, [{ agent: agentPrincipal, options: { disclosureVersion: 3 } }]);
  assert.equal(f.names().at(-1), "matrix_starter_grant", "the sign-up comes after provisioning, which it never gates");
});

test("signup stores the browser language before cloud enrollment", async () => {
  const f = fixture({ reportLanguage: args => (args as { p_language: string }).p_language });
  const response = await f.handle(post({}, { "Atum-Language": "vi", "Atum-Language-Source": "reported" }), "assistant");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), "vi");
  assert.deepEqual(f.languageAtEnrollment, ["vi"]);
  assert.ok(f.names().indexOf("owner_language_report") < f.names().indexOf("matrix_agent_provision_begin"));
});

test("signup acknowledges an existing stored language when it differs from the browser report", async () => {
  const f = fixture({ reportLanguage(args) {
    assert.deepEqual(args, { p_owner: owner.principal, p_language: "vi", p_source: "reported" });
    return "ja"; // An existing account choice wins over the browser report.
  } });
  const response = await f.handle(post({}, { "Atum-Language": "vi", "Atum-Language-Source": "reported" }), "assistant");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), "ja");
  assert.deepEqual(f.languageAtEnrollment, ["ja"]);
});

test("missing owner-language authority never blocks signup", async () => {
  const f = fixture({ reportLanguage() { throw new Error("RPC unavailable"); } });
  const response = await f.handle(post({}, { "Atum-Language": "vi", "Atum-Language-Source": "reported" }), "assistant");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Atum-Language-Ack"), null);
  assert.equal(f.ensured.length, 1);
});

test("a failed provisioning response carries no language acknowledgement", async () => {
  const f = fixture({ provisionFails: true, reportLanguage: () => "vi" });
  const response = await f.handle(post({}, { "Atum-Language": "vi", "Atum-Language-Source": "reported" }), "assistant");
  assert.equal(response.status, 503);
  assert.equal(response.headers.get("Atum-Language-Ack"), null);
});

test("a cloud sign-up that throws never fails provisioning", async () => {
  const failing = matrixDomainHandler(native, { async introspect() { return claims(native.nativeClientId); }, async session() { return null as never; },
    async userStatus() { return "active"; }, async agentUser() { return { id: "x", matrixUser: "@x:example" }; } },
  async name => name === "matrix_resolve_principal" ? owner : name === "matrix_agent_provision_begin"
    ? { state: "bound", agentPrincipal, matrixUser: "@agent:example" } : { state: "granted", amount: 1 },
  undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
  undefined, undefined, undefined, undefined, undefined, { async ensure() { throw new Error("unexpected"); } });
  const response = await failing(post({ disclosureVersion: 1 }), "assistant" as MatrixResource);
  assert.equal(response.status, 200);
});

test("anything but {} or a positive integer disclosureVersion is not a provisioning request", async () => {
  for (const body of [{ disclosureVersion: "1" }, { disclosureVersion: 0 }, { disclosureVersion: -1 }, { disclosureVersion: 1.5 },
    { disclosureVersion: 2 ** 31 }, { disclosureVersion: 1, owner: owner.principal }, { matrixUser: "@x:example" }, []]) {
    const f = fixture();
    assert.equal((await f.handle(post(body), "assistant")).status, 400, JSON.stringify(body));
    assert.ok(!f.names().includes("matrix_agent_provision_begin"));
    assert.deepEqual(f.ensured, []);
  }
});

test("GET /agents for an owner with no default assistant provisions it (phone-first) and reads again", async () => {
  const f = fixture({ reads: [[], [row("local")]] });
  const response = await f.handle(get(), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), [row("local")]);
  assert.deepEqual(f.names().filter(name => name !== "agents"), ["matrix_resolve_principal", "matrix_agent_provision_begin",
    "agentUser", "matrix_agent_provision_finish", "matrix_starter_grant"]);
  assert.equal(f.names().filter(name => name === "agents").length, 2, "read, then read again after provisioning");
  assert.deepEqual(f.ensured, [{ agent: agentPrincipal, options: {} }],
    "fresh provisioning runs service-policy signup once; the same read does not retry it");
});

test("GET /agents never fails because provisioning did", async () => {
  const f = fixture({ reads: [[]], provisionFails: true });
  const response = await f.handle(get(), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), []);
});

test("GET /agents carries a waiting cloud sign-up forward at most once per interval, and shows the switch", async () => {
  const f = fixture({ reads: [[row("local")], [row("cloud")]], outcomes: ["cloud"] });
  const first = await f.handle(get(), "agents");
  assert.deepEqual(await first.json(), [{ ...row("cloud"), cloud_signup: "placed" }]);
  assert.equal(f.ensured.length, 1);
  assert.ok(!f.names().includes("matrix_agent_provision_begin"), "an owner with a default is not provisioned by a read");
  await f.handle(get(), "agents");
  assert.equal(f.ensured.length, 1, "throttled per owner");
});

test("GET /agents retries signup for a default born cloud without a runtime", async () => {
  const f = fixture({ reads: [[row("cloud")]] });
  assert.equal((await f.handle(get(), "agents")).status, 200);
  assert.deepEqual(f.ensured, [{ agent: agentPrincipal, options: { timeoutMs: 3000 } }]);
});

test("the browser read never provisions and never touches the cloud sign-up", async () => {
  const f = fixture({ reads: [[]], browser: true });
  const response = await f.handle(new Request("https://api.example/api/matrix/web/v1/agents", {
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only" } }), "agents");
  assert.equal(response.status, 200);
  assert.ok(!f.names().includes("matrix_agent_provision_begin"));
  assert.deepEqual(f.ensured, []);
});

test("GET /agents retries a waiting sign-up on every read past the interval, so a phone that only waits gets the cloud assistant", async () => {
  let now = 1_000_000;
  const clock = mock.method(Date, "now", () => now);
  try {
    // The controller trusts the enrollment on the third attempt; the person never relaunches or re-consents.
    const f = fixture({ reads: [[row("local")]], outcomes: ["preparing", "preparing", "cloud"] });
    const shown = async () => ((await (await f.handle(get(), "agents")).json()) as Row[])[0]!;
    assert.equal((await shown()).cloud_signup, "pending_trust");
    now += 5_000;
    assert.equal((await shown()).cloud_signup, "pending_trust", "inside the interval: no new attempt, the last answer");
    assert.equal(f.ensured.length, 1);
    now += 20_000;
    assert.equal((await shown()).cloud_signup, "pending_trust");
    assert.equal(f.ensured.length, 2, "a read past the interval tries again");
    assert.ok(f.ensured.every(call => (call.options as { disclosureVersion?: number }).disclosureVersion === undefined), "a read never implies consent");
    now += 21_000;
    await shown();
    assert.equal(f.ensured.length, 3);
  } finally { clock.mock.restore(); }
});

test("GET /agents says why an agent is still on the Mac, only on the default agent's row, and only when it has something to say", async () => {
  const cases: Array<[CloudSignupState, unknown]> = [
    ["preparing", "pending_trust"], ["capacity", "capacity"], ["no_access", "no_offer"], ["consent_refused", "consent_mismatch"],
    ["disclosure_mismatch", "consent_mismatch"], ["no_consent", undefined], ["existing_account", undefined], ["error", undefined],
  ];
  for (const [state, expected] of cases) {
    const other = { is_default: false, status: "active", principal: "24600000-0000-4000-8000-0000000000a9", answering: "local" };
    const f = fixture({ reads: [[row("local"), other]], outcomes: [state] });
    const rows = (await (await f.handle(get(), "agents")).json()) as Row[];
    assert.equal(rows[0]!.cloud_signup, expected, state);
    assert.ok(!("cloud_signup" in rows[1]!), "another agent's row is untouched");
    assert.deepEqual({ ...rows[0], cloud_signup: undefined }, { ...row("local"), cloud_signup: undefined }, "nothing else on the row changes");
  }
});

test("a cloud default reports its signup outcome, and the outcome follows POST /assistant", async () => {
  const f = fixture({ reads: [[row("cloud")]], outcomes: ["cloud"] });
  assert.deepEqual(await (await f.handle(get(), "agents")).json(), [{ ...row("cloud"), cloud_signup: "placed" }]);
  const posted = fixture({ reads: [[row("local")]], outcomes: ["capacity"] });
  await posted.handle(post({ disclosureVersion: 1 }), "assistant");
  const rows = (await (await posted.handle(get(), "agents")).json()) as Row[];
  assert.equal(rows[0]!.cloud_signup, "capacity", "the sign-up's own answer is what the first read reports");
});

test("a placed owner skips signup and the extra roster read beyond both retry interval and outcome TTL", async () => {
  mock.timers.enable({ apis: ["Date"], now: 1_000_000 });
  try {
    const f = fixture({ reads: [[row("cloud")]], outcomes: ["cloud", "error"] });
    await f.handle(get(), "agents");
    const reads = f.calls.filter(call => call.name === "agents").length;
    mock.timers.tick(601_000);
    const response = await f.handle(get(), "agents");
    assert.deepEqual(await response.json(), [{ ...row("cloud"), cloud_signup: "placed" }]);
    assert.equal(f.ensured.length, 1, "no new signup chain after placement");
    assert.equal(f.calls.filter(call => call.name === "agents").length, reads + 1, "only the normal roster read runs");
  } finally { mock.timers.reset(); }
});
