import { z } from "zod";
import { revokeMasSessionIdempotent } from "./hermes-signup.ts";
import { masFailureOf, transportKind } from "./mas-transport.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const claimSchema = z.strictObject({
  schemaVersion: z.literal(1),
  items: z.array(z.strictObject({
    agent: z.guid(),
    reason: z.enum(["audience_off", "agent_inactive", "company_retired", "pair_retired"]).nullable(),
    revoke: z.array(z.string().regex(/^[A-Za-z0-9]{1,255}$/u)).min(1).max(64)
      .refine(ids => new Set(ids).size === ids.length),
  })).max(32),
  next: z.guid().nullable(),
  busy: z.int().nonnegative(),
});
const ackSchema = z.strictObject({ schemaVersion: z.literal(1), revoked: z.literal(true) });

export function parseWithdrawalClaim(raw: unknown, pageLimit = 16) {
  const claim = claimSchema.safeParse(raw);
  return claim.success && claim.data.items.length <= pageLimit ? claim.data : null;
}

// MasTransientError is internal to matrix-authority. Use the public transport
// diagnostic to distinguish retryable failures from malformed MAS responses.
function isTransient(error: unknown) {
  const kind = masFailureOf(error)?.kind;
  return transportKind(error) === "timeout" || (kind !== undefined &&
    /^(timeout|connect|network|http_(401|403|408|429|5\d\d))$/u.test(kind));
}

export async function companyS2SessionWithdrawal({
  rpc, mas, now = Date.now, deadlineMs = 40_000, pageLimit = 16,
}: { rpc: Rpc; mas: MasAuthority; now?: () => number; deadlineMs?: number; pageLimit?: number }) {
  if (typeof mas.session !== "function" || typeof mas.personalSessionStatus !== "function") {
    throw new Error("s2_withdrawal_not_configured");
  }
  const deadline = now() + deadlineMs;
  const result = {
    busy: 0, revoked: 0, unconfirmed: 0, unknownSession: 0, transient: 0, failed: 0,
    ackFailed: 0, ackRefused: 0, circuitOpen: false, deadline: false,
  };
  let after: string | null = null;
  let consecutiveTransient = 0;
  do {
    if (now() >= deadline) return { ...result, deadline: true };
    const claim = parseWithdrawalClaim(await rpc("company_s2_session_withdrawal_claim", {
      p_after: after, p_limit: pageLimit,
    }), pageLimit);
    if (!claim || (after && claim.next && claim.next <= after)) throw new Error("s2_withdrawal_claim_invalid");
    result.busy += claim.busy;
    type SingleOutcome = "revoked" | "unconfirmed" | "unknownSession" | "transient" | "failed" | "ackFailed" | "ackRefused";
    const processOne = async (agentId: string, id: string): Promise<SingleOutcome> => {
      try {
        await revokeMasSessionIdempotent(mas, id);
        const status = await mas.personalSessionStatus!(id);
        if (status !== "revoked") return "unconfirmed";
      } catch (error) {
        if (isTransient(error)) return "transient";
        if (error instanceof MatrixAuthorityError && error.reason === "binding_invalid") return "unknownSession";
        return "failed";
      }
      // A lost ack is safe to repeat on the next tick. Never retry the write here.
      try {
        const ack = await rpc("company_s2_session_revoked", { p_agent: agentId, p_session_id: id });
        return ackSchema.safeParse(ack).success ? "revoked" : "ackRefused";
      } catch {
        return "ackFailed";
      }
    };
    const applyOutcome = (outcome: SingleOutcome): boolean => {
      if (outcome === "transient") {
        result.transient++;
        return ++consecutiveTransient >= 3;
      }
      consecutiveTransient = 0;
      result[outcome]++;
      return false;
    };

    let idx = 0;
    while (idx < claim.items.length) {
      if (now() >= deadline) return { ...result, deadline: true };
      const first = claim.items[idx]!;
      // Parallelize across distinct single-session agents up to the remaining circuit-breaker budget
      // (<= 3 - consecutiveTransient), so a wave can never exceed 3 consecutive transient errors.
      const budget = Math.max(1, 3 - consecutiveTransient);
      if (first.revoke.length === 1 && budget > 1 && idx + 1 < claim.items.length && claim.items[idx + 1]!.revoke.length === 1) {
        const wave: Array<{ agent: string; revoke: readonly string[] }> = [];
        while (idx < claim.items.length && wave.length < budget && claim.items[idx]!.revoke.length === 1) {
          wave.push(claim.items[idx++]!);
        }
        const outcomes = await Promise.all(wave.map((item) => processOne(item.agent, item.revoke[0]!)));
        for (const outcome of outcomes) {
          if (applyOutcome(outcome)) return { ...result, circuitOpen: true };
        }
        continue;
      }
      idx++;
      for (const id of first.revoke) {
        if (now() >= deadline) return { ...result, deadline: true };
        if (applyOutcome(await processOne(first.agent, id))) {
          return { ...result, circuitOpen: true };
        }
      }
    }
    after = claim.next;
  } while (after);
  return result;
}
