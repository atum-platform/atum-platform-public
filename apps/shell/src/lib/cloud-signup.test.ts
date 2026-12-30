import assert from "node:assert/strict";
import { test } from "node:test";

import { ATUM_ASSISTANT_SOUL, atumAssistantSoul } from "./atum-persona.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudSignup, SIGNUP_OWNER_DEVICE, signupCloudRequest, signupOutcome, type CloudSignupState } from "./cloud-signup.ts";
import { hermesSignup } from "./hermes-signup.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority } from "./matrix-authority.ts";

const owner: DomainIdentity = { issuer: "https://authority.test/", subject: "SUBJECT", principal: "24600000-0000-4000-8000-000000000001" };
const agent = "24600000-0000-4000-8000-000000000002";
const enrollmentId = "24600000-0000-4000-8000-000000000003";
const assistantId = "24600000-0000-4000-8000-000000000004";

type Call = { name: string; args: Record<string, unknown> };

function fixture(initial: {
  enrollments?: Array<Record<string, unknown>>;
  access?: Record<string, unknown>;
  cloudOnly?: boolean;
  eligible?: boolean;
  fail?: Record<string, unknown>;
  enabled?: boolean;
  hermes?: (owner: DomainIdentity, agent: string) => Promise<"cloud" | "preparing" | "capacity" | "existing_account">;
  runtime?: "controller" | "hermes";
  missingLifecycle?: boolean;
  slow?: boolean;
  /** The definition row the platform already holds for the agent (null: none yet). */
  definition?: Record<string, unknown> | null;
  /** The model policy's default alias for this agent, as `matrix_model_choice_read` reports it. */
  policyAlias?: string;
  /** Another writer (the owner's card) lands this definition between our read and our write. */
  raceWith?: Record<string, unknown>;
  /** The assistant's display name, as the platform record holds it (the default is Atum). */
  displayName?: string;
  /** Where the agent answers now, as the lifecycle record reports it (moved by the switch below). */
  answering?: "local" | "cloud";
} = {}) {
  const calls: Call[] = [];
  const reported: Array<{ state: CloudSignupState | "hermes_fallback"; fields: unknown }> = [];
  const state = {
    enrollments: initial.enrollments ?? [],
    access: initial.access ?? { effective: "paid" },
    eligible: initial.eligible ?? true,
    definition: initial.definition === undefined ? null : initial.definition,
    definitionRevision: initial.definition ? 1 : 0,
    answering: initial.answering ?? ("local" as "local" | "cloud"),
  };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    if (name !== "agent_home_cloud_only_status") calls.push({ name, args });
    if (initial.slow) await new Promise(resolve => setTimeout(resolve, 200));
    if (initial.fail && name in initial.fail) {
      const failure = initial.fail[name];
      throw failure instanceof Error ? failure : new Error("boom");
    }
    switch (name) {
      case "agent_runtime_read": return { runtime: initial.runtime ?? "controller" };
      case "agent_home_cloud_only_status": return { enabled: initial.cloudOnly === true, disclosureVersion: 1 };
      case "agent_home_owner_snapshot": return {};
      case "cloud_enrollments_list": return { enrollments: state.enrollments };
      case "cloud_signup_eligible": return state.eligible ? { eligible: true, assistantId } : { eligible: false, reason: "has_history" };
      case "matrix_model_choice_read": return { choice: { v: 2, source: "atum", model: initial.policyAlias ?? "nguyet-thuc", effort: "medium" } };
      case "matrix_read_agent_definition": return { assistant: { id: assistantId, principal: agent,
        display_name: initial.displayName ?? "Atum", avatar: "" },
        definition: state.definition, definition_revision: state.definitionRevision, identity_revision: 1 };
      case "matrix_write_agent_definition":
        if (initial.raceWith && state.definition === null) {
          state.definition = initial.raceWith; state.definitionRevision += 1; throw new MatrixAuthorityError(409);
        }
        if (args.expected_definition_revision !== state.definitionRevision) throw new MatrixAuthorityError(409);
        state.definition = args.new_definition as Record<string, unknown>; state.definitionRevision += 1;
        return { definition: state.definition, definition_revision: state.definitionRevision };
      case "cloud_status": return { access: state.access, trial: null };
      case "cloud_enrollment_create": {
        const created = { enrollmentId, kind: "cloud", agentPrincipal: agent, state: "provisioning", trust: "pending",
          ownerDevice: SIGNUP_OWNER_DEVICE, disclosureVersion: (args.p_input as Record<string, unknown>).disclosureVersion };
        state.enrollments = [created];
        return { enrollment: created };
      }
      case "cloud_signup_begin": return { requestId: args.p_request };
      case "mobile_agent_lifecycle_snapshot":
        if (initial.missingLifecycle && !calls.some(c => c.name === "cloud_signup_begin")) throw new Error("matrix_not_found");
        return { profile: "atum.agent-lifecycle/1", requestId: args.p_request, state: "starting",
        assistant: { id: assistantId, principal: agent, display_name: initial.displayName ?? "Atum", avatar: "", answering: state.answering },
        enrollment: { agentPrincipal: agent, state: "active", trust: "trusted" }, roomId: "!room:test" };
      case "matrix_agent_set_answering_mode":
        state.answering = args.p_mode as "local" | "cloud";
        return { agentPrincipal: args.p_agent, mode: args.p_mode };
      default: throw new Error(`unexpected RPC ${name}`);
    }
  };
  const signup = cloudSignup(rpc, {
    enabled: () => initial.enabled ?? true,
    ...(initial.hermes ? { hermes: initial.hermes } : {}),
    report: (outcome, fields) => { reported.push({ state: outcome, fields }); },
  });
  return { calls, reported, state, signup, names: () => calls.map(call => call.name) };
}

const mine = (overrides: Record<string, unknown> = {}) => ({ enrollmentId, kind: "cloud", agentPrincipal: agent, state: "provisioning",
  trust: "pending", ownerDevice: SIGNUP_OWNER_DEVICE, disclosureVersion: 1, ...overrides });

test("cloud request ids are deterministic RFC 4122 v5 UUIDs per owner and agent", () => {
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
  assert.match(signupCloudRequest(owner.principal, agent), uuid);
  assert.equal(signupCloudRequest(owner.principal, agent), signupCloudRequest(owner.principal, agent));
  assert.notEqual(signupCloudRequest(owner.principal, agent), signupCloudRequest("24600000-0000-4000-8000-0000000000ff", agent));
});

test("cloud off: nothing is read or written", async () => {
  const f = fixture({ enabled: false });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "disabled");
  assert.deepEqual(f.calls, []);
  assert.deepEqual(f.reported.map(item => item.state), ["disabled"]);
});

test("no consent shown and nothing in progress: only the read, nothing created", async () => {
  const f = fixture();
  assert.equal((await f.signup.ensure(owner, agent)).state, "no_consent");
  assert.deepEqual(f.names(), ["cloud_enrollments_list"]);
});

test("an existing account (the agent has history) is never enrolled", async () => {
  const f = fixture({ eligible: false });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "existing_account");
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "cloud_signup_eligible"]);
});

test("an enrollment from another source is left alone: no begin, no switch", async () => {
  const f = fixture({ enrollments: [mine({ ownerDevice: "OWNER-MAC", state: "active", trust: "trusted" })] });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "foreign_enrollment");
  assert.deepEqual(f.names(), ["cloud_enrollments_list"]);
});

test("a revoked sign-up enrollment is not revived: the agent now has history", async () => {
  const f = fixture({ enrollments: [mine({ state: "revoked" })], eligible: false });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "existing_account");
  assert.ok(!f.names().includes("cloud_enrollment_create"));
});

test("success path: wallet access read, enrollment created, bootstrap begun, switch waits for trust", async () => {
  const f = fixture();
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "preparing");
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "cloud_signup_eligible", "cloud_status",
    "matrix_model_choice_read", "matrix_read_agent_definition", "matrix_write_agent_definition",
    "cloud_enrollment_create", "cloud_signup_begin"]);
  const byName = (name: string) => f.calls.find(call => call.name === name)!.args;
  assert.deepEqual(byName("cloud_enrollment_create"), { p_owner: owner.principal, p_input: { requestId: signupCloudRequest(owner.principal, agent),
    kind: "cloud", agentPrincipal: agent, ownerDevice: SIGNUP_OWNER_DEVICE, disclosureVersion: 1 } });
  assert.deepEqual(byName("cloud_signup_begin"), { p_owner: owner.principal, p_request: signupCloudRequest(owner.principal, agent),
    p_disclosure: 1, p_agent: agent });
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"), "not trusted yet: the agent stays on the Mac");
});

test("the next call finds the enrollment, replays the bootstrap, and switches once the controller trusts it", async () => {
  const f = fixture();
  await f.signup.ensure(owner, agent, { disclosureVersion: 1 });
  f.calls.length = 0;
  // Still provisioning: carried forward without creating anything new or switching.
  assert.equal((await f.signup.ensure(owner, agent)).state, "preparing");
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "cloud_signup_begin"]);
  f.calls.length = 0;
  f.state.enrollments = [mine({ state: "active", trust: "trusted" })];
  assert.equal((await f.signup.ensure(owner, agent)).state, "cloud");
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "mobile_agent_lifecycle_snapshot", "cloud_signup_begin", "mobile_agent_lifecycle_snapshot",
    "matrix_agent_set_answering_mode"]);
  assert.deepEqual(f.calls[4]!.args, { p_owner: owner.principal, p_agent: agent, p_mode: "cloud", p_expected: "local" });
});

test("an agent that already answers in the cloud is placed early: no begin, no answering switch", async () => {
  const f = fixture({ enrollments: [mine({ state: "active", trust: "trusted" })], answering: "cloud" });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "cloud", outcome: "placed" });
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "mobile_agent_lifecycle_snapshot"]);
  assert.ok(!f.names().includes("cloud_signup_begin"), "the bootstrap record already exists");
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"), "the goal state holds");
  // A sign-in with consent behaves the same: the finished sign-up does not re-run its steps.
  f.calls.length = 0;
  assert.deepEqual(await f.signup.ensure(owner, agent, { disclosureVersion: 1 }), { state: "cloud", outcome: "placed" });
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "mobile_agent_lifecycle_snapshot"]);
});

test("a cloud answer without the lifecycle record still bootstraps: the missing read falls through to begin", async () => {
  // The switch can land before this helper ever began (an owner switching by hand): the snapshot read is what
  // tells a finished sign-up from that, so the room bootstrap still happens.
  const f = fixture({ enrollments: [mine({ state: "active", trust: "trusted" })], answering: "cloud",
    fail: { mobile_agent_lifecycle_snapshot: new Error("matrix_not_found") } });
  assert.equal((await f.signup.ensure(owner, agent)).state, "cloud");
  assert.ok(f.names().includes("cloud_signup_begin"), "the missing record is created");
});

test("automatic wallet access enrolls without any trial decision", async () => {
  const f = fixture({ access: { effective: "paid" } });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "preparing");
  assert.ok(!f.names().includes("cloud_trial_decide"));
  assert.ok(f.names().includes("cloud_enrollment_create"));
});

test("a missing wallet-backed access fact fails closed without a trial or enrollment", async () => {
  const f = fixture({ access: { effective: "none", reason: "no_offer" } });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "no_access");
  assert.ok(!f.names().includes("cloud_trial_decide"));
  assert.ok(!f.names().includes("cloud_enrollment_create"));
});

test("a full controller stays Mac-first, quietly: no bootstrap, no switch", async () => {
  const f = fixture({ fail: { cloud_enrollment_create: new CloudAuthorityError(503, "capacity_unavailable") } });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "capacity");
  assert.ok(!f.names().includes("cloud_signup_begin"));
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"));
});

test("an enrollment refusal for consent or entitlement maps to a closed state", async () => {
  for (const [reason, expected] of [["consent_required", "consent_refused"], ["entitlement_required", "no_access"]] as const) {
    const f = fixture({ access: { effective: "paid" }, fail: { cloud_enrollment_create: new CloudAuthorityError(403, reason) } });
    assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, expected, reason);
  }
});

test("an agent that already answers in the cloud is a finished sign-up, not an error", async () => {
  const f = fixture({ enrollments: [mine({ state: "active", trust: "trusted" })],
    fail: { matrix_agent_set_answering_mode: new CloudAuthorityError(409, "answering_conflict") } });
  assert.equal((await f.signup.ensure(owner, agent)).state, "cloud");
});

test("a disclosure retired after the enrollment is a stable terminal outcome, not an error", async () => {
  // The stored enrollment carries the version the person consented to; when 0159 retires it, begin refuses
  // (`consent_required` forever). The sign-up answers `consent_mismatch` (the row field) and stops there.
  const f = fixture({ enrollments: [mine({ state: "active", trust: "trusted" })],
    fail: { cloud_signup_begin: new CloudAuthorityError(403, "consent_required") } });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "disclosure_mismatch", outcome: "consent_mismatch" });
  assert.deepEqual(f.reported.map(item => item.state), ["disclosure_mismatch"], "reported as the terminal code, not `error`");
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"), "no switch is attempted without a bootstrap");
  f.calls.length = 0;
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "disclosure_mismatch", outcome: "consent_mismatch" },
    "the same answer on every later call");
  assert.deepEqual(f.names(), ["cloud_enrollments_list", "mobile_agent_lifecycle_snapshot", "cloud_signup_begin"]);
});

test("anything unexpected is an error outcome, never a throw, and carries no message", async () => {
  const f = fixture({ fail: { cloud_status: new Error("secret token abc") } });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "error");
  assert.deepEqual(f.reported, [{ state: "error", fields: { reason: "unexpected" } }]);
  const refused = fixture({ fail: { cloud_enrollments_list: new CloudAuthorityError(503, "unavailable") } });
  assert.equal((await refused.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "error");
  assert.deepEqual(refused.reported, [{ state: "error", fields: { reason: "unavailable" } }]);
});

test("a stalled database is bounded: the call returns an error outcome at its deadline", async () => {
  const f = fixture({ slow: true });
  const started = Date.now();
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1, timeoutMs: 30 })).state, "error");
  assert.ok(Date.now() - started < 150);
});

test("a throwing reporter never changes the outcome", async () => {
  const calls: Call[] = [];
  const signup = cloudSignup(async (name, args) => { calls.push({ name, args }); return name === "agent_home_cloud_only_status" ? { enabled: false } : { enrollments: [] }; },
    { enabled: () => true, report: () => { throw new Error("reporter down"); } });
  assert.equal((await signup.ensure(owner, agent)).state, "no_consent");
});

test("concurrent calls join one run per owner: the RPC chain happens once", async () => {
  const f = fixture({ slow: true });
  const [first, second] = await Promise.all([
    f.signup.ensure(owner, agent, { disclosureVersion: 1 }),
    f.signup.ensure(owner, agent, { disclosureVersion: 1 }),
  ]);
  assert.deepEqual(first, second);
  assert.equal(first.state, "preparing");
  for (const name of ["cloud_enrollments_list", "cloud_status", "cloud_enrollment_create", "cloud_signup_begin"])
    assert.equal(f.names().filter(each => each === name).length, 1, `${name} once`);
});

test("a call after a deadline joins the run still in flight instead of starting a second one", async () => {
  const f = fixture({ slow: true });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1, timeoutMs: 30 })).state, "error");
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1, timeoutMs: 8000 })).state, "preparing");
  for (const name of ["cloud_enrollments_list", "cloud_enrollment_create", "cloud_signup_begin"])
    assert.equal(f.names().filter(each => each === name).length, 1, `${name} once`);
});

test("consent never joins a read, but a read joins consent", async () => {
  // A read starts first: the sign-in with consent must not join it (`no_consent` would skip the sign-up).
  const first = fixture({ slow: true });
  const read = first.signup.ensure(owner, agent, { timeoutMs: 8000 });
  const consent = first.signup.ensure(owner, agent, { disclosureVersion: 1, timeoutMs: 8000 });
  assert.deepEqual(await Promise.all([read, consent]), [{ state: "no_consent" }, { state: "preparing", outcome: "pending_trust" }]);
  assert.equal(first.names().filter(name => name === "cloud_enrollments_list").length, 2, "two chains: consent did not join");
  // A sign-in starts first: the read shares its answer instead of reading again.
  const second = fixture({ slow: true });
  const signing = second.signup.ensure(owner, agent, { disclosureVersion: 1, timeoutMs: 8000 });
  const shared = second.signup.ensure(owner, agent, { timeoutMs: 8000 });
  assert.deepEqual(await Promise.all([signing, shared]),
    [{ state: "preparing", outcome: "pending_trust" }, { state: "preparing", outcome: "pending_trust" }]);
  assert.equal(second.names().filter(name => name === "cloud_enrollments_list").length, 1, "the read joined the sign-in");
});

const writes = (f: ReturnType<typeof fixture>) => f.calls.filter(call => call.name === "matrix_write_agent_definition");
const seeded = (alias: string, soul = ATUM_ASSISTANT_SOUL) => ({ schema_version: 1, soul, model_alias: alias, reasoning: null, skills: [] });

test("a Mac-less default agent gets its definition before it is enrolled: the Atum persona, the policy's own alias", async () => {
  const f = fixture({ policyAlias: "nhat-thuc" });
  await f.signup.ensure(owner, agent, { disclosureVersion: 1 });
  assert.equal(writes(f).length, 1);
  assert.deepEqual(writes(f)[0]!.args, { p_owner: owner.principal, p_assistant: assistantId, expected_definition_revision: 0,
    expected_identity_revision: 1, new_display_name: "Atum", new_avatar: "", new_definition: seeded("nhat-thuc") });
  const names = f.names();
  assert.ok(names.indexOf("matrix_write_agent_definition") < names.indexOf("cloud_enrollment_create"), "seeded first");
  assert.equal(f.state.definition!.soul, ATUM_ASSISTANT_SOUL, "the desktop's canonical bytes, exactly");
});

test("the persona carries the name the agent goes by, as the desktop's would", async () => {
  const f = fixture({ displayName: "Minh" });
  await f.signup.ensure(owner, agent, { disclosureVersion: 1 });
  assert.equal(f.state.definition!.soul, atumAssistantSoul("Minh"));
  assert.ok(String(f.state.definition!.soul).startsWith("You are Minh, "));
});

test("the seed alias follows the policy at seed time; an unreadable or unportable policy answer is the pinned default", async () => {
  for (const policyAlias of ["nguyet-thuc", "binh-minh"]) {
    const f = fixture({ policyAlias });
    await f.signup.ensure(owner, agent, { disclosureVersion: 1 });
    assert.deepEqual(f.state.definition, seeded(policyAlias));
  }
  const odd = fixture({ policyAlias: "something-new" });
  await odd.signup.ensure(owner, agent, { disclosureVersion: 1 });
  assert.deepEqual(odd.state.definition, seeded("nguyet-thuc"));
  const down = fixture({ fail: { matrix_model_choice_read: new Error("policy down") } });
  assert.equal((await down.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "preparing");
  assert.deepEqual(down.state.definition, seeded("nguyet-thuc"));
});

test("an existing definition is never written: the seed is a no-op, byte for byte", async () => {
  const existing = { schema_version: 1, soul: "I am the owner's own text.", model_alias: "nhat-thuc", reasoning: null, skills: [] };
  const f = fixture({ definition: existing });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "preparing");
  assert.deepEqual(writes(f), []);
  assert.deepEqual(f.state.definition, existing);
  assert.equal(f.state.definitionRevision, 1);
  assert.ok(f.names().includes("cloud_enrollment_create"));
});

test("a writer that lands between the read and the write wins; the seed re-reads and leaves its definition alone", async () => {
  const theirs = { schema_version: 1, soul: "written by the card first", model_alias: "nguyet-thuc", reasoning: null, skills: [] };
  const f = fixture({ raceWith: theirs });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "preparing");
  assert.deepEqual(f.state.definition, theirs, "the other writer's definition survives");
  assert.equal(writes(f).length, 1, "one attempt, not a retry loop");
  assert.ok(f.names().includes("cloud_enrollment_create"));
});

test("a seed that cannot be written enrolls nothing, and the next call tries again", async () => {
  const f = fixture({ fail: { matrix_write_agent_definition: new MatrixAuthorityError(503) } });
  assert.equal((await f.signup.ensure(owner, agent, { disclosureVersion: 1 })).state, "error");
  assert.ok(!f.names().includes("cloud_enrollment_create"), "an enrollment without instructions would answer with none");
});

test("an account that is not signing up does not touch its definition", async () => {
  for (const f of [fixture({ eligible: false }), fixture()]) {
    await f.signup.ensure(owner, agent);
    assert.ok(!f.names().includes("matrix_read_agent_definition"));
  }
  const full = fixture({ eligible: false });
  await full.signup.ensure(owner, agent, { disclosureVersion: 1 });
  assert.ok(!full.names().includes("matrix_read_agent_definition"), "an existing Mac account");
});

test("each outcome a client may say is a closed code; the rest say nothing", async () => {
  const table: Array<[CloudSignupState, string | undefined]> = [
    ["cloud", "placed"], ["preparing", "pending_trust"], ["capacity", "capacity"],
    ["no_access", "no_offer"],
    ["consent_refused", "consent_mismatch"], ["disclosure_mismatch", "consent_mismatch"],
    ["disabled", undefined], ["no_consent", undefined], ["existing_account", undefined], ["foreign_enrollment", undefined], ["error", undefined],
  ];
  for (const [state, expected] of table) assert.equal(signupOutcome(state), expected, state);
  const f = fixture({ fail: { cloud_enrollment_create: new CloudAuthorityError(503, "capacity_unavailable") } });
  assert.deepEqual(await f.signup.ensure(owner, agent, { disclosureVersion: 1 }), { state: "capacity", outcome: "capacity" });
  assert.deepEqual(await fixture({ eligible: false }).signup.ensure(owner, agent, { disclosureVersion: 1 }), { state: "existing_account" });
});

test("cloud-only signup uses service-policy consent and wallet access without a trial", async () => {
  const f = fixture({ cloudOnly: true });
  assert.equal((await f.signup.ensure(owner, agent)).state, "preparing");
  assert.equal(f.calls.filter(call => call.name === "cloud_trial_decide").length, 0);
  const enroll = f.calls.find(call => call.name === "cloud_enrollment_create")!;
  assert.equal((enroll.args.p_input as Record<string, unknown>).disclosureBasis, "service_policy");
});


test("fresh service-policy signup uses Hermes without controller enrollment", async () => {
  let placed = 0;
  const f = fixture({ hermes: async (identity, principal) => {
    assert.equal(identity.principal, owner.principal); assert.equal(principal, agent); placed++; return "preparing";
  } });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "preparing", outcome: "pending_trust" });
  assert.equal(placed, 1);
  assert.ok(!f.names().includes("cloud_enrollment_create"));
  assert.ok(!f.names().includes("cloud_signup_begin"));
});
for (const placement of ["capacity", "legacy"] as const) {
  test(`fresh Hermes ${placement} never creates a controller enrollment`, async () => {
    const hermes = hermesSignup(async name => {
      assert.equal(name, "agent_runtime_provision");
      return { state: placement };
    }, {} as MasAuthority, {});
    const f = fixture({ hermes, cloudOnly: true, answering: "cloud" });
    assert.equal((await f.signup.ensure(owner, agent)).state, placement === "capacity" ? "capacity" : "existing_account");
    assert.ok(!f.names().includes("cloud_enrollment_create"));
    assert.ok(!f.names().includes("cloud_signup_begin"));
  });
}
test("an available Hermes placement completes without legacy enrollment", async () => {
  const f = fixture({ answering: "cloud", hermes: async () => "cloud" });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "cloud", outcome: "placed" });
  assert.ok(!f.names().includes("cloud_enrollment_create"));
});
test("an existing Hermes runtime never falls back to a second runtime", async () => {
  const f = fixture({ runtime: "hermes", eligible: false, cloudOnly: true, hermes: async () => "capacity" });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "capacity", outcome: "capacity" });
  assert.ok(!f.names().includes("cloud_enrollment_create"));
});

test("cloud default missing bootstrap completes without the policy-managed legacy mode switch", async () => {
  const f = fixture({ answering: "cloud", missingLifecycle: true,
    enrollments: [mine({ state: "active", trust: "trusted" })],
    fail: { matrix_agent_set_answering_mode: new CloudAuthorityError(403, "upgrade_required") } });
  assert.deepEqual(await f.signup.ensure(owner, agent), { state: "cloud", outcome: "placed" });
  assert.ok(f.names().includes("cloud_signup_begin"));
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"));
});

test("response continuation joins the original run after its caller times out", async () => {
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const continuations: Array<() => Promise<void>> = [];
  let calls = 0;
  const signup = cloudSignup(async () => { calls++; await gate; return { enrollments: [] }; }, {
    enabled: () => true,
    continueAfterResponse: work => { continuations.push(work); },
  });
  assert.equal((await signup.ensure(owner, agent, { timeoutMs: 1 })).state, "error");
  assert.equal(continuations.length, 1);
  release();
  await continuations[0]!();
  assert.ok(calls > 1, "chain continued beyond the original read");
});
