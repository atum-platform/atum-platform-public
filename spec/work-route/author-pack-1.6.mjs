#!/usr/bin/env node
// Author or --check the negotiated 1.6 extension after building @atum/protocol.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import * as relay from "../../packages/protocol/dist/esm/work-relay-1.6.js";

const require = createRequire(new URL("../../packages/protocol/package.json", import.meta.url));
const { z } = require("zod");
const base = new URL("v1.5/", import.meta.url);
const target = new URL("v1.6/", import.meta.url);
const read = (dir, name) => readFileSync(new URL(name, dir));
const json = value => Buffer.from(JSON.stringify(value, null, 2) + "\n");
const basePin = read(base, "PINNED-SHA256").toString().trim();
const contract = JSON.parse(read(base, "contract.json"));
const legacy = structuredClone(contract.types);
contract.version = "1.6";
contract.base = { contract: "atum.work-route/1.5", path: "spec/work-route/v1.5", sha256: basePin, rule: "additive; inherited fixtures byte-identical" };
contract.row += ". Amendment 1.6: negotiated foreground OpenCode Go using native Mac plan facts and scoped consent";

const ref = name => ({ ref: name });
const literal = value => ({ const: value });
const object = (required, optional = {}) => ({ type: "object", required, optional });
const array = (items, min, max, unique = false) => ({ type: "array", items, min, max, unique });
const union = (...anyOf) => ({ anyOf });
const uuid = ref("uuid");
const go = literal(relay.WORK_RELAY_OPENCODE_GO_PLAN);
const foreground = { provider: go, alsoWhenScheduled: literal(false) };
const goModel = { type: "string", max: 200, pattern: "opencode-go/[A-Za-z0-9][A-Za-z0-9._-]*" };
const namedModel = (id) => object({ id, displayName: { type: "string", pattern: "[A-Za-z0-9][A-Za-z0-9 ._()/+:-]{0,119}" } });
const legacyModel = namedModel({ type: "string", pattern: "[A-Za-z0-9][A-Za-z0-9._/-]{0,199}" });
const goModels = array(namedModel(goModel), 0, 16, true);
const extend = (base, required, optional = {}) => object({ ...base.required, ...required }, { ...base.optional, ...optional });
const planRow = (plan, models) => union(
  object({ plan: literal(plan), status: literal("selectable"), models: array(models, 1, Number.MAX_SAFE_INTEGER, true) }),
  object({ plan: literal(plan), status: { enum: ["connect", "unavailable"] }, models: array(models, 0, 0) }),
);
const catalogue = makeRow => ({ type: "array", min: relay.WORK_RELAY_PLANS_16.length, max: relay.WORK_RELAY_PLANS_16.length,
  prefixItems: relay.WORK_RELAY_PLANS_16.map(makeRow) });
const choice = object({ ...legacy.relay_selection.required, plan: go, model: goModel }, { deviceServiceId: uuid });
const choiceWrite = object({ ...legacy.relay_selection_write_body.required, plan: go, model: goModel },
  { deviceServiceId: union(uuid, { type: "null" }) });
const planSnapshot = extend(legacy.consent_snapshot, { provider: ref("relay_plan"), scheduledAgents: array(uuid, 0, 256) });
const goSnapshot = extend(legacy.consent_snapshot, { ...foreground, scheduledAgents: array(uuid, 0, 0) });
const legacyReport = extend(legacy.subscription_report, { provider: ref("relay_plan") }, { models: array(legacyModel, 0, 16, true) });
const legacyRecord = extend(legacy.consent_record, { provider: ref("relay_plan") });
const legacyFact = extend(legacy.subscription_fact, { provider: ref("relay_plan") }, { models: array(legacyModel, 0, 16, true) });
const goRecord = extend(legacy.consent_record, foreground);
const goFact = extend(legacy.subscription_fact, { provider: go }, { models: goModels });
const subscriptionState = (consent, fact) => object({ ...legacy.subscription_state.required, consent, facts: array(fact, 0, 64) });

Object.assign(contract.types, {
  selection_16: union(ref("relay_selection"), choice),
  selection_set_16: extend(legacy.relay_selection_write, { selection: union(ref("relay_selection_write_body"), choiceWrite) }),
  plan_eligibility_16: object({ plans: catalogue(plan => planRow(plan, plan === go.const ? namedModel(goModel) : legacyModel)) }),
  plan_machines_16: object({ plans: catalogue(plan => object({ plan: literal(plan), machines: array(uuid, 0, 16, true) })) }),
  subscription_report_16: union(legacyReport,
    extend(legacy.subscription_report, { provider: go, state: literal("connected") }, { models: goModels }),
    extend(legacy.subscription_report, { provider: go, state: literal("disconnected") }, { models: array(namedModel(goModel), 0, 0) })),
  subscription_reply_16: extend(legacy.subscription_report_reply, { provider: { enum: relay.WORK_RELAY_PLANS_16 } }),
  consent_set_16: union(extend(legacy.consent_set, { provider: ref("relay_plan") }), extend(legacy.consent_set, foreground)),
  consent_revoke_16: extend(legacy.consent_revoke, { provider: { enum: relay.WORK_RELAY_PLANS_16 } }),
  consent_record_16: union(legacyRecord, goRecord),
  subscription_state_16: union(subscriptionState(legacyRecord, legacyFact), subscriptionState(goRecord, goFact)),
  agent_subscriptions_16: object({ subscriptions: array(union(
    extend(legacy.agent_subscription, { provider: ref("relay_plan") }),
    extend(legacy.agent_subscription, foreground)), 0, 128) }),
  sync_pull_16: object({ ...legacy.sync_pull.required, contract: { enum: ["1.3", "1.6"] } }, { planConsent: literal(true) }),
  sync_page_16: object({
    ...legacy.sync_page.required, consent: ref("consent_snapshot"),
    selections: array(object({ agentPrincipal: uuid, selection: ref("selection_16") }), 0, 256),
  }, { planConsents: array(union(planSnapshot, goSnapshot), 4, 4, true) }),
});

const messages = {
  "relay.selection": ["platform_to_mac", "selection_16"],
  "relay.selection_set": ["owner_selection_write", "selection_set_16"],
  "plan_eligibility": ["platform_to_owner", "plan_eligibility_16"],
  "plan_machines": ["platform_to_owner", "plan_machines_16"],
  "mac.subscription": ["mac_to_platform_subscription", "subscription_report_16"],
  "mac.subscription.reply": ["platform_to_mac", "subscription_reply_16"],
  "consent.set": ["owner_to_platform", "consent_set_16"],
  "consent.revoke": ["owner_to_platform", "consent_revoke_16"],
  "consent.record": ["platform_to_owner", "consent_record_16"],
  "subscription.state": ["platform_to_owner", "subscription_state_16"],
  "agent.subscriptions": ["platform_to_agent", "agent_subscriptions_16"],
  "sync.pull": ["mac_to_platform", "sync_pull_16"],
  "sync.page": ["platform_to_mac", "sync_page_16"],
};
for (const [name, [direction, type]] of Object.entries(messages)) {
  contract.messages["work.1.6." + name] = { direction, schema: ref(type) };
}
contract.semantic_rules.push(
  { id: "opencode_go_header", rule: "The 1.6 branch requires x-atum-work-opencode-go: 1. Legacy catalogues contain three plans; older selection reads retain the revision and project a native OpenCode Go choice as null. Legacy sync omits that selection." },
  { id: "opencode_go_authority", rule: "A fresh native device fact and explicit owner consent for the assistant and Mac are separate. Reports never grant consent. OpenCode Go is foreground only and never carries effort or a cloud account credential." },
  { id: "opencode_go_sync", rule: "With negotiated 1.6 and planConsent: true the sync page contains four distinct providers. Bound entitlement, per-plan consent and the exact stored model continue to govern dispatch." },
);

const accountId = "00000000-0000-4000-8000-000000000001";
const deviceServiceId = "00000000-0000-4000-8000-0000000000d1";
const agentPrincipal = "00000000-0000-4000-8000-0000000000a1";
const model = "opencode-go/deepseek-v4.1-flash";
const modelEntry = { id: model, displayName: "DeepSeek V4.1 Flash" };
const selection = { provider: "atum-work", plan: go.const, model, revision: 2, deviceServiceId };
const write = { agentPrincipal, expectedRevision: 1, selection: { provider: selection.provider, plan: selection.plan, model, deviceServiceId: null } };
const report = { deviceServiceId, accountId, routeEpoch: 1, provider: go.const, state: "connected", observedAt: 100, models: [modelEntry] };
const set = { provider: go.const, agents: [agentPrincipal], devices: [deviceServiceId], alsoWhenScheduled: false };
const record = { ...set, state: "on", revision: 1, grantedAt: 110 };
const pull = { deviceServiceId, accountId, appliedSeq: 0, routeEpoch: 1, contract: "1.6", planConsent: true };
const codexConsent = { provider: "codex", state: "off", revision: 0, agents: [], alsoWhenScheduled: false };
const sync = { deviceServiceId, accountId, issuedAt: 120, fromSeq: 0, headSeq: 0, entitled: [agentPrincipal], changes: [], hasMore: false,
  consent: codexConsent, selections: [{ agentPrincipal, selection }],
  planConsents: relay.WORK_RELAY_PLANS_16.map(provider => provider === go.const
    ? { provider, state: "on", revision: 1, agents: [agentPrincipal], alsoWhenScheduled: false, scheduledAgents: [], grantedAt: 110 }
    : { ...codexConsent, provider, scheduledAgents: [] }),
};
const plans = relay.WORK_RELAY_PLANS_16.map(plan => plan === go.const ? { plan, status: "selectable", models: [modelEntry] }
  : { plan, status: "connect", models: [] });
const fixtures = {
  "selection.accept": ["relay.selection", selection],
  "selection-empty-model.reject": ["relay.selection", { ...selection, model: "opencode-go/" }, "variant"],
  "selection-wrong-provider.reject": ["relay.selection", { ...selection, model: "opencode/zen-model" }, "variant"],
  "selection-effort.reject": ["relay.selection", { ...selection, effort: "high" }, "variant"],
  "selection-set.accept": ["relay.selection_set", write],
  "eligibility.accept": ["plan_eligibility", { plans }],
  "eligibility-short.reject": ["plan_eligibility", { plans: plans.slice(0, 3) }, "bound"],
  "machines.accept": ["plan_machines", { plans: relay.WORK_RELAY_PLANS_16.map(plan => ({ plan, machines: plan === go.const ? [deviceServiceId] : [] })) }],
  "report.accept": ["mac.subscription", report],
  "report-cloud-id.reject": ["mac.subscription", { ...report, provider: "opencode_go" }, "variant"],
  "report-credentials.reject": ["mac.subscription", { ...report, token: "synthetic" }, "forbidden_field"],
  "report-disconnect-models.reject": ["mac.subscription", { ...report, state: "disconnected" }, "variant"],
  "report-reply.accept": ["mac.subscription.reply", { deviceServiceId, provider: go.const, state: "connected", observedAt: 100, recordedAt: 101 }],
  "consent-set.accept": ["consent.set", set],
  "consent-scheduled.reject": ["consent.set", { ...set, alsoWhenScheduled: true }, "variant"],
  "consent-revoke.accept": ["consent.revoke", { provider: go.const }],
  "consent-record.accept": ["consent.record", record],
  "subscription-state.accept": ["subscription.state", { issuedAt: 120, consent: record,
    facts: [{ deviceServiceId, provider: go.const, status: "connected", models: [modelEntry] }] }],
  "agent-subscriptions.accept": ["agent.subscriptions", { subscriptions: [{ deviceServiceId, provider: go.const, alsoWhenScheduled: false,
    consented: true, connected: true, consentRevision: 1, appliedRevision: 1 }] }],
  "sync-pull.accept": ["sync.pull", pull],
  "sync-page.accept": ["sync.page", sync],
  "sync-page-short.reject": ["sync.page", { ...sync, planConsents: sync.planConsents.slice(0, 3) }, "bound"],
  "sync-page-scheduled.reject": ["sync.page", { ...sync, planConsents: sync.planConsents.map(row =>
    row.provider === go.const ? { ...row, scheduledAgents: [agentPrincipal] } : row) }, "variant"],
};

const outputs = new Map();
for (const file of contract.pack_files) {
  if (!["contract.json", "README.md", "schemas.json"].includes(file)) outputs.set(file, read(base, file));
}
for (const [name, [message, value, violation]] of Object.entries(fixtures)) {
  const file = `fixtures/1.6/${name}.json`;
  outputs.set(file, json(value));
  contract.fixtures.push({ file, message: "work.1.6." + message, expect: violation ? "reject" : "accept", ...(violation && { violation }) });
}
contract.fixtures.sort((a, b) => a.file < b.file ? -1 : a.file > b.file ? 1 : 0);
outputs.set("README.md", Buffer.from(read(new URL("./", import.meta.url), "readme-1.6.md").toString().replace("{{BASE_PIN}}", basePin)));
const schemas = JSON.parse(read(base, "schemas.json"));
for (const [name, schema] of Object.entries(relay)) if (name.endsWith("Schema")) schemas[name] = z.toJSONSchema(schema);
outputs.set("schemas.json", json(schemas));
contract.pack_files = ["contract.json", ...outputs.keys()].sort();
outputs.set("contract.json", json(contract));

const digest = createHash("sha256");
for (const name of contract.pack_files) {
  const path = Buffer.from(name);
  const body = outputs.get(name);
  const pathLength = Buffer.alloc(4);
  const bodyLength = Buffer.alloc(8);
  pathLength.writeUInt32BE(path.length);
  bodyLength.writeBigUInt64BE(BigInt(body.length));
  digest.update(pathLength).update(path).update(bodyLength).update(body);
}
outputs.set("PINNED-SHA256", Buffer.from(digest.digest("hex") + "\n"));
const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  if (checking) assert.deepEqual(read(target, name), body, name);
  else {
    const file = new URL(name, target);
    mkdirSync(new URL("./", file), { recursive: true });
    writeFileSync(file, body);
  }
}
console.log(`OK work-route 1.6 pack ${checking ? "matches" : "written"}`);
