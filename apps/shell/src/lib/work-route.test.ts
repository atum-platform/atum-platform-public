import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { WORK_PLAN_PROVIDERS, WORK_RELAY_PLANS_16, WorkAgentEnrollmentSchema, WorkEnrollmentFactsSchema, WorkSyncPageSchema } from "@atum/protocol";
import { authenticateSupervisor } from "./connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { matrixDeviceServices } from "./device-services.ts";
import { domainRpcError } from "./domain-rpc-error.ts";
import { hasExpiringBundlePayload, hostT3McpServers, hostWork, hostWorkBundle, hostWorkSettlements, hostWorkSubscriptions, hostWorkSelection, workBundleRevision, type HostWorkBundleResponse, type HostWorkBundleSections } from "./host-work.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import { openProviderKey, sealProviderKey, type ProviderCustody } from "./provider-connection-custody.ts";
import { WORK_CONSENT_BODY_MAX_BYTES, WORK_OPERATIONS, WORK_SETTLEMENTS_BODY_MAX_BYTES, isWorkOperation, withWorkFacts, workAgentEnrollments, workAgentSettlements, workAgentSubscriptions, workAgentSelection, workBodyLimit, workGrantAad, workOperation, workT3McpServers } from "./work-route.ts";

const owner = "47500000-0000-4000-8000-000000000001";
const other = "47500000-0000-4000-8000-0000000000ff";
const device = "47500000-0000-4000-8000-000000000002";
const agent = "47500000-0000-4000-8000-000000000003";
const grant = "G".repeat(43);
const custody: ProviderCustody = { sealingKey: randomBytes(32), keyVersion: 7 };
const identity: DomainIdentity = { issuer: "https://auth.test/", subject: "SUBJECT", principal: owner };
const gateId = { deviceServiceId: device, accountId: owner, routeEpoch: 3 };
const facts = {
  surface: "work", workHostname: "work-0123456789abcdef0123456789abcdef.atumplatform.com",
  workUrl: "https://work-0123456789abcdef0123456789abcdef.atumplatform.com/agent/mcp",
  accessTeamDomain: "atumplatform.cloudflareaccess.com", accessAudienceTag: "a".repeat(64), accessClientIds: ["abcdefghijklmnop.access"],
  sessionDurationSeconds: 3600, socketPath: "/Users/nm/.atum/w/g.sock", gateId,
} as const;

function fake(answer: unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => { calls.push({ name, args }); return typeof answer === "function" ? (answer as (n: string, a: unknown) => unknown)(name, args) : answer; };
  return { calls, rpc };
}
const rejects = async (promise: Promise<unknown>, status: number) => {
  await assert.rejects(promise, (error: unknown) => error instanceof CloudAuthorityError && error.status === status);
};

const goHeader = { "x-atum-work-opencode-go": "1" };
const goProvider = "opencode-go";
const goModel = { id: "opencode-go/deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash" };
const goChoice = { provider: "atum-work", plan: goProvider, model: goModel.id };

test("1.6 Mac reports only negotiated native OpenCode Go facts", async () => {
  const report = { operation: "work_subscription_report", deviceServiceId: device, accountId: owner,
    routeEpoch: 3, provider: goProvider, state: "connected", observedAt: 12, models: [goModel] };
  const reply = { deviceServiceId: device, provider: goProvider, state: "connected", observedAt: 12, recordedAt: 13 };
  const r = route(reply);
  assert.equal((await r.post(report)).status, 400);
  assert.equal((await r.post(report, { "x-atum-work-opencode-go": "true" })).status, 400);
  for (const invalid of [
    { accountId: other }, { provider: "opencode_go" }, { state: "disconnected" },
    { models: [{ ...goModel, id: "opencode-go/" }] }, { models: [{ ...goModel, id: "opencode/zen-model" }] },
    { models: [{ ...goModel, credential: "synthetic" }] }, { models: [goModel, goModel] }, { token: "synthetic" },
  ]) assert.equal((await r.post({ ...report, ...invalid }, goHeader)).status, 400);
  assert.deepEqual(r.calls, []);
  const response = await r.post(report, goHeader);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), reply);
  assert.deepEqual(r.calls, [{ name: "device_service_work_subscription_report", args: { p_owner: owner, p_input: report } }]);
  assert.equal((await route({ ...reply, provider: "codex" }).post(report, goHeader)).status, 503);
  assert.equal((await route({ ...reply, deviceServiceId: other }).post(report, goHeader)).status, 503);
});

test("1.6 OpenCode Go consent stays scoped to the selected provider and foreground", async () => {
  const scope = { provider: goProvider, agents: [agent], devices: [device], alsoWhenScheduled: false };
  const set = { operation: "work_consent_set", ...scope };
  const revoke = { operation: "work_consent_revoke", provider: goProvider };
  const read = { operation: "work_subscription_read", provider: goProvider };
  const on = { ...scope, state: "on", grantedAt: 1, revision: 1 };
  const off = { ...scope, agents: [], devices: [], state: "off", revokedAt: 3, revision: 2 };
  const state = { issuedAt: 2, consent: on, facts: [{ deviceServiceId: device, provider: goProvider, status: "connected", models: [goModel] }] };
  const r = route((name: string) => name.endsWith("set") ? on : name.endsWith("revoke") ? off : state);
  for (const body of [set, revoke, read]) assert.equal((await r.post(body)).status, 400);
  assert.equal((await r.post({ ...set, alsoWhenScheduled: true }, goHeader)).status, 400);
  assert.equal((await r.post({ ...set, owner }, goHeader)).status, 400);
  assert.equal(r.calls.length, 0);
  for (const [input, expected, rpc] of [
    [set, on, "device_service_work_consent_set"],
    [read, state, "device_service_work_subscription_state"],
    [revoke, off, "device_service_work_consent_revoke"],
  ] as const) {
    const response = await r.post(input, goHeader);
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), expected);
    assert.deepEqual(r.calls.at(-1), { name: rpc, args: { p_owner: owner, p_input: input } });
  }
  assert.equal((await route({ ...on, alsoWhenScheduled: true }).post(set, goHeader)).status, 503);
  assert.equal((await route({ ...state, facts: [{ ...state.facts[0], provider: "codex" }] }).post(read, goHeader)).status, 503);
});

test("1.6 selection requires the exact model and independent Mac opt-in", async () => {
  const named = { ...goChoice, deviceServiceId: device };
  const choice = { ...named, revision: 6 };
  const write = { operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 5, selection: named };
  const read = { operation: "work_selection_read", agentPrincipal: agent };
  const deviceHeader = { ...goHeader, "x-atum-work-selection-device": "1" };
  const r = route((name: string) => name.endsWith("_set") ? choice : { selection: named, revision: 6 });
  assert.equal((await r.post(write)).status, 400);
  assert.equal((await r.post(write, goHeader)).status, 400);
  for (const model of ["opencode-go/", "deepseek-v4.1-flash", "opencode_go/model", "opencode-go/model/more", "opencode-go/model "]) {
    assert.equal((await r.post({ ...write, selection: { ...named, model } }, deviceHeader)).status, 400);
  }
  assert.equal((await r.post({ ...write, selection: { ...named, effort: "low" } },
    { ...deviceHeader, "x-atum-work-selection-effort": "1" })).status, 400);
  assert.equal(r.calls.length, 0);
  assert.deepEqual(await (await r.post(write, deviceHeader)).json(), choice);
  assert.deepEqual(r.calls[0], { name: "device_service_work_selection_set", args: { p_owner: owner, p_input: write } });
  assert.deepEqual(await (await r.post(read)).json(), { selection: null, revision: 6 });
  assert.deepEqual(await (await r.post(read, goHeader)).json(), { selection: goChoice, revision: 6 });
  assert.deepEqual(await (await r.post(read, deviceHeader)).json(), { selection: named, revision: 6 });
  assert.equal((await route({ ...choice, effort: "low" }).post(write, deviceHeader)).status, 503);
  assert.equal((await route({ ...choice, model: "opencode-go/other" }).post(write, deviceHeader)).status, 503);
  assert.deepEqual(await workAgentSelection(fake({ selection: choice }).rpc)("credential"), { selection: null });
  assert.deepEqual(await workAgentSelection(fake({ selection: choice }).rpc, true)("credential"), { selection: choice });
});

test("1.6 eligibility and ranked machines request the exact negotiated catalogue", async () => {
  const plans = WORK_RELAY_PLANS_16.map(plan => ({ plan, status: plan === goProvider ? "selectable" : "connect",
    models: plan === goProvider ? [goModel] : [] }));
  const merged = WORK_RELAY_PLANS_16.map((plan, index) => ({ ...plans[index]!, machines: plan === goProvider ? [device] : [] }));
  const read = { operation: "work_plan_eligibility_read", agentPrincipal: agent };
  const r = route((name: string, args: { p_plans: string[] }) => ({
    plans: (name.endsWith("_with_machines_read") ? merged : plans).slice(0, args.p_plans.length),
  }));
  assert.deepEqual(await (await r.post(read)).json(), { plans: plans.slice(0, 3) });
  assert.deepEqual(await (await r.post(read, goHeader)).json(), { plans });
  const headers = { ...goHeader, "x-atum-work-selection-device": "1" };
  assert.deepEqual(await (await r.post(read, headers)).json(), { plans: merged });
  assert.deepEqual(r.calls.map(call => [call.name, call.args.p_plans]), [
    ["device_service_work_plan_eligibility_read", WORK_PLAN_PROVIDERS],
    ["device_service_work_plan_eligibility_read", WORK_RELAY_PLANS_16],
    ["device_service_work_plan_eligibility_with_machines_read", WORK_RELAY_PLANS_16],
  ]);
  assert.equal((await route({ plans: plans.slice(0, 3) }).post(read, goHeader)).status, 503);
  assert.equal((await route({ plans: [...plans.slice(0, 3), { ...plans[3], models: [{ ...goModel, id: "model" }] }] }).post(read, goHeader)).status, 503);
  assert.equal((await route({ plans: merged.slice(0, 3) }).post(read, headers)).status, 503);
});

test("1.6 sync forwards its negotiation and projects stored choices for older Macs", async () => {
  const pull = { operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 0, routeEpoch: 3,
    contract: "1.3", planConsent: true };
  const consent = { provider: "codex", state: "off", revision: 0, agents: [], alsoWhenScheduled: false };
  const selections = [{ agentPrincipal: agent, selection: { ...goChoice, revision: 2 } }];
  const planConsents = WORK_RELAY_PLANS_16.map(provider => ({ ...consent, provider, scheduledAgents: [] }));
  const page = { deviceServiceId: device, accountId: owner, issuedAt: 1, fromSeq: 0, headSeq: 0,
    entitled: [agent], changes: [], hasMore: false, consent, selections, planConsents };
  const r = route((_name: string, args: { p_input: typeof pull }) =>
    args.p_input.contract === "1.6" ? page : { ...page, planConsents: planConsents.slice(0, 3) });
  assert.deepEqual(await (await r.post(pull)).json(), { ...page, planConsents: planConsents.slice(0, 3), selections: [] });
  assert.deepEqual(await (await r.post(pull, goHeader)).json(), page);
  assert.deepEqual(r.calls[1], { name: "device_service_work_sync_pull_13", args: { p_owner: owner, p_input: { ...pull, contract: "1.6" } } });
  assert.equal((await r.post({ ...pull, contract: "1.6" })).status, 400);
  assert.deepEqual(await (await r.post({ ...pull, contract: "1.6" }, goHeader)).json(), page);
  for (const body of [
    { ...page, accountId: other }, { ...page, planConsents: undefined },
    { ...page, planConsents: planConsents.slice(0, 3) },
    { ...page, planConsents: [...planConsents.slice(0, 3), { ...planConsents[3], scheduledAgents: [agent] }] },
    { ...page, entitled: [] },
  ]) assert.equal((await route(body).post(pull, goHeader)).status, 503);
});

test("1.6 host subscriptions expose native OpenCode Go only with negotiated foreground bounds", async () => {
  const codex = { deviceServiceId: device, provider: "codex", consented: true, alsoWhenScheduled: true,
    connected: true, consentRevision: 1, appliedRevision: 1 };
  const go = { ...codex, provider: goProvider, alsoWhenScheduled: false };
  const rpc = fake({ owner, agent, subscriptions: [codex, go, { ...go, alsoWhenScheduled: true }] }).rpc;
  assert.deepEqual(await workAgentSubscriptions(rpc)("credential"), { subscriptions: [codex] });
  assert.deepEqual(await workAgentSubscriptions(rpc, true)("credential"), { subscriptions: [codex, go] });
});

// ── Operations ─────────────────────────────────────────────────────────────────────────────────────
test("the operation list is exactly the Work operations and nothing else is one", () => {
  assert.deepEqual([...WORK_OPERATIONS].sort(), [
    "account_connections_read",
    "company_work_cleanup_claim",
    "company_work_cleanup_receipt",
    "company_work_cleanup_status",
    "company_work_host_designate",
    "company_work_host_statement_set",
    "company_work_host_sync",
    "company_work_run_close",
    "company_work_run_open",
    "company_work_ticket_redeem",
    "company_work_ticket_settle",
    "work_account_consent_read", "work_account_consent_revoke", "work_account_consent_set", "work_account_snapshot", "work_agent_add", "work_agent_remove", "work_consent_revoke", "work_consent_set",
    "work_desktop_peer_assertion_mint", "work_desktop_peer_check", "work_desktop_peer_host_clear", "work_desktop_peer_host_set", "work_desktop_peers_read",
    "work_enroll", "work_floor_read", "work_grant_carry", "work_heartbeat", "work_mac_event", "work_mac_settlements",
    "work_phone_directory_read", "work_phone_host_clear", "work_phone_host_set", "work_plan_eligibility_read", "work_plan_readiness_read", "work_power_report", "work_project_classification_clear", "work_project_classifications_read", "work_project_classify", "work_relay_priority_read", "work_relay_priority_set", "work_selection_read", "work_selection_set", "work_subscription_read", "work_subscription_report", "work_sync_ack", "work_sync_pull", "work_t3_mcp_clear", "work_t3_mcp_set",
  ]);
  for (const operation of WORK_OPERATIONS) assert.equal(isWorkOperation(operation), true);
  for (const operation of ["ssh_enroll", "work", "work_", undefined, 3, {}]) assert.equal(isWorkOperation(operation), false);
});

test("enrollment: the Mac's report goes to SQL as the owner's, and only the contract's keys; the answer is validated", async () => {
  const r = fake({ deviceServiceId: device, work: facts });
  const body = { operation: "work_enroll", deviceServiceId: device, socketPath: facts.socketPath, gateId, workGrant: { acceptedAt: 1790000000000, routeEpoch: 3 } };
  assert.deepEqual(await workOperation(r.rpc, owner, body, custody), { deviceServiceId: device, work: facts });
  assert.deepEqual(r.calls, [{ name: "device_service_work_enroll", args: { p_owner: owner, p_input: body } }]);
  for (const extra of [{ workHostname: "evil.example.com" }, { accessAudienceTag: "a".repeat(64) }, { accessClientIds: ["x.access"] }, { agent }]) {
    await rejects(workOperation(fake(null).rpc, owner, { ...body, ...extra }, custody), 400);
  }
  await rejects(workOperation(fake(null).rpc, owner, { ...body, socketPath: "/" + "a".repeat(100) }, custody), 400);
  await rejects(workOperation(fake(null).rpc, owner, { ...body, gateId: { ...gateId, routeEpoch: 0 } }, custody), 400);
});

test("enrollment: a reply about another Mac, or one that is not the facts, is 503, never passed on", async () => {
  const body = { operation: "work_enroll", deviceServiceId: device, socketPath: facts.socketPath, gateId };
  await rejects(workOperation(fake({ deviceServiceId: other, work: facts }).rpc, owner, body, custody), 503);
  await rejects(workOperation(fake({ deviceServiceId: device, work: { ...facts, accessClientIds: ["a.access", "b.access", "c.access"] } }).rpc, owner, body, custody), 503);
  assert.deepEqual(await workOperation(fake({ deviceServiceId: device, work: null }).rpc, owner, body, custody), { deviceServiceId: device, work: null });
});

test("sync: a pull and an ack name the owner's account only and the page is validated against the contract", async () => {
  const pull = { operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 4, routeEpoch: 3 };
  const page = { deviceServiceId: device, accountId: owner, issuedAt: 1790000000000, fromSeq: 4, headSeq: 6, entitled: [agent],
    changes: [{ seq: 5, kind: "agent_added", agentPrincipal: agent, at: 1790000000001 }, { seq: 6, kind: "device_revoked", at: 1790000000002 }], hasMore: false };
  const r = fake(page);
  assert.deepEqual(await workOperation(r.rpc, owner, pull, custody), page);
  assert.equal(WorkSyncPageSchema.safeParse(page).success, true);
  assert.deepEqual(r.calls[0], { name: "device_service_work_sync_pull", args: { p_owner: owner, p_input: pull } });
  await rejects(workOperation(fake(page).rpc, owner, { ...pull, accountId: other }, custody), 400);
  await rejects(workOperation(fake(page).rpc, owner, { ...pull, extra: 1 }, custody), 400);
  await rejects(workOperation(fake({ ...page, fromSeq: 9 }).rpc, owner, pull, custody), 503); // a page that starts after its head
  const ack = { operation: "work_sync_ack", deviceServiceId: device, accountId: owner, appliedSeq: 6, settledSeq: 5, routeEpoch: 3, appliedAt: 1790000000003 };
  const a = fake({ deviceServiceId: device, appliedSeq: 6, settledSeq: 5, headSeq: 6 });
  assert.deepEqual(await workOperation(a.rpc, owner, ack, custody), { deviceServiceId: device, appliedSeq: 6, settledSeq: 5, headSeq: 6 });
  await rejects(workOperation(fake(null).rpc, owner, { ...ack, settledSeq: 7 }, custody), 400); // settled passes applied
  await rejects(workOperation(fake(null).rpc, owner, { ...ack, accountId: other }, custody), 400);
});

test("a Mac event keeps the contract's agent rule and the owner's account", async () => {
  const route = { operation: "work_mac_event", deviceServiceId: device, accountId: owner, kind: "route_opened", routeEpoch: 3, at: 1790000000000 };
  const r = fake({ deviceServiceId: device, routeEpoch: 3, routeState: "open" });
  assert.deepEqual(await workOperation(r.rpc, owner, route, custody), { deviceServiceId: device, routeEpoch: 3, routeState: "open" });
  assert.deepEqual(r.calls[0]!.args, { p_owner: owner, p_input: route });
  await rejects(workOperation(fake(null).rpc, owner, { ...route, accountId: other }, custody), 400);
  // WorkMacEventSchema is the contract's: a route event with an agent, or an unknown kind, is whatever the mirror says; SQL refuses the rest.
  await rejects(workOperation(fake(null).rpc, owner, { ...route, kind: "route_sideways" }, custody), 400);
});

test("a grant carry is sealed before SQL, bound to owner, Mac and agent, and never echoed", async () => {
  const carry = { operation: "work_grant_carry", gateId, agentPrincipal: agent, grant, agentGeneration: 2, mintedAt: 1790000000000, expiresAt: 1790003600000 };
  const r = fake({ deviceServiceId: device, agentPrincipal: agent, agentGeneration: 2, expiresAt: 1790003600000 });
  const reply = await workOperation(r.rpc, owner, carry, custody);
  assert.deepEqual(reply, { deviceServiceId: device, agentPrincipal: agent, agentGeneration: 2, expiresAt: 1790003600000 });
  assert.equal(JSON.stringify(reply).includes(grant), false);
  const call = r.calls[0]!;
  assert.equal(call.name, "device_service_work_grant_carry");
  assert.equal(JSON.stringify(call.args).includes(grant), false, "the plaintext grant never reaches SQL");
  assert.equal("grant" in (call.args.p_input as object), false);
  assert.deepEqual(call.args.p_input, { operation: "work_grant_carry", deviceServiceId: device, gateId, agentPrincipal: agent, agentGeneration: 2, mintedAt: 1790000000000, expiresAt: 1790003600000 });
  assert.equal(call.args.p_key_version, 7);
  assert.match(String(call.args.p_sealed), /^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{16,255}$/u, "the sealed envelope fits the SQL check");
  assert.equal(openProviderKey(String(call.args.p_sealed), custody, "work_grant", workGrantAad(owner, device, agent)), grant);
  assert.throws(() => openProviderKey(String(call.args.p_sealed), custody, "work_grant", workGrantAad(owner, device, other)), CloudAuthorityError, "another agent's row never opens it");
  assert.throws(() => openProviderKey(String(call.args.p_sealed), custody, "work_grant", workGrantAad(other, device, agent)), CloudAuthorityError, "another account's row never opens it");
  assert.throws(() => openProviderKey(String(call.args.p_sealed), custody, "matrix_runtime", workGrantAad(owner, device, agent)), CloudAuthorityError, "a different purpose never opens it");
});

test("a grant carry without custody is a closed 503 with no SQL call; a bad grant or account is 400", async () => {
  const carry = { operation: "work_grant_carry", gateId, agentPrincipal: agent, grant, agentGeneration: 1, mintedAt: 1, expiresAt: 2 };
  const none = fake(null);
  await rejects(workOperation(none.rpc, owner, carry, null), 503);
  assert.deepEqual(none.calls, []);
  for (const bad of [{ grant: "short" }, { grant: grant + "G" }, { grant: "!".repeat(43) }, { gateId: { ...gateId, accountId: other } }, { extra: true }]) {
    const r = fake(null);
    await rejects(workOperation(r.rpc, owner, { ...carry, ...bad }, custody), 400);
    assert.deepEqual(r.calls, []);
  }
});

test("the owner's per-Mac agent switch carries two ids and nothing else", async () => {
  const r = fake({ deviceServiceId: device, agentPrincipal: agent, excluded: true, headSeq: 9 });
  assert.deepEqual(await workOperation(r.rpc, owner, { operation: "work_agent_remove", deviceServiceId: device, agentPrincipal: agent }, custody),
    { deviceServiceId: device, agentPrincipal: agent, excluded: true, headSeq: 9 });
  assert.deepEqual(r.calls[0], { name: "device_service_work_agent_set", args: { p_owner: owner, p_input: { operation: "work_agent_remove", deviceServiceId: device, agentPrincipal: agent } } });
  await rejects(workOperation(fake(null).rpc, owner, { operation: "work_agent_add", deviceServiceId: device, agentPrincipal: agent, scope: "owner" }, custody), 400);
  await rejects(workOperation(fake(null).rpc, owner, { operation: "work_agent_add", deviceServiceId: device }, custody), 400);
});

// ── The device-services route ──────────────────────────────────────────────────────────────────────
function route(answer: unknown, options: { open?: boolean } = {}) {
  const r = fake(answer);
  const mas = { userMatrixId: async () => "@x:atumplatform.com" } as unknown as MasAuthority;
  const handle = matrixDeviceServices(r.rpc, { open: () => options.open !== false, mas: () => mas, workCustody: () => custody });
  const post = (body: unknown, headers: Record<string, string> = {}) => handle(identity, new Request("https://api.test/api/matrix/v1/device-services",
    { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) }), "device-services");
  return { ...r, handle, post };
}

test("the device-services POST serves a Work operation as the owner and a closed cloud refuses it before SQL", async () => {
  const pull = { operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 0, routeEpoch: 1 };
  const page = { deviceServiceId: device, accountId: owner, issuedAt: 1790000000000, fromSeq: 0, headSeq: 0, entitled: [], changes: [], hasMore: false };
  const ok = route(page);
  const response = await ok.post(pull);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), page);
  assert.equal(ok.calls[0]!.name, "device_service_work_sync_pull");
  const closed = route(page, { open: false });
  assert.equal((await closed.post(pull)).status, 503);
  assert.deepEqual(closed.calls, []);
  const refused = route(page);
  assert.equal((await refused.post({ ...pull, accountId: other })).status, 400);
  assert.deepEqual(refused.calls, []);
});

test("the list merges the Work facts into each Mac as an optional block, and never fails because of them", async () => {
  const record = { deviceServiceId: device, displayName: "MacBook Pro", platform: "macos", identityKeyId: "a".repeat(43), approvalKeyId: "b".repeat(43),
    matrix: { deviceId: "WORKMAC", fingerprint: "a".repeat(43) }, enrollmentEpoch: 1, scopes: ["terminal"], pinnedControllerKeys: ["c".repeat(43)], state: "active",
    revokeSeq: 0, createdAt: 1790000000000, rotatedAt: null, revokedAt: null };
  const read = (answers: Record<string, unknown>, fail = false) => route((name: string) => {
    if (name === "device_services_list") return { deviceServices: [record] };
    if (fail) throw new CloudAuthorityError(503);
    return answers[name];
  });
  const get = (r: ReturnType<typeof read>) => r.handle(identity, new Request("https://api.test/api/matrix/v1/device-services"), "device-services");
  const withFacts = await (await get(read({ device_service_work_facts_list: { work: { [device]: facts } } }))).json() as { deviceServices: Array<Record<string, unknown>> };
  assert.deepEqual(withFacts.deviceServices[0]!.work, facts);
  assert.equal(WorkEnrollmentFactsSchema.safeParse(withFacts.deviceServices[0]!.work).success, true);
  assert.deepEqual({ ...withFacts.deviceServices[0], work: undefined }, { ...record, work: undefined }, "the existing record is untouched");
  const without = await (await get(read({ device_service_work_facts_list: { work: {} } }))).json() as { deviceServices: Array<Record<string, unknown>> };
  assert.equal("work" in without.deviceServices[0]!, false, "T13: an older Mac, or one not ready, has no work block");
  const failing = await get(read({}, true));
  assert.equal(failing.status, 200, "a failing facts read leaves the Mac list as it was");
  assert.equal("work" in ((await failing.json()) as { deviceServices: Array<Record<string, unknown>> }).deviceServices[0]!, false);
  const malformed = await (await get(read({ device_service_work_facts_list: { work: { [device]: { ...facts, accessClientIds: [] } } } }))).json() as { deviceServices: Array<Record<string, unknown>> };
  assert.equal("work" in malformed.deviceServices[0]!, false, "facts that fail the contract are never shown");
  const direct = await withWorkFacts(fake({ work: { [other]: facts } }).rpc, owner, { deviceServices: [record] });
  assert.equal("work" in direct.deviceServices[0]!, false, "facts for a Mac that is not in the list are not attached");
});

// ── The agent's enrollment ─────────────────────────────────────────────────────────────────────────
const sealFor = (device_: string, agent_: string, value = grant) => sealProviderKey(value, custody, "work_grant", workGrantAad(owner, device_, agent_));
const row = (overrides: Record<string, unknown> = {}) => ({ deviceServiceId: device, accountId: owner, routeEpoch: 3, work: facts, agentGeneration: 2,
  mintedAt: 1790000000000, expiresAt: 1790003600000, sealedGrant: sealFor(device, agent), keyVersion: 7, ...overrides });

test("the agent's enrollment is exactly work.agent.enrollment, with the grant opened in memory", async () => {
  const read = workAgentEnrollments(fake({ owner, agent, enrollments: [row()] }).rpc, {}, () => custody);
  const result = await read("credential");
  assert.equal(result.enrollments.length, 1);
  const enrollment = WorkAgentEnrollmentSchema.parse(result.enrollments[0]);
  assert.deepEqual(enrollment, { workUrl: facts.workUrl, gateId, agentPrincipal: agent, accessClientId: "abcdefghijklmnop.access", grant,
    agentGeneration: 2, mintedAt: 1790000000000, expiresAt: 1790003600000, launchDeadlineSeconds: 120 });
});

test("an envelope sealed for another Mac or agent, or a row that is not the contract, serves nothing", async () => {
  const other_device = "47500000-0000-4000-8000-0000000000d2";
  const read = (rows: unknown[]) => workAgentEnrollments(fake({ owner, agent, enrollments: rows }).rpc, {}, () => custody)("credential");
  assert.deepEqual((await read([row({ sealedGrant: sealFor(other_device, agent) })])).enrollments, []);
  assert.deepEqual((await read([row({ sealedGrant: sealFor(device, other) })])).enrollments, []);
  const foreignKey: ProviderCustody = { sealingKey: randomBytes(32), keyVersion: 7 };
  const sealedElsewhere = sealProviderKey(grant, foreignKey, "work_grant", workGrantAad(owner, device, agent));
  assert.deepEqual((await read([row({ sealedGrant: sealedElsewhere })])).enrollments, [], "an envelope this process's key cannot open");
  assert.deepEqual((await read([row({ work: { ...facts, gateId: { ...gateId, accountId: other } } })])).enrollments, [], "facts naming another account");
  const mixed = await read([row({ sealedGrant: sealFor(other_device, agent) }), row()]);
  assert.equal(mixed.enrollments.length, 1, "a Mac that cannot be served does not take down the others");
  await rejects(read([{ ...row(), extra: "x" }]), 503); // SQL answered outside the contract: the whole read is the platform's fault
  await rejects(read([row({ sealedGrant: "v1.garbage" })]), 503);
  await rejects(workAgentEnrollments(fake({ owner, agent, enrollments: [row()] }).rpc, {}, () => null)("credential"), 503);
  assert.deepEqual((await workAgentEnrollments(fake({ owner, agent, enrollments: [] }).rpc, {}, () => null)("credential")).enrollments, [], "nothing to open needs no custody");
});

// ── The host route ─────────────────────────────────────────────────────────────────────────────────
const computer = "47500000-0000-4000-8000-000000000a03";
const incarnation = "47500000-0000-4000-8000-000000000a04";
const runtime = "synthetic-runtime";
function host() {
  const state = { revoked: false };
  const authenticate = authenticateSupervisor({
    enrollments: async () => [{ computer, incarnation, owners: [owner], digest: createHash("sha256").update("synthetic-host-secret").digest("hex") }],
    checkRuntime: async credential => { assert.equal(credential, runtime); if (state.revoked) throw new BoundaryError(403);
      return { owner, agent, computer, incarnation, generation: 1, audience: "owner", runtime: "hermes", state: "active", desired: "running" }; },
  });
  const request = (body: unknown, headers: Record<string, string> = {}) => new Request("https://shell.test/api/matrix/v1/cloud/host/work-enrollments", { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret", "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
  return { state, authenticate, request };
}
const envelope = (extra: Record<string, unknown> = {}) => ({ owner, agent, generation: 1, operationId: "operation-one", processCredentialId: "a".repeat(64), ...extra });

test("host: the bound agent's enrollments are released only to the same host and process", async () => {
  const h = host();
  const handle = hostWork({ authenticateSupervisor: h.authenticate, enrollments: async credential => { assert.equal(credential, runtime); return { enrollments: [{ ok: 1 }] }; } });
  const response = await handle(h.request(envelope()));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
  assert.deepEqual(await response.json(), { enrollments: [{ ok: 1 }] });
  const revoking = hostWork({ authenticateSupervisor: h.authenticate, enrollments: async () => { h.state.revoked = true; return { enrollments: [{ grant: "leak" }] }; } });
  const refused = await revoking(h.request(envelope()));
  assert.equal(refused.status, 403);
  assert.equal(JSON.stringify(await refused.json()).includes("leak"), false, "a process revoked while the grants were opened never receives them");
});

test("host: header, body and identity refusals never reach the read", async () => {
  const refusals: Array<[unknown, Record<string, string>]> = [
    [envelope(), { origin: "https://evil.test" }], [envelope(), { cookie: "session=owner" }], [envelope(), { "x-atum-runtime-credential": "" }],
    [envelope({ owner: agent }), {}], [envelope({ agent: owner }), {}], [envelope({ generation: 2 }), {}], [envelope({ extra: 1 }), {}], [envelope({ processCredentialId: "nope" }), {}],
  ];
  for (const [body, headers] of refusals) {
    const h = host(); let reads = 0;
    const handle = hostWork({ authenticateSupervisor: h.authenticate, enrollments: async () => { reads++; return { enrollments: [] }; } });
    assert.ok([400, 401, 403].includes((await handle(h.request(body, headers))).status), JSON.stringify(body));
    assert.equal(reads, 0);
  }
});

test("host: a closed domain error is a bare status and carries no reason or text", async () => {
  for (const status of [403, 503] as const) {
    const h = host();
    const handle = hostWork({ authenticateSupervisor: h.authenticate, enrollments: async () => { throw new CloudAuthorityError(status, "t3_model_unavailable for https://fixture.example.test/mcp"); } });
    const response = await handle(h.request(envelope()));
    assert.equal(response.status, status);
    assert.deepEqual(await response.json(), { state: status === 503 ? "unavailable" : "refused" });
  }
});

// ── How a SQL refusal reaches the Mac ──────────────────────────────────────────────────────────────
test("the Work refusals keep their status and publish their reason", () => {
  const as = (message: string, details: string, code = "P0001") => domainRpcError("device_service_work_sync_pull", { code, message, details }) as unknown as { status: number; reason?: string };
  const cases: Array<[string, string, string, number, string | undefined]> = [
    ["matrix_conflict", "stale_epoch", "PT409", 409, "stale_epoch"], ["matrix_conflict", "ahead_of_head", "PT409", 409, "ahead_of_head"],
    ["matrix_conflict", "stale_generation", "PT409", 409, "stale_generation"], ["matrix_conflict", "stale_grant", "PT409", 409, "stale_grant"],
    ["matrix_conflict", "stale_enrollment", "PT409", 409, "stale_enrollment"], // a native key rotation: the route is bound to the older enrollment epoch
    ["matrix_conflict", "audience_conflict", "PT409", 409, "audience_conflict"], ["matrix_denied", "route_closed", "P0001", 403, "route_closed"],
    ["matrix_denied", "not_eligible", "P0001", 403, "not_eligible"], ["matrix_denied", "revoked", "P0001", 403, "revoked"],
    ["matrix_invalid", "invalid", "P0001", 400, "invalid"], ["matrix_not_found", "not_enrolled", "P0001", 404, undefined],
  ];
  for (const [message, details, code, status, reason] of cases) {
    const error = as(message, details, code);
    assert.equal(error.status, status, `${message}:${details}`);
    assert.equal(error.reason, reason, `${message}:${details}`);
  }
  assert.equal(domainRpcError("agent_runtime_work_enrollments", { code: "P0001", message: "runtime_credential_denied" }).constructor.name, "MatrixAuthorityError");
  assert.equal((domainRpcError("agent_runtime_work_enrollments", { code: "P0001", message: "runtime_stale" }) as unknown as { status: number }).status, 403);
});

// ── Settlement reports and the agent's read (atum.work-route/1.1) ──────────────────────────────────
const request1 = "wdXerh_MNHDw2Y71qqqc08";
const request2 = "Qm3Vt9bRk0LzXc1Ae7NpUa";
const stopReport = (overrides: Record<string, unknown> = {}) => ({ agentPrincipal: agent, requestId: request1, routeEpochAtAdmit: 3, agentGenerationAtAdmit: 2,
  scope: "agent", outcome: "stopped", revocationId: 7, settledAt: 1790000000000, ...overrides });
const settlementsBody = (reports: unknown[], overrides: Record<string, unknown> = {}) => ({ operation: "work_mac_settlements", deviceServiceId: device, accountId: owner, routeEpoch: 3, reports, ...overrides });

test("settlements: the Mac's reports go to SQL as the owner's, exactly as sent, and the count comes back", async () => {
  const r = fake({ deviceServiceId: device, accepted: 1, ignored: 1 });
  const body = settlementsBody([stopReport(), stopReport({ requestId: request2, scope: "route", outcome: "never_sent" })]);
  assert.deepEqual(await workOperation(r.rpc, owner, body, custody), { deviceServiceId: device, accepted: 1, ignored: 1 });
  assert.deepEqual(r.calls, [{ name: "device_service_work_mac_settlements", args: { p_owner: owner, p_input: body } }]);
});

test("settlements: anything outside the contract is 400 before SQL, content included", async () => {
  const bad: Array<Record<string, unknown>> = [
    settlementsBody([]), settlementsBody(Array.from({ length: 65 }, (_, index) => stopReport({ requestId: `${request1.slice(0, 19)}${String(index).padStart(3, "0")}` }))),
    settlementsBody([stopReport({ threadId: "mcp:launch:x" })]), settlementsBody([stopReport({ task: "do the thing" })]), settlementsBody([stopReport({ ownerEvent: "$abc" })]),
    settlementsBody([stopReport({ outcome: "completed" })]), settlementsBody([stopReport({ scope: "mac" })]), settlementsBody([stopReport({ requestId: "short" })]),
    settlementsBody([stopReport({ routeEpochAtAdmit: 4 })]), // admitted above the Mac's current epoch (3)
    settlementsBody([stopReport()], { accountId: other }), settlementsBody([stopReport()], { extra: 1 }), settlementsBody([stopReport()], { routeEpoch: 0 }),
  ];
  for (const body of bad) {
    const r = fake(null);
    await rejects(workOperation(r.rpc, owner, body, custody), 400);
    assert.deepEqual(r.calls, [], JSON.stringify(body).slice(0, 80));
  }
});

test("settlements: a reply about another Mac, or one that counts more than was sent, is 503, never a count the Mac clears on", async () => {
  const body = settlementsBody([stopReport()]);
  await rejects(workOperation(fake({ deviceServiceId: other, accepted: 1, ignored: 0 }).rpc, owner, body, custody), 503);
  await rejects(workOperation(fake({ deviceServiceId: device, accepted: 2, ignored: 0 }).rpc, owner, body, custody), 503);
  await rejects(workOperation(fake({ deviceServiceId: device, accepted: 1 }).rpc, owner, body, custody), 503);
  // The Mac clears its queue on any 2xx: a reply that accounts for fewer reports than it sent is as wrong as one that counts more.
  await rejects(workOperation(fake({ deviceServiceId: device, accepted: 0, ignored: 0 }).rpc, owner, body, custody), 503);
  const two = settlementsBody([stopReport(), stopReport({ requestId: request2 })]);
  await rejects(workOperation(fake({ deviceServiceId: device, accepted: 1, ignored: 0 }).rpc, owner, two, custody), 503);
  assert.deepEqual(await workOperation(fake({ deviceServiceId: device, accepted: 0, ignored: 2 }).rpc, owner, two, custody), { deviceServiceId: device, accepted: 0, ignored: 2 });
});

test("settlements: the device-services POST serves it, and a closed cloud refuses it before SQL", async () => {
  const ok = route({ deviceServiceId: device, accepted: 1, ignored: 0 });
  const response = await ok.post(settlementsBody([stopReport()]));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { deviceServiceId: device, accepted: 1, ignored: 0 });
  const closed = route({}, { open: false });
  assert.equal((await closed.post(settlementsBody([stopReport()]))).status, 503);
  assert.deepEqual(closed.calls, []);
});

// A full batch (64 reports) is about 14 KB: bigger than the 8 KiB every other device-services operation is held to.
const batchOf = (count: number, wide = false) => settlementsBody(Array.from({ length: count }, (_, index) => stopReport({
  requestId: wide ? `${"r".repeat(60)}${String(index).padStart(4, "0")}` : `${request1.slice(0, 18)}${String(index).padStart(4, "0")}`,
  ...(wide ? { routeEpochAtAdmit: 3, agentGenerationAtAdmit: 999999999, revocationId: 999999999999999, settledAt: 999999999999999, scope: "route", outcome: "nothing_started" } : {}) })));
const sizeOf = (body: unknown) => new TextEncoder().encode(JSON.stringify(body)).byteLength;

test("settlements: a full 64-report batch is served through the real POST handler, though it is over the 8 KiB every other operation gets", async () => {
  for (const wide of [false, true]) {
    const body = batchOf(64, wide);
    assert.ok(sizeOf(body) > 8192 && sizeOf(body) <= WORK_SETTLEMENTS_BODY_MAX_BYTES, `the batch measures ${sizeOf(body)} bytes`);
    const ok = route({ deviceServiceId: device, accepted: 60, ignored: 4 });
    const response = await ok.post(body);
    assert.equal(response.status, 200, `wide=${wide}`);
    assert.deepEqual(await response.json(), { deviceServiceId: device, accepted: 60, ignored: 4 });
    assert.equal(ok.calls.length, 1);
    assert.equal((ok.calls[0]!.args.p_input as { reports: unknown[] }).reports.length, 64);
  }
});

test("settlements: the Mac is never told 2xx unless every report is accounted for (through the POST handler)", async () => {
  const body = batchOf(64);
  for (const answer of [{ deviceServiceId: device, accepted: 63, ignored: 0 }, { deviceServiceId: device, accepted: 64, ignored: 1 }, { deviceServiceId: device, accepted: 0, ignored: 0 }]) {
    const response = await route(answer).post(body);
    assert.equal(response.status, 503, JSON.stringify(answer));
  }
  assert.equal((await route({ deviceServiceId: device, accepted: 64, ignored: 0 }).post(body)).status, 200);
});

test("the settlement bound is for that operation only: another operation over 8 KiB, and a settlement body over its own bound, are refused before SQL", async () => {
  const pad = "x".repeat(9000);
  for (const body of [{ operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 0, routeEpoch: 1, pad },
    { ...batchOf(64), operation: "work_sync_ack" }, { operation: "work_enroll", deviceServiceId: device, socketPath: facts.socketPath, gateId, pad }]) {
    const r = route(null);
    assert.equal((await r.post(body)).status, 400);
    assert.deepEqual(r.calls, []);
  }
  const over = { ...batchOf(64, true), pad: "x".repeat(WORK_SETTLEMENTS_BODY_MAX_BYTES) };
  const r = route(null);
  assert.equal((await r.post(over)).status, 400);
  assert.deepEqual(r.calls, []);
  // 65 reports are still invalid, whatever the byte bound.
  const sixtyFive = route(null);
  assert.equal((await sixtyFive.post(batchOf(65))).status, 400);
  assert.deepEqual(sixtyFive.calls, []);
});

test("the agent's settlements are its own reports, content-free, and a bad row is dropped", async () => {
  const good = (requestId: string, overrides: Record<string, unknown> = {}) => ({ deviceServiceId: device, requestId, scope: "agent", outcome: "stopped", routeEpochAtAdmit: 3,
    agentGenerationAtAdmit: 2, settledAt: 1790000000000, ...overrides });
  const sql = { owner, agent, settlements: [
    good(request1), good(request2, { scope: "route", outcome: "never_sent", settledAt: 1790000000001 }),
    good(request2, { outcome: "completed" }), // not the contract
    { ...good(request2), threadId: "t" }, // content
  ] };
  const r = fake(sql);
  const result = await workAgentSettlements(r.rpc)("credential");
  assert.deepEqual(result.settlements, [sql.settlements[0], sql.settlements[1]]);
  assert.deepEqual(r.calls, [{ name: "agent_runtime_work_settlements", args: { p_credential: "credential" } }], "the read names nothing but the credential");
  await rejects(workAgentSettlements(fake({ owner, agent }).rpc)("credential"), 503);
  await rejects(workAgentSettlements(fake({ ...sql, extra: 1 }).rpc)("credential"), 503);
  await rejects(workAgentSettlements(fake({ owner, agent, settlements: Array.from({ length: 65 }, () => good(request1)) }).rpc)("credential"), 503);
  assert.deepEqual((await workAgentSettlements(fake({ owner, agent, settlements: [] }).rpc)("credential")).settlements, [], "absence is an empty list, never a guess");
});

test("host settlements: the bound agent's reports are released only to the same host and process", async () => {
  const h = host();
  const requestFor = (body: unknown, headers: Record<string, string> = {}) => new Request("https://shell.test/api/matrix/v1/cloud/host/work-settlements", { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret", "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
  const handle = hostWorkSettlements({ authenticateSupervisor: h.authenticate, settlements: async credential => {
    assert.equal(credential, runtime); return { settlements: [{ requestId: request1 }] }; } });
  const response = await handle(requestFor(envelope()));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
  assert.deepEqual(await response.json(), { settlements: [{ requestId: request1 }] });
  const revoking = hostWorkSettlements({ authenticateSupervisor: h.authenticate, settlements: async () => { h.state.revoked = true; return { settlements: [{ leak: 1 }] }; } });
  const refused = await revoking(requestFor(envelope()));
  assert.equal(refused.status, 403);
  assert.equal(JSON.stringify(await refused.json()).includes("leak"), false, "a process revoked during the read never receives it");
  const refusals: Array<[unknown, Record<string, string>]> = [
    [envelope({ requestIds: [request1] }), {}], [envelope({ agentPrincipal: agent }), {}], [envelope({ deviceServiceId: device }), {}], // the read names nothing
    [envelope({ agent: owner }), {}], [envelope({ owner: agent }), {}], [envelope({ generation: 2 }), {}], [envelope({ processCredentialId: "nope" }), {}],
    [envelope(), { origin: "https://evil.test" }], [envelope(), { cookie: "s=1" }], [envelope(), { "x-atum-runtime-credential": "" }],
  ];
  for (const [body, headers] of refusals) {
    const fresh = host(); let reads = 0;
    const guarded = hostWorkSettlements({ authenticateSupervisor: fresh.authenticate, settlements: async () => { reads++; return { settlements: [] }; } });
    assert.ok([400, 401, 403].includes((await guarded(requestFor(body, headers))).status), JSON.stringify(body));
    assert.equal(reads, 0);
  }
  const closed = host();
  const failing = hostWorkSettlements({ authenticateSupervisor: closed.authenticate, settlements: async () => { throw new CloudAuthorityError(503, "unavailable"); } });
  const down = await failing(requestFor(envelope()));
  assert.equal(down.status, 503);
  assert.deepEqual(Object.keys((await down.json()) as object), ["state"], "only a closed state, no reason or text");
});

test("a SQL refusal of the settlement read keeps the host route's bare statuses", () => {
  assert.equal(domainRpcError("agent_runtime_work_settlements", { code: "P0001", message: "runtime_credential_denied" }).constructor.name, "MatrixAuthorityError");
  assert.equal((domainRpcError("agent_runtime_work_settlements", { code: "P0001", message: "runtime_stale" }) as unknown as { status: number }).status, 403);
  const as = (message: string, details: string, code = "P0001") => domainRpcError("device_service_work_mac_settlements", { code, message, details }) as unknown as { status: number; reason?: string };
  assert.deepEqual([as("matrix_conflict", "stale_epoch", "PT409").status, as("matrix_conflict", "stale_epoch", "PT409").reason], [409, "stale_epoch"]);
  assert.equal(as("matrix_invalid", "invalid").status, 400);
});

// ── atum.work-route/1.2: the plan fact, the consent record, revocation in the sync, the cloud's read ─────────────────
const consentRecord = (overrides: Record<string, unknown> = {}) => ({ provider: "codex", state: "on", agents: [agent], devices: [device], alsoWhenScheduled: false, revision: 1, grantedAt: 1790000000000, ...overrides });
const offRecord = { provider: "codex", state: "off", agents: [], devices: [], alsoWhenScheduled: false, revision: 0 };
const report = (overrides: Record<string, unknown> = {}) => ({ operation: "work_subscription_report", deviceServiceId: device, accountId: owner, routeEpoch: 3, provider: "codex", state: "connected", observedAt: 1790000000000, ...overrides });

test("subscription reports use the signed-in owner and accept native model names", async () => {
  const reply = { deviceServiceId: device, provider: "codex", state: "connected", observedAt: 1790000000000, recordedAt: 1790000000500 };
  const r = fake(reply);
  assert.deepEqual(await workOperation(r.rpc, owner, report(), custody), reply);
  assert.deepEqual(r.calls, [{ name: "device_service_work_subscription_report", args: { p_owner: owner, p_input: report() } }]);
  for (const extra of [{ accessToken: "x" }, { refreshToken: "x" }, { email: "p@example.test" }, { planName: "pro" }, { login: "x" }, { agent }, { deviceId: device }]) {
    await rejects(workOperation(fake(reply).rpc, owner, report(extra), custody), 400);
  }
  for (const provider of ["claude", "antigravity"]) {
    const input = report({ provider, models: [{ id: "test-model", displayName: "Test Model" }] });
    const answer = fake({ ...reply, provider });
    assert.deepEqual(await workOperation(answer.rpc, owner, input, custody), { ...reply, provider });
    assert.deepEqual(answer.calls[0]?.args, { p_owner: owner, p_input: input });
  }
  for (const bad of [{ provider: "unknown" }, { models: [{ id: "a@example.test", displayName: "Model" }] },
    { models: [{ id: "model", displayName: "a@example.test" }] },
    { models: [{ id: "model", displayName: "Model", token: "fixture" }] }, { state: "stale" }, { state: "yes" }, { routeEpoch: 0 }, { observedAt: -1 }, { accountId: other }]) {

    await rejects(workOperation(fake(reply).rpc, owner, report(bad), custody), 400);
  }
  await rejects(workOperation(fake({ ...reply, provider: "claude" }).rpc, owner, report(), custody), 503); // a reply about another plan
  await rejects(workOperation(fake({ ...reply, deviceServiceId: other }).rpc, owner, report(), custody), 503); // a reply about another Mac
  await rejects(workOperation(fake({ ...reply, token: "x" }).rpc, owner, report(), custody), 503); // a reply the contract does not describe
});

test("native catalog effort metadata requires an explicit v2 read", async () => {
  const model = { id: "sonnet", displayName: "Sonnet", efforts: ["low", "max"], defaultEffort: "max" };
  const input = { operation: "work_subscription_read", provider: "claude" };
  const state = { issuedAt: 1, consent: { ...offRecord, provider: "claude" },
    facts: [{ deviceServiceId: device, provider: "claude", status: "connected", models: [model] }] };
  const reader = route(state);
  assert.equal((await reader.post(input)).status, 503);
  assert.equal((await reader.post(input, goHeader)).status, 503);
  assert.deepEqual(await (await reader.post({ ...input, modelEfforts: true })).json(), state);
  assert.deepEqual(await (await reader.post({ ...input, modelEfforts: true }, goHeader)).json(), state);

  const writer = route({ deviceServiceId: device, provider: "claude", state: "connected",
    observedAt: 1790000000000, recordedAt: 1790000000500 });
  assert.equal((await writer.post(report({ provider: "claude", models: [model] }))).status, 200);
  assert.equal((await writer.post(report({ provider: "opencode-go", models: [
    { ...model, id: "opencode-go/sonnet" },
  ] }), goHeader)).status, 400);
});

test("account registry reads only the session owner and rejects surplus response fields", async () => {
  const operation = { operation: "account_connections_read" };
  const connection = { id: "claude", kind: "plan", provider: "claude", custody: "device", status: "connected",
    devices: [{ deviceServiceId: device, displayName: "Test Mac", status: "stale", observedAt: 1 }],
    models: [{ id: "test-model", displayName: "Test Model" }], reach: { chat: "relay", work: "native", agents: "all" } };
  const payload = { profile: "atum.account-connections/1", connections: [connection] };
  const r = route(payload);
  const response = await r.post(operation);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), payload);
  assert.deepEqual(r.calls, [{ name: "account_connections", args: { p_owner: owner } }]);
  assert.equal((await r.post({ ...operation, accountId: other })).status, 400);
  assert.equal(r.calls.length, 1);
  for (const extra of [{ email: "x@example.test" }, { token: "fixture" }]) {
    const malformed = route({ ...payload, connections: [{ ...connection, ...extra }] });
    assert.equal((await malformed.post(operation)).status, 503);
  }
});

test("owner Connections reads Work readiness through the existing device-services POST", async () => {
  const spec = new URL("../../../../spec/work-route/plan-readiness/", import.meta.url);
  const input = JSON.parse(readFileSync(new URL("request.json", spec), "utf8"));
  const payload = JSON.parse(readFileSync(new URL("response.json", spec), "utf8"));
  const r = route(payload);
  const response = await r.post(input);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), payload);
  for (const extra of [{ owner: other }, { accountId: other }, { p_owner: other }, { deviceServiceId: device }]) {
    assert.equal((await r.post({ ...input, ...extra })).status, 400);
  }
  assert.deepEqual(r.calls, [{ name: "device_service_work_plan_readiness_read", args: { p_owner: owner } }]);
  assert.equal((await route(() => {
    throw domainRpcError("device_service_work_plan_readiness_read", { code: "P0001", message: "matrix_denied" });
  }).post(input)).status, 403);
});

test("owner Work readiness fails closed on invalid fields and expiry", async () => {
  const input = { operation: "work_plan_readiness_read" };
  const payload = {
    profile: "atum.work-plan-readiness/1",
    checkedAt: 1795824000000,
    plans: {
      codex: { state: "ready", validUntil: 1795824600000 },
      claude: { state: "not_connected" },
      antigravity: { state: "grant_expired" },
    },
  };
  assert.equal((await route(payload).post(input)).status, 200);
  const { codex, claude, antigravity } = payload.plans;
  for (const broken of [
    null,
    { ...payload, profile: "atum.account-connections/1" },
    { ...payload, checkedAt: -1 },
    { ...payload, token: "secret" },
    { ...payload, plans: { codex, claude } },
    { ...payload, plans: { codex, claude, antigravity, opencode: claude } },
    { ...payload, plans: { codex, claude, antigravity: { ...antigravity, validUntil: codex.validUntil } } },
    { ...payload, plans: { codex, claude: { state: "connected" }, antigravity } },
    { ...payload, plans: { codex: { state: "ready" }, claude, antigravity } },
    { ...payload, plans: { codex: { ...codex, validUntil: payload.checkedAt }, claude, antigravity } },
    { ...payload, plans: { codex: { ...codex, validUntil: Number.MAX_SAFE_INTEGER + 1 }, claude, antigravity } },
    { ...payload, plans: { codex: { ...codex, sealedCredential: "secret" }, claude, antigravity } },
  ]) {
    const response = await route(broken).post(input);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "matrix_503" });
  }
});

test("consent: the owner's app sets and revokes it; the account is the session's, the scope is named per plan", async () => {

  const set = { operation: "work_consent_set", provider: "codex", agents: [agent], devices: [device], alsoWhenScheduled: false };
  const r = fake(consentRecord());
  assert.deepEqual(await workOperation(r.rpc, owner, set, custody), consentRecord());
  assert.deepEqual(r.calls, [{ name: "device_service_work_consent_set", args: { p_owner: owner, p_input: set } }]);
  for (const bad of [{ agents: [] }, { devices: [] }, { agents: [agent, agent] }, { agents: "*" }, { provider: "unknown" }, { alsoWhenScheduled: "yes" }, { accountId: owner },
    { agents: ["not-a-uuid"] }, { agents: Array.from({ length: 257 }, (_, index) => `47500000-0000-4000-8000-${String(index).padStart(12, "0")}`) }]) {
    await rejects(workOperation(fake(null).rpc, owner, { ...set, ...bad }, custody), 400);
  }
  await rejects(workOperation(fake(consentRecord({ state: "maybe" })).rpc, owner, set, custody), 503);
  await rejects(workOperation(fake(consentRecord({ token: "x" })).rpc, owner, set, custody), 503);
  const revoke = { operation: "work_consent_revoke", provider: "codex" };
  const v = fake(consentRecord({ state: "off", agents: [], devices: [], revision: 2, revokedAt: 1790000000900 }));
  assert.equal(((await workOperation(v.rpc, owner, revoke, custody)) as { state: string }).state, "off");
  assert.deepEqual(v.calls, [{ name: "device_service_work_consent_revoke", args: { p_owner: owner, p_input: revoke } }]);
  await rejects(workOperation(fake(null).rpc, owner, { ...revoke, agents: [agent] }, custody), 400);
  await rejects(workOperation(fake(null).rpc, owner, { ...revoke, provider: "unknown" }, custody), 400);
});

test("withdrawal: once the off record is committed, an enabled Shell asks SQL for the runs that exact revision withdrew and never changes the reply", async t => {
  const previous = process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
  t.after(() => {
    if (previous === undefined) delete process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
    else process.env.ATUM_COMPANY_BASE_MAC_ENABLED = previous;
  });
  t.mock.method(console, "info", () => undefined);
  t.mock.method(console, "warn", () => undefined);
  const fetched = t.mock.method(globalThis, "fetch", async () => { throw new Error("no Work request is expected"); });
  const planOff = consentRecord({ state: "off", agents: [], devices: [], revision: 2, revokedAt: 1790000000900 });
  const accountOff = { state: "off", alsoWhenScheduled: false, revision: 4, grantedAt: 1790000000000, revokedAt: 1790000005000, pausedPlans: [] };
  const planRevoke = { operation: "work_consent_revoke", provider: "codex" };
  const accountRevoke = { operation: "work_account_consent_revoke" };
  const selection = (targets: unknown) => (record: unknown) => (name: string) => name === "scoped_work_withdrawn_targets"
    ? typeof targets === "function" ? targets() : targets : record;
  const nothing = selection({ targets: [], unavailable: 0 });

  process.env.ATUM_COMPANY_BASE_MAC_ENABLED = "true";
  // The plan and the revision come from the validated server record, the owner from the session.
  const plan = fake(nothing(planOff));
  assert.deepEqual(await workOperation(plan.rpc, owner, planRevoke, custody), planOff);
  assert.deepEqual(plan.calls, [
    { name: "device_service_work_consent_revoke", args: { p_owner: owner, p_input: planRevoke } },
    { name: "scoped_work_withdrawn_targets", args: { p_owner: owner, p_plan: "codex", p_revision: 2 } },
  ]);
  const account = fake(nothing(accountOff));
  assert.deepEqual(await workOperation(account.rpc, owner, accountRevoke, custody), accountOff);
  assert.deepEqual(account.calls.at(-1), { name: "scoped_work_withdrawn_targets", args: { p_owner: owner, p_plan: null, p_revision: 4 } });
  assert.equal(account.calls.length, 2);

  // A failed, malformed or undeliverable selection leaves the committed reply exactly as it was.
  for (const targets of [
    () => { throw new Error("database down"); }, null, { targets: [{ threadId: "thread:x", runId: "run:x" }], unavailable: 0 },
    { targets: [], unavailable: 3 },
  ]) {
    assert.deepEqual(await workOperation(fake(selection(targets)(planOff)).rpc, owner, planRevoke, custody), planOff);
    assert.deepEqual(await workOperation(fake(selection(targets)(accountOff)).rpc, owner, accountRevoke, custody), accountOff);
  }

  // No off record, no selection: a refused or invalid revoke, a record still on, a grant or a resume.
  const stillOn = fake(nothing(consentRecord()));
  await workOperation(stillOn.rpc, owner, planRevoke, custody);
  const set = fake(nothing(consentRecord()));
  await workOperation(set.rpc, owner, { operation: "work_consent_set", provider: "codex", agents: [agent], devices: [device], alsoWhenScheduled: false }, custody);
  const resume = fake(nothing({ state: "on", alsoWhenScheduled: true, revision: 3, grantedAt: 1790000000000, pausedPlans: [] }));
  await workOperation(resume.rpc, owner, { operation: "work_account_consent_set", alsoWhenScheduled: true, resumePlan: "claude" }, custody);
  const invalid = fake(nothing({ ...accountOff, pausedPlans: ["claude"] }));
  await rejects(workOperation(invalid.rpc, owner, accountRevoke, custody), 503);
  for (const quiet of [stillOn, set, resume, invalid]) assert.equal(quiet.calls.length, 1);

  // Flag off: the revoke is the single call it always was.
  process.env.ATUM_COMPANY_BASE_MAC_ENABLED = "false";
  for (const [record, revoke] of [[planOff, planRevoke], [accountOff, accountRevoke]] as const) {
    const off = fake(nothing(record));
    assert.deepEqual(await workOperation(off.rpc, owner, revoke, custody), record);
    assert.equal(off.calls.length, 1);
  }
  assert.equal(fetched.mock.callCount(), 0);
});

test("subscription read: the record and the plan fact of each Mac, validated", async () => {
  const state = { issuedAt: 1790000000000, consent: offRecord, facts: [{ deviceServiceId: device, provider: "codex", status: "stale", observedAt: 1789000000000, displayName: "Studio Mac" }] };
  const r = fake(state);
  assert.deepEqual(await workOperation(r.rpc, owner, { operation: "work_subscription_read" }, custody), state);
  assert.deepEqual(r.calls, [{ name: "device_service_work_subscription_state", args: { p_owner: owner, p_input: { operation: "work_subscription_read" } } }]);
  await rejects(workOperation(fake(state).rpc, owner, { operation: "work_subscription_read", deviceServiceId: device }, custody), 400);
  await rejects(workOperation(fake({ ...state, facts: [{ ...state.facts[0], status: "expired" }] }).rpc, owner, { operation: "work_subscription_read" }, custody), 503);
  // the display name is a label of 1 to 64 characters, and nothing else about the Mac rides the read
  await rejects(workOperation(fake({ ...state, facts: [{ ...state.facts[0], displayName: "" }] }).rpc, owner, { operation: "work_subscription_read" }, custody), 503);
  await rejects(workOperation(fake({ ...state, facts: [{ ...state.facts[0], displayName: "x".repeat(65) }] }).rpc, owner, { operation: "work_subscription_read" }, custody), 503);
  await rejects(workOperation(fake({ ...state, facts: [{ ...state.facts[0], hostname: "m.local" }] }).rpc, owner, { operation: "work_subscription_read" }, custody), 503);
});

test("sync 1.2: a pull that says 1.2 gets the consent snapshot, one that does not gets the old page, and a stray consent key is a 503", async () => {
  const pull = { operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 0, routeEpoch: 3 };
  const page = { deviceServiceId: device, accountId: owner, issuedAt: 1790000000000, fromSeq: 0, headSeq: 0, entitled: [agent], changes: [], hasMore: false };
  const snapshot = { provider: "codex", state: "on", revision: 4, agents: [agent], alsoWhenScheduled: false, grantedAt: 1790000000000 };
  const withConsent = fake({ ...page, consent: snapshot });
  assert.deepEqual(await workOperation(withConsent.rpc, owner, { ...pull, contract: "1.2" }, custody), { ...page, consent: snapshot });
  assert.deepEqual(withConsent.calls, [{ name: "device_service_work_sync_pull_12", args: { p_owner: owner, p_input: { ...pull, contract: "1.2" } } }]);
  const plain = fake(page);
  assert.deepEqual(await workOperation(plain.rpc, owner, pull, custody), page);
  assert.equal(plain.calls[0]!.name, "device_service_work_sync_pull"); // the 0524 function, untouched
  await rejects(workOperation(fake({ ...page, consent: snapshot }).rpc, owner, pull, custody), 503); // a 1.1 reader is never sent a key it does not know
  await rejects(workOperation(fake(page).rpc, owner, { ...pull, contract: "1.2" }, custody), 503); // a 1.2 pull answered without the snapshot
  await rejects(workOperation(fake(page).rpc, owner, { ...pull, contract: "1.4" }, custody), 400);
  await rejects(workOperation(fake({ ...page, consent: { ...snapshot, note: "x" } }).rpc, owner, { ...pull, contract: "1.2" }, custody), 503);
  const ack = { operation: "work_sync_ack", deviceServiceId: device, accountId: owner, appliedSeq: 0, settledSeq: 0, routeEpoch: 3, appliedAt: 1790000000003 };
  const reply = { deviceServiceId: device, appliedSeq: 0, settledSeq: 0, headSeq: 0 };
  const a12 = fake(reply);
  assert.deepEqual(await workOperation(a12.rpc, owner, { ...ack, consentRevision: 4 }, custody), reply);
  assert.deepEqual(a12.calls, [{ name: "device_service_work_sync_ack_12", args: { p_owner: owner, p_input: { ...ack, consentRevision: 4 } } }]);
  const a11 = fake(reply);
  await workOperation(a11.rpc, owner, ack, custody);
  assert.equal(a11.calls[0]!.name, "device_service_work_sync_ack");
  await rejects(workOperation(fake(reply).rpc, owner, { ...ack, consentRevision: -1 }, custody), 400);
});

test("the consent body may exceed 8 KiB (256 assistants and 32 Macs); no other operation may, and the bound is exact", async () => {
  const ids = (count: number, tag: string) => Array.from({ length: count }, (_, index) => `${tag}0000000-0000-4000-8000-${String(index).padStart(12, "0")}`);
  const body = { operation: "work_consent_set", provider: "codex", agents: ids(256, "4"), devices: ids(32, "5"), alsoWhenScheduled: true };
  const size = new TextEncoder().encode(JSON.stringify(body)).byteLength;
  assert.ok(size > 8192 && size <= WORK_CONSENT_BODY_MAX_BYTES, `the widest consent measures ${size} bytes`);
  const ok = route(consentRecord({ agents: body.agents, devices: body.devices, alsoWhenScheduled: true }));
  assert.equal((await ok.post(body)).status, 200);
  assert.equal(ok.calls.length, 1);
  const over = route(null);
  assert.equal((await over.post({ ...body, pad: "x".repeat(WORK_CONSENT_BODY_MAX_BYTES) })).status, 400);
  assert.deepEqual(over.calls, []);
  const other = route(null); // an operation that has no extra bound stays at 8 KiB even when the body would fit the consent bound
  assert.equal((await other.post({ ...report(), pad: "x".repeat(9000) })).status, 400);
  assert.deepEqual(other.calls, []);
  assert.equal(workBodyLimit("work_consent_set"), WORK_CONSENT_BODY_MAX_BYTES);
  assert.equal(workBodyLimit("work_mac_settlements"), WORK_SETTLEMENTS_BODY_MAX_BYTES);
  for (const operation of ["work_sync_pull", "work_subscription_report", "work_consent_revoke", undefined, 5]) assert.equal(workBodyLimit(operation), 0);
});

test("the agent's subscriptions are its own consent view; a bad row is dropped and nothing sealed is read", async () => {
  const good = (overrides: Record<string, unknown> = {}) => ({ deviceServiceId: device, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 4, appliedRevision: 4, ...overrides });
  const sql = { owner, agent, subscriptions: [good(), good({ deviceServiceId: other, consented: false }), good({ provider: "claude" }), { ...good(), threadId: "t" }, { ...good(), grant: "g" }] };
  const r = fake(sql);
  assert.deepEqual((await workAgentSubscriptions(r.rpc)("credential")).subscriptions, [sql.subscriptions[0], sql.subscriptions[1], sql.subscriptions[2]]);
  assert.deepEqual(r.calls, [{ name: "agent_runtime_work_subscriptions", args: { p_credential: "credential" } }], "the read names nothing but the credential");
  await rejects(workAgentSubscriptions(fake({ owner, agent }).rpc)("credential"), 503);
  await rejects(workAgentSubscriptions(fake({ ...sql, extra: 1 }).rpc)("credential"), 503);
  await rejects(workAgentSubscriptions(fake({ owner, agent, subscriptions: Array.from({ length: 97 }, () => good()) }).rpc)("credential"), 503);
  assert.deepEqual((await workAgentSubscriptions(fake({ owner, agent, subscriptions: [] }).rpc)("credential")).subscriptions, []);
});

test("host subscriptions: the bound agent's consent view is released only to the same host and process", async () => {
  const h = host();
  const requestFor = (body: unknown, headers: Record<string, string> = {}) => new Request("https://shell.test/api/matrix/v1/cloud/host/work-subscriptions", { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret", "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
  const handle = hostWorkSubscriptions({ authenticateSupervisor: h.authenticate, subscriptions: async credential => {
    assert.equal(credential, runtime); return { subscriptions: [{ deviceServiceId: device }] }; } });
  const response = await handle(requestFor(envelope()));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
  assert.deepEqual(await response.json(), { subscriptions: [{ deviceServiceId: device }] });
  const revoking = hostWorkSubscriptions({ authenticateSupervisor: h.authenticate, subscriptions: async () => { h.state.revoked = true; return { subscriptions: [{ leak: 1 }] }; } });
  const refused = await revoking(requestFor(envelope()));
  assert.equal(refused.status, 403);
  assert.equal(JSON.stringify(await refused.json()).includes("leak"), false, "a process revoked during the read never receives it");
  for (const [body, headers] of [[envelope({ agentPrincipal: agent }), {}], [envelope({ deviceServiceId: device }), {}], [envelope({ agent: owner }), {}], [envelope({ generation: 2 }), {}],
    [envelope(), { origin: "https://evil.test" }], [envelope(), { cookie: "s=1" }], [envelope(), { "x-atum-runtime-credential": "" }]] as Array<[unknown, Record<string, string>]>) {
    const fresh = host(); let reads = 0;
    const guarded = hostWorkSubscriptions({ authenticateSupervisor: fresh.authenticate, subscriptions: async () => { reads++; return { subscriptions: [] }; } });
    assert.ok([400, 401, 403].includes((await guarded(requestFor(body, headers))).status), JSON.stringify(body));
    assert.equal(reads, 0);
  }
  assert.equal((domainRpcError("agent_runtime_work_subscriptions", { code: "P0001", message: "runtime_credential_denied" }) as unknown as { status: number }).status, 403);
  assert.equal((domainRpcError("agent_runtime_work_subscriptions", { code: "P0001", message: "runtime_stale" }) as unknown as { status: number }).status, 403);
});


test("1.3 selection: server owns revision and malformed result fails closed", async () => {
 const selection = {provider: "atum-work", plan: "codex", model: "gpt-6.2-sol"};
 const body = {operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection};
 const r = fake({...selection, revision: 1});
 assert.deepEqual(await workOperation(r.rpc, owner, body, custody), {...selection, revision: 1});
 assert.deepEqual(r.calls, [{name: "device_service_work_selection_set", args: {p_owner: owner,p_input: body}}]);
 await rejects(workOperation(fake(null).rpc, owner, body, custody),503);
 await rejects(workOperation(r.rpc, owner, {...body, selection: {...selection, revision: 999}}, custody),400);
});

test("owner selection reads the saved plan and write revision without a Mac or announcement", async () => {
  const body = { operation: "work_selection_read", agentPrincipal: agent };
  const snapshot = { revision: 2, selection: { provider: "atum-work", plan: "claude", model: "claude-opus-5-5" } };
  const r = route(snapshot);
  const response = await r.post(body);

  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), snapshot);
  assert.deepEqual(r.calls, [{ name: "device_service_work_selection_read", args: { p_owner: owner, p_agent: agent } }]);
  assert.equal((await r.post({ ...body, owner: agent })).status, 400);
  assert.equal(r.calls.length, 1);
  assert.equal((await route({ ...snapshot, revision: -1 }).post(body)).status, 503);
  assert.equal((domainRpcError("device_service_work_selection_set", {
    code: "PT409", message: "matrix_conflict", details: "selection_revision",
  }) as { status?: number }).status, 409);
});

test("owner eligibility serves the plan catalogue fixture through device-services", async () => {
  const spec = new URL("../../../../spec/work-route/plan-eligibility/", import.meta.url);
  const input = JSON.parse(readFileSync(new URL("request.json", spec), "utf8"));
  const catalogue = JSON.parse(readFileSync(new URL("response.json", spec), "utf8"));
  const r = route(catalogue);
  const response = await r.post(input);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), catalogue);
  assert.deepEqual(r.calls, [{
    name: "device_service_work_plan_eligibility_read",
    args: { p_owner: owner, p_agent: agent, p_plans: WORK_PLAN_PROVIDERS },
  }]);
  for (const body of [{ ...input, owner: other }, { ...input, p_plans: ["opencode"] }, { ...input, agentPrincipal: "missing" }]) {
    assert.equal((await r.post(body)).status, 400);
  }
  assert.equal(r.calls.length, 1);
  assert.equal((await route(() => { throw domainRpcError("device_service_work_plan_eligibility_read", {
    code: "P0001", message: "matrix_not_found",
  }); }).post(input)).status, 404);
});

test("owner eligibility fails closed on incomplete, inconsistent or non-display replies", async () => {
  const models = [{ id: "model-id", displayName: "Model Name" }];
  const plans = WORK_PLAN_PROVIDERS.map(plan => ({ plan, status: "selectable", models }));
  const broken = [
    { plans: plans.slice(1) },
    { plans: [plans[0], ...plans.slice(0, -1)] },
    { plans: [{ ...plans[0], status: "connect" }, ...plans.slice(1)] },
    { plans: [{ ...plans[0], models: [] }, ...plans.slice(1)] },
    { plans: [{ ...plans[0], models: [...models, ...models] }, ...plans.slice(1)] },
    { plans: [{ ...plans[0], connectUrl: "https://mac.test/mcp" }, ...plans.slice(1)] },
    { plans: [{ ...plans[0], models: [{ ...models[0], credential: "fixture" }] }, ...plans.slice(1)] },
    { plans, sealedCredential: "fixture" },
  ];
  for (const value of broken) {
    const response = await route(value).post({ operation: "work_plan_eligibility_read", agentPrincipal: agent });
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "matrix_503" });
  }
});

test("owner selection effort round-trips and only a supporting desktop sees the new read fields", async () => {
  const choice = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol" };
  const capability = { "x-atum-work-selection-effort": "1" };
  const read = { operation: "work_selection_read", agentPrincipal: agent };
  const write = { operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection: { ...choice, effort: "high" } };
  let saved: typeof write.selection | null = null;
  const r = route((name: string, args: { p_input: typeof write }) => {
    if (name === "device_service_work_selection_set") {
      saved = args.p_input.selection;
      return { ...saved, revision: 1 };
    }
    assert.equal(name, "device_service_work_selection_read");
    return { selection: saved, revision: saved ? 1 : 0 };
  });
  const efforts = ["low", "medium", "high"];
  assert.deepEqual(await (await r.post(read, capability)).json(), { selection: null, revision: 0, efforts });
  assert.deepEqual(await (await r.post(write, capability)).json(), { ...write.selection, revision: 1 });
  assert.deepEqual(await (await r.post(read, capability)).json(), { selection: write.selection, revision: 1, efforts });
  const legacyHeaders: Record<string, string>[] = [{}, { "x-atum-desktop-version": "0.20.55" }, { "x-atum-work-selection-effort": "0" }];
  for (const headers of legacyHeaders) {
    assert.deepEqual(await (await r.post(read, headers)).json(), { selection: choice, revision: 1 });
  }
  assert.equal((await r.post({ ...write, selection: { ...choice, effort: "max" } }, capability)).status, 400);
});

test("native efforts round-trip only for a v2 client and legacy reads keep the choice", async () => {
  const selection = { provider: "atum-work", plan: "claude", model: "claude-sonnet-5-5", effort: "xhigh" };
  const read = { operation: "work_selection_read", agentPrincipal: agent };
  const write = { operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection };
  const capability = { "x-atum-work-selection-effort": "2" };
  const r = route((name: string) => name === "device_service_work_selection_set"
    ? { ...selection, revision: 1 } : { selection, revision: 1 });

  assert.equal((await r.post(write, goHeader)).status, 400);
  assert.deepEqual(await (await r.post(write, capability)).json(), { ...selection, revision: 1 });
  assert.deepEqual(await (await r.post(write, { ...goHeader, ...capability })).json(), { ...selection, revision: 1 });
  const reported = await (await r.post(read, capability)).json();
  assert.equal(reported.selection.effort, "xhigh");
  assert.ok(reported.efforts.includes("max"));
  const legacy = await (await r.post(read, { "x-atum-work-selection-effort": "1" })).json();
  assert.equal(legacy.selection.model, selection.model);
  assert.equal(legacy.selection.effort, undefined);
  assert.deepEqual(legacy.efforts, ["low", "medium", "high"]);
});

test("pinned Work writes verify the exact Mac and distinguish Max from default", async () => {
  const headers = { "x-atum-work-selection-effort": "2", "x-atum-work-selection-device": "1" };
  const selection = { provider: "atum-work", plan: "claude", model: "sonnet", deviceServiceId: device };
  const write = (choice: object) => ({
    operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection: { ...selection, ...choice },
  });
  const current = route((_name: string, args: { p_input: { selection: object } }) => ({
    ...args.p_input.selection, revision: 1,
  }));

  const explicit = await current.post(write({ effort: "max" }), headers);
  assert.equal(explicit.status, 200);
  assert.equal((await explicit.json()).effort, "max");

  const defaulted = await current.post(write({}), headers);
  assert.equal(defaulted.status, 200);
  assert.deepEqual(await defaulted.json(), { ...selection, revision: 1 });

  const wrongMac = route(() => ({ ...selection, deviceServiceId: agent, revision: 1 }));
  assert.equal((await wrongMac.post(write({}), headers)).status, 503);

  const wrongEffort = route(() => ({ ...selection, effort: "medium", revision: 1 }));
  assert.equal((await wrongEffort.post(write({ effort: "max" }), headers)).status, 503);
});

test("Mac choice: the device header gates the field on every read and write, and an older write never clears it", async () => {
  const choice = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol" };
  const named = { ...choice, deviceServiceId: device };
  const capability = { "x-atum-work-selection-device": "1" };
  const read = { operation: "work_selection_read", agentPrincipal: agent };
  const write = (selection: Record<string, unknown>) => ({ operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection });
  let stored: Record<string, unknown> | null = null;
  const r = route((name: string, args: { p_input: { selection: Record<string, unknown> } }) => {
    if (name === "device_service_work_selection_set") {
      // The SQL contract: field absent keeps the stored Mac, null clears it, a UUID names it.
      const next = { ...args.p_input.selection };
      if (!Object.hasOwn(next, "deviceServiceId") && stored?.deviceServiceId) next.deviceServiceId = stored.deviceServiceId;
      if (next.deviceServiceId === null) delete next.deviceServiceId;
      stored = next;
      return { ...next, revision: 1 };
    }
    return { selection: stored, revision: stored ? 1 : 0 };
  });
  // A client that said it knows the field writes and reads it.
  assert.deepEqual(await (await r.post(write(named), capability)).json(), { ...named, revision: 1 });
  assert.deepEqual(r.calls[0]!.args.p_input, { operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, selection: named });
  assert.deepEqual(await (await r.post(read, capability)).json(), { selection: named, revision: 1 });
  // An older client never sees it, and its write (field absent) keeps the stored Mac: the field is still stored afterwards.
  assert.deepEqual(await (await r.post(read)).json(), { selection: choice, revision: 1 });
  assert.deepEqual(await (await r.post(write(choice))).json(), { ...choice, revision: 1 });
  assert.deepEqual(stored, named, "an older write does not clear the Mac");
  const before = r.calls.length;
  assert.equal((await r.post(write(named))).status, 400, "no header: the field is refused before SQL");
  assert.equal((await r.post(write({ ...choice, deviceServiceId: null }))).status, 400);
  assert.equal(r.calls.length, before);
  // Automatic is the explicit null.
  assert.deepEqual(await (await r.post(write({ ...choice, deviceServiceId: null }), capability)).json(), { ...choice, revision: 1 });
  assert.deepEqual(stored, choice);
  assert.deepEqual(await (await r.post(read, capability)).json(), { selection: choice, revision: 1 });
  // The header must be exactly "1"; the value is a UUID, never anything else, and no other key rides along.
  assert.deepEqual(await (await r.post(read, { "x-atum-work-selection-device": "0" })).json(), { selection: choice, revision: 1 });
  for (const bad of [{ ...choice, deviceServiceId: "not-a-uuid" }, { ...choice, deviceServiceId: "" }, { ...choice, deviceServiceId: 3 }, { ...choice, deviceName: "Mac mini" }]) {
    assert.equal((await r.post(write(bad), capability)).status, 400, JSON.stringify(bad));
  }
  assert.equal((domainRpcError("device_service_work_selection_set", { code: "P0001", message: "matrix_invalid", details: "invalid_field" }) as unknown as { status: number }).status, 400,
    "a Mac the owner may not name is a 400, never a 5xx");
  // A reply that is not the contract's selection is the platform's fault.
  await rejects(workOperation(fake({ ...choice, revision: 1, deviceServiceId: "nope" }).rpc, owner, write(named), custody, false, true), 503);
});

test("Mac choice: 1.3 sync strips the field for a Mac that did not negotiate it", async () => {
  const body = { operation: "work_sync_pull", deviceServiceId: device, accountId: owner, appliedSeq: 0, routeEpoch: 3, contract: "1.3" };
  const page = { deviceServiceId: device, accountId: owner, issuedAt: 1, fromSeq: 0, headSeq: 0, entitled: [agent], changes: [], hasMore: false,
    consent: { provider: "codex", state: "off", revision: 0, agents: [], alsoWhenScheduled: false },
    selections: [{ agentPrincipal: agent, selection: { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 2, effort: "low", deviceServiceId: device } }] };
  const sync = route(page);
  assert.deepEqual(await (await sync.post(body, { "x-atum-work-selection-effort": "1", "x-atum-work-selection-device": "1" })).json(), page);
  const noDevice = { ...page, selections: [{ agentPrincipal: agent, selection: { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 2, effort: "low" } }] };
  assert.deepEqual(await (await sync.post(body, { "x-atum-work-selection-effort": "1" })).json(), noDevice);
  assert.deepEqual(await (await sync.post(body)).json(), { ...page, selections: [{ agentPrincipal: agent, selection: { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 2 } }] });
});

test("Mac choice: ranked machines per plan reach only a client that asked, via single merged RPC", async () => {
  const models = [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }];
  const plans = WORK_PLAN_PROVIDERS.map(plan => ({ plan, status: plan === "codex" ? "selectable" : "connect", models: plan === "codex" ? models : [] }));
  const second = "47500000-0000-4000-8000-000000000009";
  const merged = WORK_PLAN_PROVIDERS.map((plan, index) => ({ ...plans[index]!, machines: plan === "codex" ? [second, device] : [] }));
  const read = { operation: "work_plan_eligibility_read", agentPrincipal: agent };
  const r = route((name: string) => name === "device_service_work_plan_eligibility_with_machines_read" ? { plans: merged } : { plans });
  assert.deepEqual(await (await r.post(read)).json(), { plans }, "an older client sees the earlier shape");
  assert.deepEqual(r.calls.map(call => call.name), ["device_service_work_plan_eligibility_read"]);
  const reply = await (await r.post(read, { "x-atum-work-selection-device": "1" })).json() as { plans: Array<{ plan: string; machines: string[] }> };
  assert.deepEqual(reply.plans.map(row => [row.plan, row.machines]), WORK_PLAN_PROVIDERS.map(plan => [plan, plan === "codex" ? [second, device] : []]));
  assert.deepEqual(r.calls.slice(1).map(call => call.name), ["device_service_work_plan_eligibility_with_machines_read"]);
  assert.deepEqual(r.calls[1]!.args, { p_owner: owner, p_agent: agent, p_plans: WORK_PLAN_PROVIDERS });
  const asks = { "x-atum-work-selection-device": "1" };
  for (const broken of [
    { plans: merged.slice(1) }, { plans: [...merged].reverse() },
    { plans: [{ ...merged[0]!, machines: [device, device] }, ...merged.slice(1)] },
    { plans: [{ ...merged[0]!, name: "MacBook" }, ...merged.slice(1)] },
    { plans: [{ ...merged[0]!, machines: Array.from({ length: 17 }, (_, i) => `47500000-0000-4000-8000-${String(100 + i).padStart(12, "0")}`) }, ...merged.slice(1)] },
  ]) {
    const response = await route(broken).post(read, asks);
    assert.equal(response.status, 503);
  }
});

test("Mac choice: the keep-awake fact is the owner's own Mac's, a boolean and nothing else", async () => {
  const body = { operation: "work_power_report", deviceServiceId: device, keepAwake: true };
  const r = fake({ deviceServiceId: device });
  assert.deepEqual(await workOperation(r.rpc, owner, body, custody), { deviceServiceId: device });
  assert.deepEqual(r.calls, [{ name: "device_service_power_report", args: { p_owner: owner, p_device_service: device, p_keep_awake: true } }]);
  for (const bad of [{ ...body, keepAwake: "yes" }, { ...body, keepAwake: undefined }, { ...body, accountId: other }, { ...body, deviceServiceId: "x" }, { ...body, uptime: 5 }]) {
    await rejects(workOperation(fake(null).rpc, owner, bad, custody), 400);
  }
  await rejects(workOperation(fake({ deviceServiceId: other }).rpc, owner, body, custody), 503);
});

test("1.3 sync validates the page and carries effort for supporting readers", async () => {
 const body = {operation:"work_sync_pull",deviceServiceId:device,accountId:owner,appliedSeq:0,routeEpoch:3,contract:"1.3"};
 const page = {deviceServiceId:device,accountId:owner,issuedAt:1,fromSeq:0,headSeq:0,entitled:[],changes:[],hasMore:false,
  consent:{provider:"codex",state:"off",revision:0,agents:[],alsoWhenScheduled:false}, selections:[]};
 const r = fake(page);
 assert.deepEqual(await workOperation(r.rpc,owner,body,custody),page);
 assert.equal(r.calls[0]!.name,"device_service_work_sync_pull_13");
 await rejects(workOperation(fake({...page,selections:null}).rpc,owner,body,custody),503);
 const selection = { provider: "atum-work", plan: "claude", model: "claude-opus-5-5", revision: 2 };
 const withEffort = { ...page, entitled: [agent], selections: [{ agentPrincipal: agent, selection: { ...selection, effort: "medium" } }] };
 const sync = route(withEffort);
 assert.deepEqual(await (await sync.post(body, { "x-atum-work-selection-effort": "1" })).json(), withEffort);
 assert.deepEqual(await (await sync.post(body)).json(), { ...withEffort, selections: [{ agentPrincipal: agent, selection }] });

 const extended = { ...withEffort, selections: [{ agentPrincipal: agent, selection: { ...selection, effort: "max" } }] };
 const extendedSync = route(extended);
 assert.deepEqual(await (await extendedSync.post(body, {
   ...goHeader, "x-atum-work-selection-effort": "1",
 })).json(), { ...extended, selections: [{ agentPrincipal: agent, selection }] });
 assert.deepEqual(await (await extendedSync.post(body, {
   ...goHeader, "x-atum-work-selection-effort": "2",
 })).json(), extended);
});

test("host relay selection: the bound agent's consent view is released only to the same host and process", async () => {
  const h = host();
  const requestFor = (body: unknown, headers: Record<string, string> = {}) => new Request("https://shell.test/api/matrix/v1/cloud/host/work-selection", { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret", "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
  const handle = hostWorkSelection({ authenticateSupervisor: h.authenticate, selection: async credential => {
    assert.equal(credential, runtime); return { selection: [{ deviceServiceId: device }] }; } });
  const response = await handle(requestFor(envelope()));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
  assert.deepEqual(await response.json(), { selection: [{ deviceServiceId: device }] });
  const revoking = hostWorkSelection({ authenticateSupervisor: h.authenticate, selection: async () => { h.state.revoked = true; return { selection: [{ leak: 1 }] }; } });
  const refused = await revoking(requestFor(envelope()));
  assert.equal(refused.status, 403);
  assert.equal(JSON.stringify(await refused.json()).includes("leak"), false, "a process revoked during the read never receives it");
  for (const [body, headers] of [[envelope({ agentPrincipal: agent }), {}], [envelope({ deviceServiceId: device }), {}], [envelope({ agent: owner }), {}], [envelope({ generation: 2 }), {}],
    [envelope(), { origin: "https://evil.test" }], [envelope(), { cookie: "s=1" }], [envelope(), { "x-atum-runtime-credential": "" }]] as Array<[unknown, Record<string, string>]>) {
    const fresh = host(); let reads = 0;
    const guarded = hostWorkSelection({ authenticateSupervisor: fresh.authenticate, selection: async () => { reads++; return { selection: [] }; } });
    assert.ok([400, 401, 403].includes((await guarded(requestFor(body, headers))).status), JSON.stringify(body));
    assert.equal(reads, 0);
  }
  assert.equal((domainRpcError("agent_runtime_work_selection", { code: "P0001", message: "runtime_credential_denied" }) as unknown as { status: number }).status, 403);
  assert.equal((domainRpcError("agent_runtime_work_selection", { code: "P0001", message: "runtime_stale" }) as unknown as { status: number }).status, 403);
});

test("agent relay selection validates the complete response and retains the selected effort", async () => {
 const selection={provider:"atum-work",plan:"codex",model:"gpt-6.2-sol",revision:1,effort:"high"};
 const r=fake({selection});
 assert.deepEqual(await workAgentSelection(r.rpc)("credential"),{selection});
 assert.deepEqual(r.calls,[{name:"agent_runtime_work_selection",args:{p_credential:"credential"}}]);
 const storedExtended = { ...selection, effort: "max" };
 assert.deepEqual(await workAgentSelection(fake({ selection: storedExtended }).rpc)("credential"), { selection: storedExtended });
 await rejects(workAgentSelection(fake({selection:{...selection,revision:0}}).rpc)("credential"),503);
 await rejects(workAgentSelection(fake({}).rpc)("credential"),503);
 assert.deepEqual(await workAgentSelection(fake({selection:null}).rpc)("credential"),{selection:null});
});

test("account-level Work consent operations: read, set (with resumePlan), revoke, and consent-gated selection errors", async () => {
  const off = { state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [] };
  const on = { state: "on", alsoWhenScheduled: true, revision: 2, grantedAt: 1790000000000, pausedPlans: ["claude"] };
  const resumed = { state: "on", alsoWhenScheduled: true, revision: 3, grantedAt: 1790000000000, pausedPlans: [] };
  const revoked = { state: "off", alsoWhenScheduled: false, revision: 4, grantedAt: 1790000000000, revokedAt: 1790000005000, pausedPlans: [] };

  const rRead = fake(off);
  assert.deepEqual(await workOperation(rRead.rpc, owner, { operation: "work_account_consent_read" }, custody), off);
  assert.deepEqual(rRead.calls, [{ name: "device_service_work_account_consent_read", args: { p_owner: owner, p_input: { operation: "work_account_consent_read" } } }]);
  await rejects(workOperation(fake(off).rpc, owner, { operation: "work_account_consent_read", owner: other }, custody), 400);
  await rejects(workOperation(fake({ ...off, alsoWhenScheduled: true }).rpc, owner, { operation: "work_account_consent_read" }, custody), 503);

  const rSet = fake(on);
  assert.deepEqual(await workOperation(rSet.rpc, owner, { operation: "work_account_consent_set", alsoWhenScheduled: true }, custody), on);
  assert.deepEqual(rSet.calls, [{ name: "device_service_work_account_consent_set", args: { p_owner: owner, p_input: { operation: "work_account_consent_set", alsoWhenScheduled: true } } }]);

  const rResume = fake(resumed);
  assert.deepEqual(await workOperation(rResume.rpc, owner, { operation: "work_account_consent_set", alsoWhenScheduled: true, resumePlan: "claude" }, custody), resumed);
  assert.deepEqual(rResume.calls, [{ name: "device_service_work_account_consent_set", args: { p_owner: owner, p_input: { operation: "work_account_consent_set", alsoWhenScheduled: true, resumePlan: "claude" } } }]);

  for (const bad of [
    { operation: "work_account_consent_set" },
    { operation: "work_account_consent_set", alsoWhenScheduled: "yes" },
    { operation: "work_account_consent_set", alsoWhenScheduled: true, resumePlan: "unknown" },
    { operation: "work_account_consent_set", alsoWhenScheduled: true, revision: 99 },
    { operation: "work_account_consent_set", alsoWhenScheduled: true, owner: other },
  ]) {
    await rejects(workOperation(fake(on).rpc, owner, bad, custody), 400);
  }
  await rejects(workOperation(fake({ state: "on", alsoWhenScheduled: true, revision: 0, grantedAt: 1790000000000, pausedPlans: [] }).rpc,
    owner, { operation: "work_account_consent_set", alsoWhenScheduled: true }, custody), 503);

  const rRevoke = fake(revoked);
  assert.deepEqual(await workOperation(rRevoke.rpc, owner, { operation: "work_account_consent_revoke" }, custody), revoked);
  assert.deepEqual(rRevoke.calls, [{ name: "device_service_work_account_consent_revoke", args: { p_owner: owner, p_input: { operation: "work_account_consent_revoke" } } }]);
  await rejects(workOperation(fake(revoked).rpc, owner, { operation: "work_account_consent_revoke", provider: "codex" }, custody), 400);
  await rejects(workOperation(fake({ ...revoked, pausedPlans: ["claude"] }).rpc, owner, { operation: "work_account_consent_revoke" }, custody), 503);

  // Opt-in requireConsent forwards cleanly on work_selection_set and maps work_consent_required to HTTP 403.
  const selection = { provider: "atum-work", plan: "claude", model: "claude-opus-5-5" };
  const rSel = fake({ ...selection, revision: 1 });
  const write = { operation: "work_selection_set", agentPrincipal: agent, expectedRevision: 0, requireConsent: true, selection };
  assert.deepEqual(await workOperation(rSel.rpc, owner, write, custody), { ...selection, revision: 1 });
  assert.deepEqual(rSel.calls, [{ name: "device_service_work_selection_set", args: { p_owner: owner, p_input: write } }]);
  await rejects(workOperation(fake(null).rpc, owner, { ...write, requireConsent: false }, custody), 400);

  const consentErr = domainRpcError("device_service_work_selection_set", {
    code: "P0001", message: "matrix_denied", details: "work_consent_required",
  }) as unknown as { status: number; reason?: string };
  assert.equal(consentErr.status, 403);
  assert.equal(consentErr.reason, "work_consent_required");
});

test("0616 conditional onboarding account consent: opt-in includeHistory, onlyIfUntouched, and HTTP 409 conflict mapping", async () => {
  const off = { state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [] };
  const offUntouched = { ...off, hasHistory: false };
  const offLegacyRevoked = { ...off, hasHistory: true };
  const onFirst = { state: "on", alsoWhenScheduled: true, revision: 1, grantedAt: 1790000000000, pausedPlans: [] };
  const onWithHistory = { ...onFirst, hasHistory: true };

  // Backward-compatible read rejects any leaked hasHistory key (protects strict older Desktop/iOS parsers).
  await rejects(workOperation(fake(offUntouched).rpc, owner, { operation: "work_account_consent_read" }, custody), 503);
  const rReadFalse = fake(off);
  assert.deepEqual(await workOperation(rReadFalse.rpc, owner, { operation: "work_account_consent_read", includeHistory: false }, custody), off);
  assert.deepEqual(rReadFalse.calls, [{
    name: "device_service_work_account_consent_read",
    args: { p_owner: owner, p_input: { operation: "work_account_consent_read", includeHistory: false } },
  }]);
  await rejects(workOperation(fake(offUntouched).rpc, owner, { operation: "work_account_consent_read", includeHistory: false }, custody), 503);
  await rejects(workOperation(fake(off).rpc, owner, { operation: "work_account_consent_read", includeHistory: "true" }, custody), 400);

  // Opt-in includeHistory: true parses hasHistory for untouched, legacy-revoked (rev 0), and active states,
  // and fails closed (503) if SQL omits hasHistory or returns an impossible untouched+active state.
  const rHistUntouched = fake(offUntouched);
  assert.deepEqual(await workOperation(rHistUntouched.rpc, owner, { operation: "work_account_consent_read", includeHistory: true }, custody), offUntouched);
  assert.deepEqual(rHistUntouched.calls, [{
    name: "device_service_work_account_consent_read",
    args: { p_owner: owner, p_input: { operation: "work_account_consent_read", includeHistory: true } },
  }]);
  assert.deepEqual(await workOperation(fake(offLegacyRevoked).rpc, owner, { operation: "work_account_consent_read", includeHistory: true }, custody), offLegacyRevoked);
  assert.deepEqual(await workOperation(fake(onWithHistory).rpc, owner, { operation: "work_account_consent_read", includeHistory: true }, custody), onWithHistory);
  await rejects(workOperation(fake(off).rpc, owner, { operation: "work_account_consent_read", includeHistory: true }, custody), 503);
  await rejects(workOperation(fake({ ...onFirst, hasHistory: false }).rpc, owner, { operation: "work_account_consent_read", includeHistory: true }, custody), 503);

  // onlyIfUntouched forwarding and strict validation.
  const rCond = fake(onFirst);
  assert.deepEqual(await workOperation(rCond.rpc, owner, {
    operation: "work_account_consent_set", alsoWhenScheduled: true, onlyIfUntouched: true,
  }, custody), onFirst);
  assert.deepEqual(rCond.calls, [{
    name: "device_service_work_account_consent_set",
    args: { p_owner: owner, p_input: { operation: "work_account_consent_set", alsoWhenScheduled: true, onlyIfUntouched: true } },
  }]);
  const rSettingsResume = fake(onFirst);
  assert.deepEqual(await workOperation(rSettingsResume.rpc, owner, {
    operation: "work_account_consent_set", alsoWhenScheduled: true, resumePlan: "claude", onlyIfUntouched: false,
  }, custody), onFirst);
  for (const bad of [
    { operation: "work_account_consent_set", alsoWhenScheduled: true, onlyIfUntouched: "yes" },
    { operation: "work_account_consent_set", alsoWhenScheduled: true, onlyIfUntouched: true, resumePlan: "claude" },
  ]) {
    await rejects(workOperation(fake(onFirst).rpc, owner, bad, custody), 400);
  }

  // SQL exception work_account_consent_already_configured maps cleanly to HTTP 409 Conflict (never 500 or empty).
  for (const shape of [
    { code: "PT409", message: "work_account_consent_already_configured" },
    { code: "P0001", message: "work_account_consent_already_configured" },
    { code: "PT409", message: "matrix_conflict", details: "work_account_consent_already_configured" },
  ]) {
    const err = domainRpcError("device_service_work_account_consent_set", shape) as unknown as { status: number; reason?: string };
    assert.equal(err.status, 409);
    assert.equal(err.reason, "work_account_consent_already_configured");
  }

  // End-to-end HTTP route check through matrixDeviceServices -> workOperation -> cloudFailure.
  const route = matrixDeviceServices(
    async (name) => {
      throw domainRpcError(name, { code: "PT409", message: "work_account_consent_already_configured" });
    },
    { open: () => true, mas: () => ({}) as MasAuthority },
  );
  const conflictResponse = await route(
    identity,
    new Request("https://api.test/api/matrix/v1/device-services", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ operation: "work_account_consent_set", alsoWhenScheduled: true, onlyIfUntouched: true }),
    }),
    "device-services",
  );
  assert.equal(conflictResponse.status, 409);
  assert.deepEqual(await conflictResponse.json(), {
    error: "matrix_409",
    details: { reason: "work_account_consent_already_configured" },
  });

  // Unexpected RPC errors fail closed as 503, never 500 or error-as-empty.
  const brokenRoute = matrixDeviceServices(
    async () => { throw new Error("unexpected internal failure"); },
    { open: () => true, mas: () => ({}) as MasAuthority },
  );
  const failClosedResponse = await brokenRoute(
    identity,
    new Request("https://api.test/api/matrix/v1/device-services", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ operation: "work_account_consent_read", includeHistory: true }),
    }),
    "device-services",
  );
  assert.equal(failClosedResponse.status, 503);
  assert.deepEqual(await failClosedResponse.json(), { error: "matrix_503" });
});

test("work_heartbeat and work_account_snapshot enforce enrollment binding, server-owned liveness, and zero Google/secret leakage", async () => {
  const hbReply = {
    deviceServiceId: device,
    routeEpoch: 2,
    tunnelState: "online" as const,
    liveness: "online" as const,
    livenessSource: "heartbeat" as const,
    lastHeartbeatAt: 1_796_500_000_000,
    recordedAt: 1_796_500_000_000,
    avgRttMs: 28,
  };
  const rHb = fake(hbReply);
  const hbReq = { operation: "work_heartbeat", deviceServiceId: device, accountId: owner, routeEpoch: 2, tunnelState: "online", avgRttMs: 28 };
  assert.deepEqual(await workOperation(rHb.rpc, owner, hbReq, custody), hbReply);
  assert.deepEqual(rHb.calls, [{ name: "device_service_work_heartbeat", args: { p_owner: owner, p_input: hbReq } }]);

  for (const bad of [
    { operation: "work_heartbeat", deviceServiceId: device, tunnelState: "online" },
    { ...hbReq, accountId: other },
    { ...hbReq, routeEpoch: 0 },
    { ...hbReq, lastHeartbeatAt: 1_796_500_000_000 },
    { ...hbReq, recordedAt: 1_796_500_000_000 },
    { ...hbReq, owner },
    { ...hbReq, tunnelState: "awake" },
    { ...hbReq, avgRttMs: -1 },
    { ...hbReq, avgRttMs: 600_001 },
  ]) {
    await rejects(workOperation(fake(hbReply).rpc, owner, bad, custody), 400);
  }
  await rejects(workOperation(fake({ ...hbReply, deviceServiceId: other }).rpc, owner, hbReq, custody), 503);
  await rejects(workOperation(fake({ ...hbReply, routeEpoch: 1 }).rpc, owner, hbReq, custody), 503);

  const snapshot = {
    profile: "atum.work-account-snapshot/1" as const,
    issuedAt: 1_796_500_000_000,
    snapshotRevision: 1_796_500_000_005,
    accountConsent: { state: "on" as const, alsoWhenScheduled: true, revision: 2, grantedAt: 1_796_499_000_000, pausedPlans: [] },
    plans: {
      codex: {
        consent: { provider: "codex" as const, state: "on" as const, agents: "all" as const, devices: [device], alsoWhenScheduled: true, revision: 2, grantedAt: 1_796_499_000_000 },
        facts: [{
          deviceServiceId: device,
          provider: "codex" as const,
          status: "connected" as const,
          observedAt: 1_796_499_990_000,
          displayName: "Mac Studio",
          models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", efforts: ["low", "high", "xhigh"], defaultEffort: "high" }],
          liveness: "online" as const,
          livenessSource: "heartbeat" as const,
          lastHeartbeatAt: 1_796_499_995_000,
          avgRttMs: 28,
        }],
        rankedMachines: [device],
      },
      claude: {
        consent: { provider: "claude" as const, state: "off" as const, agents: [], devices: [], alsoWhenScheduled: false, revision: 2 },
        facts: [],
        rankedMachines: [],
      },
      antigravity: {
        consent: { provider: "antigravity" as const, state: "off" as const, agents: [], devices: [], alsoWhenScheduled: false, revision: 2 },
        facts: [],
        rankedMachines: [],
      },
      "opencode-go": {
        consent: { provider: "opencode-go" as const, state: "off" as const, agents: [], devices: [], alsoWhenScheduled: false, revision: 2 },
        facts: [],
        rankedMachines: [],
      },
    },
    accountConnections: { profile: "atum.account-connections/1" as const, connections: [] },
    subscriptions: {
      chatGptRelay: { profile: "atum.chatgpt-relay/1" as const, revision: 0, state: "disabled" as const, models: [] },
      openCodeGo: {
        profile: "atum.provider-connections/1" as const,
        revision: 0,
        connections: [{ provider: "opencode_go" as const, state: "disconnected" as const, revision: 0, models: [], modelPolicy: "none" as const }],
      },
    },
  };
  const rSnap = fake(snapshot);
  assert.deepEqual(await workOperation(rSnap.rpc, owner, { operation: "work_account_snapshot" }, custody), snapshot);
  assert.deepEqual(rSnap.calls, [{ name: "device_service_work_account_snapshot", args: { p_owner: owner } }]);
  await rejects(workOperation(fake(snapshot).rpc, owner, { operation: "work_account_snapshot", owner }, custody), 400);
  await rejects(workOperation(fake({ ...snapshot, accessToken: "ya29.leak" }).rpc, owner, { operation: "work_account_snapshot" }, custody), 503);
  await rejects(workOperation(fake({
    ...snapshot,
    accountConnections: {
      profile: "atum.account-connections/1",
      connections: [{ id: "google", kind: "integration", provider: "google", custody: "cloud", status: "connected", reach: { chat: "none", work: "none", agents: "all" } }],
    },
  }).rpc, owner, { operation: "work_account_snapshot" }, custody), 503);
});

test("host work-bundle: single admission/reauth, canonical unchanged elision, section isolation, expiry safety, and fail-closed auth", async () => {
  const h = host();
  let authCalls = 0;
  const countingAuthenticate: typeof h.authenticate = async req => {
    authCalls++;
    return h.authenticate(req);
  };
  const requestFor = (body: unknown, headers: Record<string, string> = {}, url = "https://shell.test/api/matrix/v1/cloud/host/work-bundle", method = "POST") =>
    new Request(url, {
      method,
      headers: {
        [bridgeHeader]: bridgeVersion,
        authorization: "Bearer synthetic-host-secret",
        "x-atum-computer": computer,
        "x-atum-incarnation": incarnation,
        "x-atum-runtime-credential": runtime,
        "content-type": "application/json",
        ...headers,
      },
      ...(method === "POST" ? { body: JSON.stringify(body) } : {}),
    });

  let now = 1_800_000_000_000;
  let selectionValue: unknown = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 1, effort: "high" };
  let subscriptionsValue: unknown[] = [
    { deviceServiceId: device, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 2, appliedRevision: 2 },
  ];
  let serversValue: Array<{ deviceServiceId: string; url: string; credential: string; expiresAt: number }> = [];
  let subscriptionReads = 0;

  const bundle = hostWorkBundle({
    authenticateSupervisor: countingAuthenticate,
    selection: async credential => {
      assert.equal(credential, runtime);
      return { selection: selectionValue };
    },
    subscriptions: async credential => {
      subscriptionReads++;
      assert.equal(credential, runtime);
      return { subscriptions: subscriptionsValue };
    },
    servers: async (credential, resolvedOwner) => {
      assert.equal(credential, runtime);
      assert.equal(resolvedOwner, owner);
      return { servers: serversValue };
    },
    now: () => now,
  });

  // 1. Happy path returns all 3 sections with exact security headers and single admission + single re-auth.
  const first = await bundle(requestFor(envelope()));
  assert.equal(first.status, 200);
  assert.equal(first.headers.get("cache-control"), "no-store");
  assert.equal(first.headers.get("x-content-type-options"), "nosniff");
  assert.equal(first.headers.get("referrer-policy"), "no-referrer");
  assert.equal(first.headers.get(bridgeHeader), bridgeVersion);
  assert.equal(authCalls, 2, "one admission auth + one post-I/O reauth");
  const firstBody = await first.json() as HostWorkBundleResponse;
  assert.equal(firstBody.schemaVersion, 1);
  assert.equal(firstBody.unchanged, false);
  assert.match(firstBody.revision, /^[a-f0-9]{64}$/u);
  assert.deepEqual(firstBody.workSelection, { status: "ok", data: { selection: selectionValue } });
  assert.deepEqual(firstBody.workSubscriptions, { status: "ok", data: { subscriptions: subscriptionsValue } });
  assert.deepEqual(firstBody.t3McpServers, { status: "ok", data: { servers: [] } });

  // 2. Exact sinceRevision match -> HTTP 200 with unchanged:true (never 304 on POST).
  const matched = await bundle(requestFor(envelope({ sinceRevision: firstBody.revision })));
  assert.equal(matched.status, 200);
  assert.equal(matched.headers.get("cache-control"), "no-store");
  assert.deepEqual(await matched.json(), { schemaVersion: 1, unchanged: true, revision: firstBody.revision });

  // 3. Canonical key-order invariance: reordered keys in selection/subscriptions produce the exact same revision.
  selectionValue = { effort: "high", revision: 1, model: "gpt-6.2-sol", plan: "codex", provider: "atum-work" };
  subscriptionsValue = [
    { appliedRevision: 2, consentRevision: 2, connected: true, alsoWhenScheduled: false, consented: true, provider: "codex", deviceServiceId: device },
  ];
  const reordered = await bundle(requestFor(envelope({ sinceRevision: firstBody.revision })));
  assert.equal(reordered.status, 200);
  assert.deepEqual(await reordered.json(), { schemaVersion: 1, unchanged: true, revision: firstBody.revision });

  // 4. Mismatched sinceRevision -> unchanged:false + full payload.
  const mismatched = await bundle(requestFor(envelope({ sinceRevision: "0".repeat(64) })));
  assert.equal(mismatched.status, 200);
  const mismatchedBody = await mismatched.json() as HostWorkBundleResponse;
  assert.equal(mismatchedBody.unchanged, false);
  assert.equal(mismatchedBody.revision, firstBody.revision);

  // 5. Mutation to ANY single section invalidates revision and returns unchanged:false.
  selectionValue = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 2, effort: "medium" };
  const selChanged = await (await bundle(requestFor(envelope({ sinceRevision: firstBody.revision })))).json() as HostWorkBundleResponse;
  assert.equal(selChanged.unchanged, false);
  assert.notEqual(selChanged.revision, firstBody.revision);

  subscriptionsValue = [
    { deviceServiceId: device, provider: "codex", consented: false, alsoWhenScheduled: false, connected: true, consentRevision: 3, appliedRevision: 3 },
  ];
  const subChanged = await (await bundle(requestFor(envelope({ sinceRevision: selChanged.revision })))).json() as HostWorkBundleResponse;
  assert.equal(subChanged.unchanged, false);
  assert.notEqual(subChanged.revision, selChanged.revision);

  // 6. includeSubscriptions:false skips subscriptions RPC cleanly and reports reason:"disabled".
  const readsBeforeDisabled = subscriptionReads;
  const disabledFirst = await (await bundle(requestFor(envelope({ includeSubscriptions: false })))).json() as HostWorkBundleResponse;
  assert.equal(subscriptionReads, readsBeforeDisabled, "disabled subscriptions section never invokes RPC");
  assert.equal(disabledFirst.unchanged, false);
  assert.deepEqual(disabledFirst.workSubscriptions, { status: "unavailable", reason: "disabled" });
  assert.notEqual(disabledFirst.revision, subChanged.revision);
  const disabledMatched = await (await bundle(requestFor(envelope({ includeSubscriptions: false, sinceRevision: disabledFirst.revision })))).json() as HostWorkBundleResponse;
  assert.deepEqual(disabledMatched, { schemaVersion: 1, unchanged: true, revision: disabledFirst.revision });

  // 7. CRITICAL expiry safety: active t3McpServers credential carrying expiresAt is NEVER elided as unchanged:true.
  const activeServer = { deviceServiceId: device, url: "https://mac.example/mcp", credential: "secret-mcp-token", expiresAt: now + 60_000 };
  serversValue = [activeServer];
  const withServer = await (await bundle(requestFor(envelope({ sinceRevision: subChanged.revision })))).json() as HostWorkBundleResponse;
  assert.equal(withServer.unchanged, false);
  assert.notEqual(withServer.revision, subChanged.revision);
  assert.deepEqual(withServer.t3McpServers, { status: "ok", data: { servers: [activeServer] } });

  const withServerRepeat = await (await bundle(requestFor(envelope({ sinceRevision: withServer.revision })))).json() as HostWorkBundleResponse;
  assert.equal(withServerRepeat.unchanged, false, "expiring credentials must never be elided as unchanged:true");
  assert.equal(withServerRepeat.revision, withServer.revision);
  assert.deepEqual(withServerRepeat.t3McpServers, { status: "ok", data: { servers: [activeServer] } });

  // Once the credential expires, post-reauth filtering strips it, invalidates revision, and returns servers:[] so the consumer clears it.
  now += 60_000;
  const afterExpiry = await (await bundle(requestFor(envelope({ sinceRevision: withServer.revision })))).json() as HostWorkBundleResponse;
  assert.equal(afterExpiry.unchanged, false);
  assert.notEqual(afterExpiry.revision, withServer.revision);
  assert.deepEqual(afterExpiry.t3McpServers, { status: "ok", data: { servers: [] } });
  // Now that servers is empty (no expiring credentials), matching sinceRevision safely returns unchanged:true.
  const afterExpiryRepeat = await (await bundle(requestFor(envelope({ sinceRevision: afterExpiry.revision })))).json() as HostWorkBundleResponse;
  assert.deepEqual(afterExpiryRepeat, { schemaVersion: 1, unchanged: true, revision: afterExpiry.revision });
  serversValue = [];

  // Defensive expiry check: even an unexpected expiresAt key inside another section prevents unchanged elision.
  selectionValue = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 3, expiresAt: now + 30_000 };
  const nestedExpiry = await (await bundle(requestFor(envelope()))).json() as HostWorkBundleResponse;
  assert.equal(nestedExpiry.unchanged, false);
  const nestedExpiryRepeat = await (await bundle(requestFor(envelope({ sinceRevision: nestedExpiry.revision })))).json() as HostWorkBundleResponse;
  assert.equal(nestedExpiryRepeat.unchanged, false);
  selectionValue = null;

  // 8. Per-section 5xx / malformed-shape isolation: never conflate errors with empty data and never elide degraded bundles.
  const partialBundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: async () => ({ selection: null }),
    subscriptions: async () => { throw new CloudAuthorityError(503, "unavailable"); },
    servers: async () => ({ servers: [] }),
    now: () => now,
  });
  const partialRes = await partialBundle(requestFor(envelope()));
  assert.equal(partialRes.status, 200);
  const partialBody = await partialRes.json() as HostWorkBundleResponse;
  assert.equal(partialBody.unchanged, false);
  assert.deepEqual(partialBody.workSelection, { status: "ok", data: { selection: null } });
  assert.deepEqual(partialBody.workSubscriptions, { status: "unavailable", reason: "unavailable" });
  assert.deepEqual(partialBody.t3McpServers, { status: "ok", data: { servers: [] } });
  assert.notEqual(
    partialBody.revision,
    workBundleRevision({
      workSelection: { status: "ok", data: { selection: null } },
      workSubscriptions: { status: "ok", data: { subscriptions: [] } },
      t3McpServers: { status: "ok", data: { servers: [] } },
    }),
    "unavailable section must never hash equal to empty array",
  );
  // Degraded bundle must never return unchanged:true even when sinceRevision matches the degraded revision.
  const partialRepeat = await (await partialBundle(requestFor(envelope({ sinceRevision: partialBody.revision })))).json() as HostWorkBundleResponse;
  assert.equal(partialRepeat.unchanged, false);
  assert.deepEqual(partialRepeat.workSubscriptions, { status: "unavailable", reason: "unavailable" });

  // 9. Auth / revocation fail-closed: 403 in ANY section fails the entire bundle with 403 (even alongside a 503 in another section).
  const sqlDeniedBundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: async () => ({ selection: { provider: "atum-work", plan: "codex", model: "leak", revision: 1 } }),
    subscriptions: async () => { throw new MatrixAuthorityError(403); },
    servers: async () => { throw new CloudAuthorityError(503, "unavailable"); },
    now: () => now,
  });
  const sqlDeniedRes = await sqlDeniedBundle(requestFor(envelope()));
  assert.equal(sqlDeniedRes.status, 403);
  const sqlDeniedBody = await sqlDeniedRes.json();
  assert.deepEqual(sqlDeniedBody, { state: "refused" });
  assert.equal(JSON.stringify(sqlDeniedBody).includes("leak"), false);

  // 10. Post-I/O host revocation refuses 403 and never releases data OR unchanged:true.
  const revokingBundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: async () => { h.state.revoked = true; return { selection: { leak: 1 } }; },
    subscriptions: async () => ({ subscriptions: [] }),
    servers: async () => ({ servers: [] }),
    now: () => now,
  });
  const revokedRes = await revokingBundle(requestFor(envelope({ sinceRevision: afterExpiry.revision })));
  assert.equal(revokedRes.status, 403);
  assert.deepEqual(await revokedRes.json(), { state: "refused" });
  h.state.revoked = false;

  // 11. Admission/validation/method/header denials refuse BEFORE calling any section reader.
  const badCases: Array<[unknown, Record<string, string>, string | undefined, string, number[]]> = [
    [envelope({ agentPrincipal: agent }), {}, undefined, "POST", [400]],
    [envelope({ deviceServiceId: device }), {}, undefined, "POST", [400]],
    [envelope({ sinceRevision: "not-a-sha256" }), {}, undefined, "POST", [400]],
    [envelope({ sinceRevision: "A".repeat(64) }), {}, undefined, "POST", [400]],
    [envelope({ sinceRevision: null }), {}, undefined, "POST", [400]],
    [envelope({ includeSubscriptions: "false" }), {}, undefined, "POST", [400]],
    [envelope({ includeSubscriptions: 0 }), {}, undefined, "POST", [400]],
    [envelope({ agent: owner }), {}, undefined, "POST", [403]],
    [envelope({ generation: 2 }), {}, undefined, "POST", [403]],
    [envelope(), { origin: "https://evil.test" }, undefined, "POST", [403]],
    [envelope(), { cookie: "s=1" }, undefined, "POST", [403]],
    [envelope(), { "x-atum-principal": owner }, undefined, "POST", [403]],
    [envelope(), { "x-atum-controller": "1" }, undefined, "POST", [403]],
    [envelope(), { "x-atum-runtime-credential": "" }, undefined, "POST", [401]],
    [envelope(), { [bridgeHeader]: "wrong/0" }, undefined, "POST", [409]],
    [envelope(), { "content-type": "text/plain" }, undefined, "POST", [400]],
    [envelope(), {}, "https://shell.test/api/matrix/v1/cloud/host/work-bundle?foo=1", "POST", [400]],
    [envelope(), {}, undefined, "GET", [400]],
  ];
  for (const [body, headers, url, method, statuses] of badCases) {
    const fresh = host();
    let reads = 0;
    const guarded = hostWorkBundle({
      authenticateSupervisor: fresh.authenticate,
      selection: async () => { reads++; return { selection: null }; },
      subscriptions: async () => { reads++; return { subscriptions: [] }; },
      servers: async () => { reads++; return { servers: [] }; },
    });
    const res = await guarded(requestFor(body, headers, url, method));
    assert.ok(statuses!.includes(res.status), `expected ${statuses} got ${res.status} for ${JSON.stringify({ body, headers, url, method })}`);
    assert.equal(res.headers.get("cache-control"), "no-store");
    assert.equal(reads, 0);
  }
});

test("host work-bundle P1 regressions: malformed subscriptions and partial T3 MCP read failures never collapse to healthy empty or unchanged:true", async () => {
  const h = host();
  const postTo = (path: string, body: unknown) =>
    new Request(`https://shell.test/api/matrix/v1/cloud/host/${path}`, {
      method: "POST",
      headers: {
        [bridgeHeader]: bridgeVersion,
        authorization: "Bearer synthetic-host-secret",
        "x-atum-computer": computer,
        "x-atum-incarnation": incarnation,
        "x-atum-runtime-credential": runtime,
        "content-type": "application/json",
      },
      body: JSON.stringify(body),
    });

  const emptyRevision = workBundleRevision({
    workSelection: { status: "ok", data: { selection: null } },
    workSubscriptions: { status: "ok", data: { subscriptions: [] } },
    t3McpServers: { status: "ok", data: { servers: [] } },
  });

  // Seed one real sealed T3 MCP publication using workOperation so its AAD matches production.
  const connectUrl = "https://mac.example/mcp";
  const mcpCredential = "m".repeat(48);
  const expiresAt = Date.now() + 60_000;
  let capturedMcpRow: Record<string, unknown> | undefined;
  await workOperation(
    async (name, args) => {
      assert.equal(name, "device_service_work_t3_mcp_set");
      capturedMcpRow = {
        deviceServiceId: device,
        url: args.p_connect_url,
        expiresAt: args.p_expires_at_ms,
        sealedCredential: args.p_sealed,
        keyVersion: args.p_key_version,
      };
      return { deviceServiceId: device, expiresAt: args.p_expires_at_ms };
    },
    owner,
    { operation: "work_t3_mcp_set", deviceServiceId: device, connectUrl, credential: mcpCredential, expiresAt },
    custody,
  );
  if (!capturedMcpRow) throw new Error("expected sealed T3 MCP row");
  const validMcpRow: Record<string, unknown> = capturedMcpRow;

  const validSub = {
    deviceServiceId: device,
    provider: "codex",
    consented: true,
    alsoWhenScheduled: false,
    connected: true,
    consentRevision: 1,
    appliedRevision: 1,
  };
  const malformedSub = { ...validSub, grant: "unexpected-field" };
  const malformedMcp = { ...validMcpRow, url: "invalid" };
  const unopenableMcp = { ...validMcpRow, deviceServiceId: other, sealedCredential: "damaged" };

  let subRows: unknown[] = [];
  let mcpRows: unknown[] = [];
  let bundleNow = expiresAt - 10_000;

  const rpc: Rpc = async (name) => {
    if (name === "agent_runtime_work_selection") return { selection: null };
    if (name === "agent_runtime_work_subscriptions") return { owner, agent, subscriptions: subRows };
    if (name === "agent_runtime_t3_mcp_servers") return { owner, servers: mcpRows };
    throw new Error(`unexpected rpc ${name}`);
  };

  const bundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: workAgentSelection(rpc),
    subscriptions: workAgentSubscriptions(rpc),
    servers: workT3McpServers(rpc, () => custody),
    now: () => bundleNow,
  });
  const standaloneSubs = hostWorkSubscriptions({
    authenticateSupervisor: h.authenticate,
    subscriptions: workAgentSubscriptions(rpc),
  });
  const standaloneMcp = hostT3McpServers({
    authenticateSupervisor: h.authenticate,
    servers: workT3McpServers(rpc, () => custody),
  });

  // P1 #1: 1 malformed subscription row + sinceRevision of an empty bundle -> work-bundle reports unavailable & unchanged:false.
  subRows = [malformedSub];
  mcpRows = [];
  const subBundleRes = await bundle(postTo("work-bundle", envelope({ sinceRevision: emptyRevision })));
  assert.equal(subBundleRes.status, 200);
  const subBundleBody = await subBundleRes.json() as HostWorkBundleResponse;
  assert.equal(subBundleBody.unchanged, false);
  assert.deepEqual(subBundleBody.workSelection, { status: "ok", data: { selection: null } });
  assert.deepEqual(subBundleBody.workSubscriptions, { status: "unavailable", reason: "unavailable" });
  assert.deepEqual(subBundleBody.t3McpServers, { status: "ok", data: { servers: [] } });

  // Standalone work-subscriptions retains its exact existing drop-bad-row behavior.
  const standaloneSubMalformed = await standaloneSubs(postTo("work-subscriptions", envelope()));
  assert.equal(standaloneSubMalformed.status, 200);
  assert.deepEqual(await standaloneSubMalformed.json(), { subscriptions: [] });

  subRows = [validSub, malformedSub];
  const mixedSubBundle = await (await bundle(postTo("work-bundle", envelope({ sinceRevision: emptyRevision })))).json() as HostWorkBundleResponse;
  assert.equal(mixedSubBundle.unchanged, false);
  assert.deepEqual(mixedSubBundle.workSubscriptions, { status: "unavailable", reason: "unavailable" });
  const standaloneSubMixed = await standaloneSubs(postTo("work-subscriptions", envelope()));
  assert.equal(standaloneSubMixed.status, 200);
  assert.deepEqual(await standaloneSubMixed.json(), { subscriptions: [validSub] });

  // P1 #2: 1 malformed OR unopenable T3 MCP publication + 1 valid credential that expires before post-reauth filtering.
  subRows = [];
  for (const badPublication of [malformedMcp, unopenableMcp]) {
    mcpRows = [badPublication, validMcpRow];

    // Valid credential opens during read, then expires before post-reauth filtering (bundleNow >= expiresAt).
    bundleNow = expiresAt;
    const expiredAfterRead = await (await bundle(postTo("work-bundle", envelope({ sinceRevision: emptyRevision })))).json() as HostWorkBundleResponse;
    assert.equal(expiredAfterRead.unchanged, false);
    assert.deepEqual(expiredAfterRead.workSelection, { status: "ok", data: { selection: null } });
    assert.deepEqual(expiredAfterRead.workSubscriptions, { status: "ok", data: { subscriptions: [] } });
    assert.deepEqual(expiredAfterRead.t3McpServers, { status: "unavailable", reason: "unavailable" });

    // Even while the valid credential is still active, any malformed/unopenable publication marks the bundle section unavailable.
    bundleNow = expiresAt - 10_000;
    const activeWithFailure = await (await bundle(postTo("work-bundle", envelope({ sinceRevision: emptyRevision })))).json() as HostWorkBundleResponse;
    assert.equal(activeWithFailure.unchanged, false);
    assert.deepEqual(activeWithFailure.t3McpServers, { status: "unavailable", reason: "unavailable" });

    // Standalone t3-mcp-servers retains its exact existing behavior: serves the valid publication when one opens.
    const standaloneMcpRes = await standaloneMcp(postTo("t3-mcp-servers", envelope()));
    assert.equal(standaloneMcpRes.status, 200);
    assert.deepEqual(await standaloneMcpRes.json(), {
      servers: [{ deviceServiceId: device, url: connectUrl, credential: mcpCredential, expiresAt }],
    });
  }
});

test("M-R3: host work-bundle elides unchanged payloads when all t3McpServers expire >120s out, fails closed <=120s or invalid, and reauths before elision", async () => {
  const h = host();
  const postBundle = (body: unknown) =>
    new Request("https://shell.test/api/matrix/v1/cloud/host/work-bundle", {
      method: "POST",
      headers: {
        [bridgeHeader]: bridgeVersion,
        authorization: "Bearer synthetic-host-secret",
        "x-atum-computer": computer,
        "x-atum-incarnation": incarnation,
        "x-atum-runtime-credential": runtime,
        "content-type": "application/json",
      },
      body: JSON.stringify(body),
    });

  let now = 1_800_000_000_000;
  let serversValue: Array<{ deviceServiceId: string; url: string; credential: string; expiresAt: unknown }> = [
    { deviceServiceId: device, url: "https://mac.example/mcp", credential: "secret-mcp-token", expiresAt: now + 300_000 },
    { deviceServiceId: other, url: "https://mac2.example/mcp", credential: "secret-mcp-token-2", expiresAt: now + 120_001 },
  ];

  const bundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: async () => ({ selection: { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 1 } }),
    subscriptions: async () => ({ subscriptions: [{ deviceServiceId: device, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 1, appliedRevision: 1 }] }),
    servers: async () => ({ servers: serversValue as never }),
    now: () => now,
  });

  // 1. Far-future expiresAt (> 120s for every server) -> matching sinceRevision elides to { unchanged: true }.
  const initial = await (await bundle(postBundle(envelope()))).json() as HostWorkBundleResponse;
  assert.equal(initial.unchanged, false);
  const elided = await (await bundle(postBundle(envelope({ sinceRevision: initial.revision })))).json() as HostWorkBundleResponse;
  assert.deepEqual(elided, { schemaVersion: 1, unchanged: true, revision: initial.revision });

  // 2. Advancing clock by 1ms brings second server to exact 120_000ms boundary (<= 120s) -> must NOT elide.
  now += 1;
  const atBoundary = await (await bundle(postBundle(envelope({ sinceRevision: initial.revision })))).json() as HostWorkBundleResponse;
  assert.equal(atBoundary.unchanged, false);
  assert.equal(atBoundary.revision, initial.revision);

  // 3. Missing / invalid expiresAt fails closed both in hasExpiringBundlePayload and in hostWorkBundle.
  const baseSections: HostWorkBundleSections = {
    workSelection: { status: "ok", data: { selection: null } },
    workSubscriptions: { status: "ok", data: { subscriptions: [] } },
    t3McpServers: { status: "ok", data: { servers: [] } },
  };
  for (const badExpiry of [undefined, null, Number.NaN, Number.POSITIVE_INFINITY, "2027-01-01T00:00:00Z", now + 120_000]) {
    const sectionsWithBadExpiry: HostWorkBundleSections = {
      ...baseSections,
      t3McpServers: {
        status: "ok",
        data: { servers: [{ deviceServiceId: device, url: "https://mac.example/mcp", credential: "tok", expiresAt: badExpiry as number }] },
      },
    };
    assert.equal(hasExpiringBundlePayload(sectionsWithBadExpiry, now), true, `must fail closed for expiresAt=${String(badExpiry)}`);
  }
  serversValue = [{ deviceServiceId: device, url: "https://mac.example/mcp", credential: "tok", expiresAt: "invalid-date" }];
  const invalidRes = await (await bundle(postBundle(envelope({ sinceRevision: initial.revision })))).json() as HostWorkBundleResponse;
  assert.equal(invalidRes.unchanged, false);
  assert.deepEqual(invalidRes.t3McpServers, { status: "unavailable", reason: "unavailable" });

  // 4. Revoked host mid-read MUST be rejected with 403 BEFORE returning { unchanged: true } even for far-future servers.
  now = 1_800_000_000_000;
  serversValue = [{ deviceServiceId: device, url: "https://mac.example/mcp", credential: "secret-mcp-token", expiresAt: now + 300_000 }];
  const freshInit = await (await bundle(postBundle(envelope()))).json() as HostWorkBundleResponse;
  const revokingBundle = hostWorkBundle({
    authenticateSupervisor: h.authenticate,
    selection: async () => { h.state.revoked = true; return { selection: { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol", revision: 1 } }; },
    subscriptions: async () => ({ subscriptions: [{ deviceServiceId: device, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 1, appliedRevision: 1 }] }),
    servers: async () => ({ servers: serversValue as never }),
    now: () => now,
  });
  const revokedRes = await revokingBundle(postBundle(envelope({ sinceRevision: freshInit.revision })));
  assert.equal(revokedRes.status, 403);
  assert.deepEqual(await revokedRes.json(), { state: "refused" });
  h.state.revoked = false;
});
