import {
  MANAGED_RECALL_LIMITS,
  ManagedRecallRequestSchema,
  parseManagedRecallResponse,
  type ManagedRecallErrorResponse,
  type ManagedRecallRequest,
  type ManagedRecallResponse,
} from "@atum/protocol";

/** Leave transport time inside the app's fixed 800 ms end-to-end budget. */
export const MANAGED_RECALL_SERVER_BUDGET_MS = 750;

export interface ManagedRecallOwner {
  issuer: string;
  principal: string;
}

export interface ManagedRecallBrainContext {
  principal: string;
  kind: "agent";
  agentPrincipal: string;
  audience: ManagedRecallRequest["audience"];
}

/**
 * The private control-plane seam. Resolves an exact account and consults durable
 * Off/Forget state before lazy startup and again before returning evidence.
 * There is deliberately no default-on resolver, database URL, or brain token.
 */
export interface ManagedRecallAccountPort {
  principal: string;
  recallAllowed: boolean;
  retrieve(
    context: ManagedRecallBrainContext,
    request: ManagedRecallRequest,
    signal: AbortSignal,
  ): Promise<unknown>;
}

export type ResolveManagedRecallAccount = (
  principal: string,
  signal: AbortSignal,
) => Promise<ManagedRecallAccountPort | null>;

export interface ManagedRecallAnswer {
  status: 200 | 400 | 503;
  body: ManagedRecallResponse | ManagedRecallErrorResponse;
}

export type MatrixRecallDomain = (
  owner: ManagedRecallOwner,
  agentPrincipal: string,
  input: unknown,
  context: { route: "native" | "cloud"; signal?: AbortSignal },
) => Promise<ManagedRecallAnswer>;

class RecallDeadlineError extends Error {}

function deadline(signal: AbortSignal): Promise<never> {
  return new Promise((_, reject) => {
    const fail = () => reject(new RecallDeadlineError("managed_recall_deadline"));
    if (signal.aborted) fail();
    else signal.addEventListener("abort", fail, { once: true });
  });
}

export function managedRecall(options: {
  resolveAccount: ResolveManagedRecallAccount;
  /** Focused tests may shorten this; production is clamped to the 800 ms contract. */
  budgetMs?: number;
}): MatrixRecallDomain {
  const requestedBudget = options.budgetMs ?? MANAGED_RECALL_SERVER_BUDGET_MS;
  const budgetMs = Number.isFinite(requestedBudget) && requestedBudget > 0
    ? Math.min(requestedBudget, MANAGED_RECALL_LIMITS.totalBudgetMs)
    : MANAGED_RECALL_SERVER_BUDGET_MS;

  return async (owner, agentPrincipal, input, context) => {
    const parsed = ManagedRecallRequestSchema.safeParse(input);
    if (!parsed.success) return { status: 400, body: { error: "invalid" } };
    const request = parsed.data;
    // The native owner route and cloud executor route derive this before the
    // domain call. A payload value can confirm that binding, never select it.
    if (request.agentPrincipal !== agentPrincipal) {
      return { status: 503, body: { error: "unavailable" } };
    }

    const controller = new AbortController();
    const cancel = () => controller.abort();
    if (context.signal?.aborted) cancel();
    else context.signal?.addEventListener("abort", cancel, { once: true });
    const timer = setTimeout(() => controller.abort(), budgetMs);
    try {
      const account = await Promise.race([
        options.resolveAccount(owner.principal, controller.signal),
        deadline(controller.signal),
      ]);
      // A resolver is not authority merely because it returned an object: bind
      // the selected process back to the MAS/controller-derived principal.
      if (!account || account.principal !== owner.principal || account.recallAllowed !== true) {
        return { status: 503, body: { error: "unavailable" } };
      }
      const brainContext: ManagedRecallBrainContext = {
        principal: owner.principal,
        kind: "agent",
        agentPrincipal,
        audience: structuredClone(request.audience),
      };
      const result = await Promise.race([
        account.retrieve(brainContext, structuredClone(request), controller.signal),
        deadline(controller.signal),
      ]);
      if (controller.signal.aborted) return { status: 503, body: { error: "unavailable" } };
      try {
        return { status: 200, body: parseManagedRecallResponse(result, request) };
      } catch {
        return { status: 503, body: { error: "unavailable" } };
      }
    } catch {
      return { status: 503, body: { error: "unavailable" } };
    } finally {
      clearTimeout(timer);
      context.signal?.removeEventListener("abort", cancel);
    }
  };
}
