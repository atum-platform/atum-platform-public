import { policyDefaultAlias, seedAgentDefinition } from "./matrix-agent-lifecycle.ts";
import { cloudOnlyStatus } from "./cloud-only.ts";
import { MatrixAuthorityError, type DomainIdentity, type MatrixAgentLifecycleDomain, type MatrixRefusalReason, type Rpc } from "./matrix-authority.ts";

/**
 * New hires, including browser hires, are provisioned on S2 with Hermes service_policy.
 * That follows the owner's cloud-only policy (rulings 2026-10-19 cloud at sign-up,
 * 2026-10-25/26 no consent walls, 2026-11-03 full power by default, 2026-11-09 cloud-only,
 * 2026-11-13 big bang), so no separate per-hire consent step exists. Capacity and preparation retry on roster
 * reads. Existing lifecycle requests resume their original controller enrollment.
 * Existing accounts without such a request require explicit runtime handover.
 */
export const AGENT_CREATE_OWNER_DEVICE = "atum-agent-create";

/**
 * `placed` the agent answers in the cloud; `pending_trust` its enrollment exists and the controller has not trusted it yet
 * (the platform finishes the switch; a client sets nothing up locally); the rest are why the agent was made Mac-run:
 * `capacity` no seat right now, `no_access` no trial or paid access, `consent_mismatch` the disclosure shown is not the
 * active one. Absent when the cloud did not apply (off, not asked, nothing to say).
 */
export type AgentPlacement = "placed" | "pending_trust" | "capacity" | "no_access" | "consent_mismatch";

export interface CloudAgentCreate {
  /** `plain` is today's creation; it runs exactly once on every path, after the cloud lifecycle (which makes the same agent). */
  create<T extends object>(owner: DomainIdentity, input: { requestId: string; displayName: string; disclosureVersion?: number; disclosureBasis?: "presented" | "service_policy"; hireConfirmed?: boolean; listingId?: string },
    plain: () => Promise<T>): Promise<T & { cloud_placement?: AgentPlacement }>;
  /** Whether any row could be an agent this flow placed and the switch is still waiting (no I/O; most owners have none). */
  waiting(rows: unknown): boolean;
  /** Switches to the cloud the non-default agents this flow placed whose enrollment the controller has trusted. True when it tried one. */
  carryForward(owner: DomainIdentity, rows: unknown, options?: { timeoutMs?: number }): Promise<boolean>;
}

const object = (value: unknown): value is Record<string, unknown> => value !== null && typeof value === "object" && !Array.isArray(value);
const DEFAULT_TIMEOUT_MS = 3000;

const waitingRows = (rows: unknown) => Array.isArray(rows)
  ? rows.filter((row): row is Record<string, unknown> => object(row) && row.status === "active"
    && row.is_default !== true && (row.answering === "local" || row.answering === "cloud") && typeof row.principal === "string")
  : [];

const placementOf = (reason: MatrixRefusalReason | string | undefined): AgentPlacement | undefined =>
  reason === "capacity_unavailable" ? "capacity" : reason === "entitlement_required" ? "no_access"
    : reason === "consent_required" ? "consent_mismatch" : undefined;

/** A pending or finished placement from a lifecycle snapshot: the switch is the only thing that says "placed". */
const placementOfSnapshot = (snapshot: unknown): AgentPlacement =>
  object(snapshot) && object(snapshot.assistant) && snapshot.assistant.answering === "cloud" ? "placed" : "pending_trust";

/** A refusal that means "Mac-run": a closed reason from the lifecycle, or its stricter name check (the database decides names). */
const isRefusal = (error: unknown): error is MatrixAuthorityError =>
  error instanceof MatrixAuthorityError && (error.status === 400 || error.reason !== undefined);

export function cloudAgentCreate(rpc: Rpc, lifecycle: MatrixAgentLifecycleDomain, options: {
  enabled(): boolean;
  hermes?(owner: DomainIdentity, agent: string): Promise<"cloud" | "preparing" | "capacity" | "existing_account">;
  report?(event: "placed" | "pending_trust" | "refused" | "skipped", fields: Readonly<Record<string, string | number>>): void;
}): CloudAgentCreate {
  const report = (event: Parameters<NonNullable<typeof options.report>>[0], fields: Readonly<Record<string, string | number>> = {}) => {
    try { options.report?.(event, fields); } catch { /* diagnostics never change an outcome */ }
  };

  /** The lifecycle row of this request, when an earlier attempt made one. Only "no such row" is an answer; any other error stands. */
  async function earlier(owner: DomainIdentity, requestId: string): Promise<boolean> {
    try {
      await rpc("mobile_agent_lifecycle_resume", { p_owner: owner.principal, p_request: requestId });
      return true;
    } catch (error) {
      if (error instanceof MatrixAuthorityError && error.status === 404) return false;
      throw error;
    }
  }

  /** The placement to report, or throws a refusal (Mac-run) / an error that must not become a Mac-run agent. */
  async function place(owner: DomainIdentity, input: { requestId: string; displayName: string; disclosureVersion?: number; disclosureBasis?: "presented" | "service_policy"; hireConfirmed?: boolean; listingId?: string }, cloudOnly = false): Promise<AgentPlacement> {
    // Two concurrent POSTs with one requestId are serialized in the database: 0233's lifecycle row is keyed
    // (owner, request) and every lifecycle function takes the same per-owner advisory lock, so one begins and the other resumes.
    if (await earlier(owner, input.requestId)) {
      // Repeats everything that is missing (agent, definition, enrollment, binding, switch); nothing twice.
      return placementOfSnapshot(await lifecycle.operation(owner, { operation: "resume", requestId: input.requestId }));
    }
    const capability = await lifecycle.capability(owner);
    if (!object(capability) || capability.available !== true && !(cloudOnly && capability.reason === "capacity_unavailable")) {
      const reason = object(capability) && typeof capability.reason === "string" ? capability.reason : undefined;
      throw new MatrixAuthorityError(503, undefined, undefined, undefined, (reason ?? "unavailable") as MatrixRefusalReason);
    }
    if (capability.disclosureVersion !== input.disclosureVersion) {
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "consent_required");
    }
    return placementOfSnapshot(await lifecycle.operation(owner, {
      operation: "begin", requestId: input.requestId, displayName: input.displayName,
      ownerDevice: AGENT_CREATE_OWNER_DEVICE, disclosureVersion: input.disclosureVersion,
      ...(input.disclosureBasis ? { disclosureBasis: input.disclosureBasis } : {}),
      ...(input.hireConfirmed === undefined ? {} : { hireConfirmed: input.hireConfirmed }),
    }));
  }

  return {
    async create(owner, input, plain) {
      // Open listings promise a native cloud agent; never sell a local/legacy fallback.
      if (input.listingId && (!options.enabled() || !options.hermes)) throw new MatrixAuthorityError(503);
      if (!options.enabled()) { report("skipped", { why: "disabled" }); return plain(); }
      if (options.hermes) {
        // Identity, name, seat and request-id authority stay in the existing creator.
        const agent = await plain();
        const principal = (agent as Record<string, unknown>).principal;
        if (typeof principal !== "string") throw new MatrixAuthorityError(503);
        const eligible: any = await rpc("cloud_signup_eligible", { p_owner: owner.principal, p_agent: principal });
        if (eligible?.eligible === true) await seedAgentDefinition(rpc, owner.principal, {
          assistantId: eligible.assistantId, agentPrincipal: principal,
          modelAlias: await policyDefaultAlias(rpc, owner.principal, principal), persona: true });
        const state = await options.hermes(owner, principal);
        if (input.listingId && state === "existing_account") throw new MatrixAuthorityError(503);
        if (state === "existing_account" && !await earlier(owner, input.requestId)) return agent;
        if (state !== "existing_account") {
          const placement = state === "cloud" ? "placed" : state === "capacity" ? "capacity" : "pending_trust";
          return { ...agent, cloud_placement: placement };
        }
      }
      const policy = await cloudOnlyStatus(rpc);
      if (input.disclosureVersion === undefined && !policy.enabled) return plain();
      if (input.disclosureVersion === undefined) {
        if (!Number.isSafeInteger(policy.disclosureVersion)) throw new MatrixAuthorityError(503);
        input = { ...input, disclosureVersion: policy.disclosureVersion!, disclosureBasis: "service_policy" };
      }
      let placement: AgentPlacement | undefined;
      try {
        placement = await place(owner, input, policy.enabled);
      } catch (error) {
        if (!isRefusal(error)) throw error;
        placement = placementOf(error.reason);
        report("refused", { reason: error.reason ?? `status_${error.status}` });
      }
      if (placement === "placed" || placement === "pending_trust") report(placement);
      // Today's creation, unchanged: after the lifecycle it replays the bound agent by the same request.
      const agent = await plain();
      if (policy.enabled) {
        const principal = (agent as Record<string, unknown>).principal;
        if (typeof principal !== "string") throw new MatrixAuthorityError(503);
        await rpc("agent_home_owner_snapshot", { p_owner: owner.principal, p_agent: principal });
      }
      return placement ? { ...agent, cloud_placement: placement } : agent;
    },

    waiting: rows => options.enabled() && waitingRows(rows).length > 0,

    async carryForward(owner, rows, call = {}) {
      let waiting = waitingRows(rows);
      if (!options.enabled() || waiting.length === 0) return false;
      let timer: ReturnType<typeof setTimeout> | undefined;
      // When the timeout wins, the switch below keeps running detached; it is idempotent (p_expected: local),
      // so the next roster read simply retries whatever did not finish.
      try {
        return await Promise.race([
          (async () => {
            if (options.hermes) {
              const legacy: Array<Record<string, unknown>> = [];
              for (let i = 0; i < waiting.length; i += 4) {
                const chunk = waiting.slice(i, i + 4);
                const statuses = await Promise.all(chunk.map(async (row) => {
                  const eligible: any = await rpc("cloud_signup_eligible", { p_owner: owner.principal, p_agent: row.principal });
                  if (eligible?.eligible === true) await seedAgentDefinition(rpc, owner.principal, {
                    assistantId: eligible.assistantId, agentPrincipal: row.principal as string,
                    modelAlias: await policyDefaultAlias(rpc, owner.principal, row.principal as string), persona: true });
                  return await options.hermes!(owner, row.principal as string);
                }));
                for (let j = 0; j < chunk.length; j++) {
                  if (statuses[j] === "existing_account") legacy.push(chunk[j]!);
                }
              }
              if (legacy.length === 0) return true;
              waiting = legacy;
            }
            const policy = await cloudOnlyStatus(rpc);
            if (policy.enabled) {
              const pending = await rpc("agent_home_cloud_only_pending", { p_owner: owner.principal });
              if (!Array.isArray(pending)) throw new MatrixAuthorityError(503);
              const resumeIds = pending
                .filter((row): row is Record<string, unknown> & { requestId: string } => object(row) && typeof row.requestId === "string")
                .map(row => row.requestId);
              for (let i = 0; i < resumeIds.length; i += 4) {
                await Promise.all(resumeIds.slice(i, i + 4).map(requestId =>
                  lifecycle.operation(owner, { operation: "resume", requestId })));
              }
            }
            if (!policy.enabled && !waiting.some(row => row.answering === "local")) return false;
            const listed = await rpc("cloud_enrollments_list", { p_owner: owner.principal });
            const enrollments = object(listed) && Array.isArray(listed.enrollments) ? listed.enrollments.filter(object) : [];
            const readyRows = waiting.filter(row => (policy.enabled || row.answering === "local")
              && enrollments.some(item => item.kind === "cloud" && item.agentPrincipal === row.principal
                && item.ownerDevice === AGENT_CREATE_OWNER_DEVICE && item.state === "active" && item.trust === "trusted"));
            const tried = readyRows.length > 0;
            for (let i = 0; i < readyRows.length; i += 4) {
              await Promise.all(readyRows.slice(i, i + 4).map(async (row) => {
                // Already cloud (a concurrent read, or the owner's own switch) is the goal state: either way the next read tells.
                try {
                  await rpc("matrix_agent_set_answering_mode", { p_owner: owner.principal, p_agent: row.principal, p_mode: "cloud", p_expected: "local" });
                } catch { /* the next read re-checks */ }
              }));
            }
            return tried;
          })(),
          new Promise<boolean>(resolve => { timer = setTimeout(() => resolve(false), call.timeoutMs ?? DEFAULT_TIMEOUT_MS); }),
        ]);
      } catch { return false; } finally { if (timer) clearTimeout(timer); }
    },
  };
}
