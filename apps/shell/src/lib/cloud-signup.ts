import { cloudOnlyStatus } from "./cloud-only.ts";
import { CloudAuthorityError, cloudExecutionAuthority } from "./cloud-execution-authority.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";
import { policyDefaultAlias, seedAgentDefinition } from "./matrix-agent-lifecycle.ts";
import { uuidV5 } from "./matrix-store-gifts.ts";

/** Fresh default agents use the platform's born-on-Hermes path when composed with
 * `hermes`. It seeds the existing persona/model definition, admits service-policy
 * placement, creates the two-person room and seals a MAS personal session. K1's
 * gateway runner completes model-key provisioning before runtime admission.
 * Unavailable Hermes placement remains pending; existing legacy
 * enrollment history retains its controller carry-forward path until explicitly migrated. Calls remain bounded, joined per owner and retried
 * by POST /assistant and GET /agents; diagnostics contain only closed outcomes.
 */
export const SIGNUP_OWNER_DEVICE = "atum-signup";

/** The fixed namespace of this helper's deterministic request ids (a name-based v5 UUID is stable per name). */
const SIGNUP_NAMESPACE = "6f1d2a9c-3b7e-5c44-8e0a-246c10a5e5a1";

export type CloudSignupState =
  | "disabled" | "no_consent" | "existing_account" | "foreign_enrollment"
  | "no_access" | "consent_refused" | "disclosure_mismatch" | "capacity"
  | "preparing" | "cloud" | "error";

/**
 * What a client may say about the sign-up (the additive `cloud_signup` field of the default agent's row,
 * spec/cloud-first-use/v1.1): `placed` the cloud assistant answers; `pending_trust` getting ready; `capacity`
 * no seat right now (retried on later reads); `no_offer` the wallet-backed access read failed; `consent_mismatch` the
 * disclosure the person saw is not the one on offer, so the account stays Mac-first. Other states say nothing.
 */
export type SignupOutcome = "placed" | "pending_trust" | "capacity" | "no_offer" | "consent_mismatch";
const OUTCOMES: Readonly<Partial<Record<CloudSignupState, SignupOutcome>>> = {
  cloud: "placed", preparing: "pending_trust", capacity: "capacity",
  no_access: "no_offer",
  consent_refused: "consent_mismatch", disclosure_mismatch: "consent_mismatch",
};
export const signupOutcome = (state: CloudSignupState): SignupOutcome | undefined => OUTCOMES[state];

export interface CloudSignupOutcome { state: CloudSignupState; outcome?: SignupOutcome }

export interface CloudSignup {
  /** `disclosureVersion` is the cloud disclosure version the person was shown; absent means none was. */
  ensure(owner: DomainIdentity, agentPrincipal: string, options?: { disclosureVersion?: number; timeoutMs?: number }): Promise<CloudSignupOutcome>;
}

export const signupCloudRequest = (owner: string, agent: string) =>
  uuidV5(SIGNUP_NAMESPACE, `atum.signup-cloud:${owner}:${agent}`);

const object = (value: unknown): value is Record<string, unknown> => value !== null && typeof value === "object" && !Array.isArray(value);
const version = (value: unknown): value is number => Number.isSafeInteger(value) && Number(value) >= 1 && Number(value) <= 2 ** 31 - 1;
const DEFAULT_TIMEOUT_MS = 8000;

/** The closed reason of a refusal from SQL, when it is one the flow handles; anything else is an error. */
const reasonOf = (error: unknown) => error instanceof CloudAuthorityError ? error.reason : undefined;

interface Enrollment { agentPrincipal?: unknown; kind?: unknown; state?: unknown; trust?: unknown; ownerDevice?: unknown; disclosureVersion?: unknown }

export function cloudSignup(rpc: Rpc, options: {
  enabled(): boolean;
  hermes?(owner: DomainIdentity, agent: string): Promise<"cloud" | "preparing" | "capacity" | "existing_account">;
  continueAfterResponse?(work: () => Promise<void>): void;
  report?(outcome: CloudSignupState | "hermes_fallback", fields: Readonly<Record<string, string | number>>): void;
}): CloudSignup {
  const execution = cloudExecutionAuthority(rpc);

  // Whether the agent answers in the cloud, from the lifecycle record this helper's begin wrote. The record
  // exists only after begin, so a missing one reads as `false` and the call below bootstraps it.
  async function answersInCloud(owner: DomainIdentity, agent: string): Promise<boolean> {
    try {
      const snapshot = await rpc("mobile_agent_lifecycle_snapshot", { p_owner: owner.principal,
        p_request: signupCloudRequest(owner.principal, agent) });
      return object(snapshot) && object(snapshot.assistant) && snapshot.assistant.answering === "cloud";
    } catch { return false; }
  }

  async function carryForward(owner: DomainIdentity, agent: string, enrollment: Enrollment): Promise<CloudSignupOutcome> {
    if (enrollment.ownerDevice !== SIGNUP_OWNER_DEVICE) return { state: "foreign_enrollment" };
    if (!version(enrollment.disclosureVersion)) return { state: "error" };
    const ready = enrollment.state === "active" && enrollment.trust === "trusted";
    // The switch is the last step and the lifecycle record is what makes it possible: once the agent answers
    // in the cloud there is nothing left to do, so a sign-in of a finished sign-up (a Mac relaunch sends
    // {disclosureVersion} every time) reads and returns `placed` instead of re-running begin and a switch.
    if (ready && await answersInCloud(owner, agent)) return { state: "cloud" };
    try {
      // Replays the stored record and writes nothing; it covers a crash between the enrollment and this call.
      await rpc("cloud_signup_begin", { p_owner: owner.principal, p_request: signupCloudRequest(owner.principal, agent),
        p_disclosure: enrollment.disclosureVersion, p_agent: agent });
    } catch (error) {
      // The disclosure the person consented to was retired (a newer version is active, 0159): SQL refuses to
      // replay this enrollment under it, and no later call for the same stored version can either. A stable
      // terminal outcome, not an `error`: the account stays Mac-first and its answer says why.
      if (reasonOf(error) === "consent_required") return { state: "disclosure_mismatch" };
      throw error;
    }
    if (!ready) return { state: "preparing" };
    // A default may already be cloud before begin creates its lifecycle record.
    // Re-read after bootstrap so policy-managed agents need no legacy mode switch.
    if (await answersInCloud(owner, agent)) return { state: "cloud" };
    try {
      await rpc("matrix_agent_set_answering_mode", { p_owner: owner.principal, p_agent: agent, p_mode: "cloud", p_expected: "local" });
    } catch (error) {
      // Already cloud (a concurrent call, or the owner's own switch): the goal state holds.
      if (reasonOf(error) !== "answering_conflict") throw error;
    }
    return { state: "cloud" };
  }

  async function run(owner: DomainIdentity, agent: string, disclosureVersion: number | undefined): Promise<CloudSignupOutcome> {
    if (!options.enabled()) return { state: "disabled" };
    if (options.hermes) {
      const eligible: any = await rpc("cloud_signup_eligible", { p_owner: owner.principal, p_agent: agent });
      const runtime: any = await rpc("agent_runtime_read", { p_owner: owner.principal, p_agent: agent });
      if (eligible?.eligible === true || runtime?.runtime === "hermes") {
        if (eligible?.eligible === true) await seedAgentDefinition(rpc, owner.principal, {
          assistantId: eligible.assistantId, agentPrincipal: agent,
          modelAlias: await policyDefaultAlias(rpc, owner.principal, agent), persona: true });
        const state = await options.hermes(owner, agent);
        return { state };
      }
    }
    const listed = await rpc("cloud_enrollments_list", { p_owner: owner.principal });
    const enrollments: Enrollment[] = object(listed) && Array.isArray(listed.enrollments) ? listed.enrollments.filter(object) : [];
    const mine = enrollments.find(item => item.kind === "cloud" && item.agentPrincipal === agent
      && item.state !== "revoking" && item.state !== "revoked");
    if (mine) return carryForward(owner, agent, mine);
    const policy = await cloudOnlyStatus(rpc);
    const disclosureBasis = disclosureVersion === undefined ? "service_policy" : "presented";
    if (disclosureVersion === undefined && !policy.enabled) return { state: "no_consent" };
    disclosureVersion ??= policy.disclosureVersion;
    if (!version(disclosureVersion)) return { state: "error" };
    if (policy.enabled) await rpc("agent_home_owner_snapshot", { p_owner: owner.principal, p_agent: agent });

    const eligible = await rpc("cloud_signup_eligible", { p_owner: owner.principal, p_agent: agent });
    if (!object(eligible) || eligible.eligible !== true) return { state: "existing_account" };
    if (typeof eligible.assistantId !== "string") return { state: "error" };

    // (b) Access: 0437 represents the automatic Proton-wallet path with the
    // established `paid` wire value. The Shell never offers or accepts a trial.
    const status = await rpc("cloud_status", { p_owner: owner.principal });
    const effective = object(status) && object(status.access) ? status.access.effective : undefined;
    if (effective !== "paid") return { state: "no_access" };

    // (c) The agent's definition, before it is enrolled: written only when none exists, and with the
    // primary assistant's own persona (the desktop's exact bytes, under the name it goes by) because a
    // Mac-less account has no desktop to supply it (atum-persona.ts).
    // A refusal here is an `error` for this call (nothing is enrolled without instructions) and retried by the next.
    await seedAgentDefinition(rpc, owner.principal, { assistantId: eligible.assistantId, agentPrincipal: agent,
      modelAlias: await policyDefaultAlias(rpc, owner.principal, agent), persona: true });

    // (d) The cloud enrollment, then (e) the controller's room bootstrap for the default agent.
    const requestId = signupCloudRequest(owner.principal, agent);
    let created: unknown;
    try {
      created = await execution.enroll(owner.principal, owner.issuer, { requestId, kind: "cloud", agentPrincipal: agent,
        ownerDevice: SIGNUP_OWNER_DEVICE, disclosureVersion, ...(policy.enabled ? { disclosureBasis } : {}) });
    } catch (error) {
      const reason = reasonOf(error);
      if (reason === "capacity_unavailable") return { state: "capacity" };
      if (reason === "consent_required") return { state: "consent_refused" };
      if (reason === "entitlement_required") return { state: "no_access" };
      throw error;
    }
    const enrollment = object(created) && object(created.enrollment) ? created.enrollment : null;
    if (!enrollment) return { state: "error" };
    return carryForward(owner, agent, { ...enrollment, agentPrincipal: agent, kind: "cloud", ownerDevice: SIGNUP_OWNER_DEVICE,
      disclosureVersion });
  }

  // One run per owner at a time. The deadline only ends the caller's wait (the run keeps going), so a
  // second read or sign-in arriving while the first is still in flight joins it instead of starting a
  // second chain of the same steps. A run that carries consent never joins one that does not: it would
  // come back `no_consent` and skip the sign-up; such a call starts its own run and becomes the one
  // later callers join.
  const inFlight = new Map<string, { promise: Promise<CloudSignupOutcome>; disclosureVersion: number | undefined }>();
  function inFlightRun(owner: DomainIdentity, agent: string, disclosureVersion: number | undefined): Promise<CloudSignupOutcome> {
    const key = `${owner.principal}:${agent}`;
    const existing = inFlight.get(key);
    if (existing && (disclosureVersion === undefined || existing.disclosureVersion === disclosureVersion)) return existing.promise;
    const promise = run(owner, agent, disclosureVersion);
    inFlight.set(key, { promise, disclosureVersion });
    const settled = () => { if (inFlight.get(key)?.promise === promise) inFlight.delete(key); };
    void promise.then(settled, settled);
    // Register while still in request scope; the bounded caller may return first.
    try { options.continueAfterResponse?.(async () => { await promise.catch(() => undefined); }); } catch { /* non-request callers retain bounded retry semantics */ }
    return promise;
  }

  return {
    async ensure(owner, agent, call = {}) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      let outcome: CloudSignupOutcome;
      try {
        outcome = await Promise.race([
          inFlightRun(owner, agent, call.disclosureVersion),
          new Promise<CloudSignupOutcome>(resolve => { timer = setTimeout(() => resolve({ state: "error" }), call.timeoutMs ?? DEFAULT_TIMEOUT_MS); }),
        ]);
      } catch (error) {
        outcome = { state: "error" };
        try { options.report?.("error", { reason: reasonOf(error) ?? "unexpected" }); } catch { /* diagnostics never change an outcome */ }
        return outcome;
      } finally { if (timer) clearTimeout(timer); }
      try { options.report?.(outcome.state, {}); } catch { /* diagnostics never change an outcome */ }
      const said = signupOutcome(outcome.state);
      return said ? { ...outcome, outcome: said } : outcome;
    },
  };
}
