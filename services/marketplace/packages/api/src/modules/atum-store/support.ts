/**
 * Operator support and refunds (launch ST11). Runs only as a Marketplace one-off on
 * the production host (deploy/marketplace/aws/operator.sh), never in the API.
 *
 * Policy, from the Terms of Service (effective 2026-10-07):
 *  - Store items (section 9) are final, except a defective or not-as-described item,
 *    and section 8 gives back Protons a fault on our side charged for something that
 *    did not complete. Both refunds return the Protons AND revoke the item: the same
 *    reversal the Marketplace already implements (AtumStoreService.reversePurchase),
 *    which also hides a refunded pet. There is no "refund and keep".
 *  - Top-ups (section 8) are refunded in the platform database
 *    (atum.operator_topup_refund, migration 0190); this module only passes them through.
 *
 * Every command is a dry run unless ATUM_SUPPORT_APPLY is exactly "yes", and every
 * refund is idempotent by the operator's request ID.
 */
export const PURCHASE_REFUND_CATEGORIES = ["defective", "fault"] as const;
export const TOPUP_REFUND_CATEGORIES = ["unused", "closure", "uncredited"] as const;
export type PurchaseRefundCategory = (typeof PURCHASE_REFUND_CATEGORIES)[number];
export type TopupRefundCategory = (typeof TOPUP_REFUND_CATEGORIES)[number];

export type SupportCommand =
  | { action: "lookup"; query: string }
  | { action: "refunds-due"; days: string | null }
  | {
      action: "refund-purchase";
      purchaseId: string;
      category: PurchaseRefundCategory;
      requestId: string;
      actor: string;
      apply: boolean;
    }
  | {
      action: "refund-topup";
      orderCode: string | null;
      category: TopupRefundCategory;
      requestId: string;
      actor: string;
      apply: boolean;
      receivedVnd: string | null;
      incomingReference: string | null;
      /** The explicit override for an order-linked transfer of a different amount: repeats receivedVnd. */
      wrongAmountVnd: string | null;
    }
  | {
      action: "refund-transferred";
      requestId: string;
      bankReference: string;
      actor: string;
    };

export interface PlatformPort {
  lookup(query: string): Promise<any>;
  /** Top-up refunds awaiting their bank transfer for more than `days` (default 7). */
  refundsDue(days: string | null): Promise<any>;
  balances(principal: string): Promise<any | null>;
  topupRefund(input: {
    orderCode: string | null;
    category: TopupRefundCategory;
    requestId: string;
    actor: string;
    receivedVnd: string | null;
    incomingReference: string | null;
    wrongAmountVnd: string | null;
    apply: boolean;
  }): Promise<any>;
  topupTransferred(input: { requestId: string; bankReference: string; actor: string }): Promise<any>;
}

export interface StorePort {
  /** The purchase with its entitlements, renewals and pet publications, or null. */
  purchase(id: string): Promise<any | null>;
  purchasesFor(principal: string): Promise<any[]>;
  reverse(id: string, reason: string, actor: string): Promise<any>;
}

export class SupportInputError extends Error {}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const REQUEST_ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{2,63}$/;
const ACTOR = /^[A-Za-z0-9._@:+/-]{1,128}$/;
const REFERENCE = /^[A-Za-z0-9][A-Za-z0-9._:/#-]{2,99}$/;
const ORDER_CODE = /^[0-9]{1,18}$/;
const VND = /^[1-9][0-9]{0,9}$/;
const QUERY = /^@?[A-Za-z0-9._=/:-]{1,255}$/;
const DAYS = /^[0-9]{1,3}$/;
/**
 * An incoming bank reference as the platform stores and compares it (0190): upper case,
 * without spaces or the separators - . _ : / #, so FT123, ft-123 and FT.123 are one transfer.
 */
const normalReference = (value: string | null) =>
  value === null ? null : value.trim().replace(/[-._:/#]/g, "").toUpperCase();
const NORMAL_REFERENCE = /^[A-Z0-9]{3,100}$/;
const MICRO = 1_000_000n;

function required(env: Record<string, string | undefined>, name: string, pattern: RegExp) {
  const value = env[name];
  if (!value || !pattern.test(value)) throw new SupportInputError(`${name} is missing or invalid`);
  return value;
}
function optional(env: Record<string, string | undefined>, name: string, pattern: RegExp) {
  const value = env[name];
  if (value === undefined || value === "") return null;
  if (!pattern.test(value)) throw new SupportInputError(`${name} is invalid`);
  return value;
}
function oneOf<T extends string>(env: Record<string, string | undefined>, name: string, values: readonly T[]): T {
  const value = env[name] as T;
  if (!values.includes(value)) throw new SupportInputError(`${name} must be one of ${values.join(", ")}`);
  return value;
}

/** Reads one command from the one-off's environment. Anything malformed is refused. */
export function parseSupportCommand(env: Record<string, string | undefined>): SupportCommand {
  const apply = env.ATUM_SUPPORT_APPLY === "yes";
  if (env.ATUM_SUPPORT_APPLY && !["yes", "no"].includes(env.ATUM_SUPPORT_APPLY))
    throw new SupportInputError("ATUM_SUPPORT_APPLY must be yes or no");
  switch (env.ATUM_SUPPORT_ACTION) {
    case "lookup":
      return { action: "lookup", query: required(env, "ATUM_SUPPORT_QUERY", QUERY) };
    case "refunds-due":
      return { action: "refunds-due", days: optional(env, "ATUM_SUPPORT_DAYS", DAYS) };
    case "refund-purchase":
      return {
        action: "refund-purchase",
        purchaseId: required(env, "ATUM_SUPPORT_PURCHASE_ID", UUID).toLowerCase(),
        category: oneOf(env, "ATUM_SUPPORT_CATEGORY", PURCHASE_REFUND_CATEGORIES),
        requestId: required(env, "ATUM_SUPPORT_REQUEST_ID", REQUEST_ID),
        actor: required(env, "ATUM_SUPPORT_ACTOR", ACTOR),
        apply,
      };
    case "refund-topup": {
      const category = oneOf(env, "ATUM_SUPPORT_CATEGORY", TOPUP_REFUND_CATEGORIES);
      const orderCode = optional(env, "ATUM_SUPPORT_ORDER_CODE", ORDER_CODE);
      const receivedVnd = optional(env, "ATUM_SUPPORT_RECEIVED_VND", VND);
      const incomingReference = normalReference(optional(env, "ATUM_SUPPORT_INCOMING_REFERENCE", REFERENCE));
      if (incomingReference !== null && !NORMAL_REFERENCE.test(incomingReference))
        throw new SupportInputError("ATUM_SUPPORT_INCOMING_REFERENCE needs at least 3 letters or digits");
      const wrongAmountVnd = optional(env, "ATUM_SUPPORT_WRONG_AMOUNT_VND", VND);
      // Every uncredited refund names the incoming transfer it returns, with or without
      // an order code: one transfer is then refunded once whichever ticket asks.
      if (category === "uncredited" ? !receivedVnd || !incomingReference : !orderCode || receivedVnd || incomingReference)
        throw new SupportInputError(
          category === "uncredited"
            ? "uncredited needs the received VND and the incoming transfer's bank reference (--incoming-ref)"
            : `${category} needs an order code and no received VND or incoming reference`,
        );
      if (wrongAmountVnd && (category !== "uncredited" || !orderCode || wrongAmountVnd !== receivedVnd))
        throw new SupportInputError(
          "--wrong-amount-vnd is only for an uncredited refund with an order code, and must repeat --received-vnd",
        );
      return {
        action: "refund-topup",
        orderCode,
        category,
        requestId: required(env, "ATUM_SUPPORT_REQUEST_ID", REQUEST_ID),
        actor: required(env, "ATUM_SUPPORT_ACTOR", ACTOR),
        apply,
        receivedVnd,
        incomingReference,
        wrongAmountVnd,
      };
    }
    case "refund-transferred":
      return {
        action: "refund-transferred",
        requestId: required(env, "ATUM_SUPPORT_REQUEST_ID", REQUEST_ID),
        bankReference: required(env, "ATUM_SUPPORT_BANK_REFERENCE", REFERENCE),
        actor: required(env, "ATUM_SUPPORT_ACTOR", ACTOR),
      };
    default:
      throw new SupportInputError(
        "ATUM_SUPPORT_ACTION must be lookup, refunds-due, refund-purchase, refund-topup or refund-transferred",
      );
  }
}

/** The stamped reversal reason: deterministic, so a retry of one request is a replay. */
export const purchaseRefundReason = (category: PurchaseRefundCategory, requestId: string) =>
  `refund:${category}:${requestId}`;

const protons = (micro: bigint) =>
  micro % MICRO === 0n ? `${micro / MICRO}` : `${micro / MICRO}.${(micro % MICRO).toString().padStart(6, "0")}`;

/** What a support person may see of a purchase: no keys, order IDs or pet content. */
export function purchaseSummary(row: any, now = new Date()) {
  const created = new Date(row.created_at);
  return {
    id: row.id,
    principal: row.principal,
    itemId: row.item_id,
    kind: row.kind ?? null,
    state: row.state,
    amountProtons: protons(BigInt(row.amount_micro_protons ?? 0)),
    createdAt: created.toISOString(),
    ageDays: Math.round(((now.getTime() - created.getTime()) / 86_400_000) * 10) / 10,
    ledgerSettled: Boolean(row.ledger_settled),
    refusalCode: row.refusal_code ?? null,
    refundReason: row.reversal_reason ?? null,
    refundActor: row.reversal_actor ?? null,
    entitlements: (row.entitlements ?? []).map((e: any) => ({
      id: e.id,
      state: e.state,
      grantedAt: e.granted_at ?? e.grantedAt ?? null,
      consumedAt: e.consumed_at ?? e.consumedAt ?? null,
    })),
    petPublications: (row.publications ?? []).map((p: any) => ({
      requestId: p.request_id ?? p.requestId,
      state: p.state,
    })),
  };
}

type Decision =
  | { ok: true; replayed: true; purchase: ReturnType<typeof purchaseSummary> }
  | { ok: true; replayed: false; resume: boolean; plan: Record<string, unknown> }
  | { ok: false; refusal: string; hint: string; purchase?: ReturnType<typeof purchaseSummary> };

/** Pure: whether and how one Store purchase is refunded for one operator request. */
export function decidePurchaseRefund(
  row: any | null,
  category: PurchaseRefundCategory,
  requestId: string,
  now = new Date(),
): Decision {
  if (!row)
    return {
      ok: false,
      refusal: "purchase_not_found",
      hint: "No Store purchase has this ID. Run lookup with the person's @handle to list their purchases.",
    };
  const reason = purchaseRefundReason(category, requestId);
  const purchase = purchaseSummary(row, now);
  if (row.reversal_reason && row.reversal_reason !== reason)
    return row.state === "reversed"
      ? {
          ok: false,
          refusal: "purchase_already_refunded",
          hint: `Already refunded under "${row.reversal_reason}". Nothing more to do; do not refund it twice.`,
          purchase,
        }
      : {
          ok: false,
          refusal: "purchase_refund_in_progress",
          hint: `A refund under "${row.reversal_reason}" started and did not finish. Rerun that exact request to finish it.`,
          purchase,
        };
  if (row.state === "reversed") return { ok: true, replayed: true, purchase };
  if (row.refusal_code && !row.ledger_hold_id)
    return {
      ok: false,
      refusal: "purchase_never_charged",
      hint: `This purchase was refused (${row.refusal_code}) before any Protons were held. Nothing to refund.`,
      purchase,
    };
  const amount = BigInt(row.amount_micro_protons ?? 0);
  if (amount <= 0n)
    return { ok: false, refusal: "purchase_free", hint: "This purchase cost nothing. Nothing to refund.", purchase };
  const hatch = String(row.item_id).startsWith("pet/hatch");
  const effects = [
    `Return ${protons(amount)} Protons to the buyer, into the same promo/earned/paid buckets they were paid from.`,
    "Take back the seller's 70% share and Atum's 30% commission for that purchase.",
    "Revoke the item: the entitlement becomes revoked and the purchase shows as refunded.",
    hatch
      ? "The hatch credit is revoked; a pet already hatched with it is no longer served to any device."
      : "The pet is no longer served for this person, unless it was a pre-launch gift.",
  ];
  if (row.item_id === "pet/hatch-first")
    effects.push("The first-hatch price stays used (Terms section 9: special offers are once per account).");
  if (row.state !== "completed")
    effects.push(`The purchase is unfinished (${row.state}); the refund also settles or releases its open hold.`);
  return {
    ok: true,
    replayed: false,
    resume: Boolean(row.reversal_reason),
    plan: { category, requestId, reason, purchase, effects },
  };
}

const SUPPORT_REFUSAL_HINTS: Record<string, string> = {
  refund_request_conflict:
    "This request ID was already used for a different refund. Use a new request ID, or the exact same values to see the recorded one.",
  refund_invalid:
    "The command was malformed. Check the order code, category, request ID, amounts and incoming reference (every uncredited refund needs one); --wrong-amount-vnd only when the received amount really differs from the order's.",
  refund_not_found: "No refund was recorded under this request ID. Apply the refund first.",
  refund_transfer_conflict:
    "This refund already has a different bank reference. Check the bank statement; a refund is paid once.",
  refund_bank_reference_used:
    "This outgoing bank reference is already recorded for another refund: one transfer pays one refund. Find this refund's own transfer on the bank statement; if it was never sent, send it first.",
  idempotency_conflict:
    "This purchase has a refund stamped with other values. Rerun the request that started it.",
  ledger_insufficient_protons:
    "The ledger refused: the seller's share is no longer available. Stop and reconcile seller funds; the stamped refund resumes when rerun with the same request.",
  lookup_invalid: "The lookup query or number of days was malformed.",
};

/** The same ledger refusal means something else for a top-up refund. */
const TOPUP_REFUSAL_HINTS: Record<string, string> = {
  ledger_insufficient_protons:
    "The ledger refused: the person spent Protons while the refund ran, so the plan no longer fits. Nothing moved. Plan the refund again (dry run) and apply the new plan.",
};

/** Business refusals print as a result; only unexpected failures throw. */
export function refusalFromError(error: unknown, action?: SupportCommand["action"]) {
  const code = (error as any)?.code === "P0001" ? (error as any).message : (error as any)?.code ?? (error as any)?.message;
  if (typeof code === "string" && code in SUPPORT_REFUSAL_HINTS) {
    const hint = (action === "refund-topup" && TOPUP_REFUSAL_HINTS[code]) || SUPPORT_REFUSAL_HINTS[code];
    return { ok: false, refusal: code, hint };
  }
  return null;
}

export async function runSupport(
  command: SupportCommand,
  ports: { platform: PlatformPort; store: StorePort },
  now = new Date(),
): Promise<Record<string, unknown>> {
  try {
    switch (command.action) {
      case "lookup": {
        let platform = await ports.platform.lookup(command.query);
        let via = "platform";
        if (!platform?.found && UUID.test(command.query)) {
          const row = await ports.store.purchase(command.query.toLowerCase());
          if (row) {
            platform = await ports.platform.lookup(row.principal);
            via = "store_purchase";
          }
        }
        const principal = platform?.found ? platform.principal?.id : null;
        return {
          action: command.action,
          found: Boolean(principal),
          via,
          person: platform ?? null,
          storePurchases: principal
            ? (await ports.store.purchasesFor(principal)).map((row) => purchaseSummary(row, now))
            : [],
        };
      }
      case "refunds-due":
        return { action: command.action, ...(await ports.platform.refundsDue(command.days)) };
      case "refund-purchase": {
        const row = await ports.store.purchase(command.purchaseId);
        const decision = decidePurchaseRefund(row, command.category, command.requestId, now);
        if (!decision.ok) return { action: command.action, applied: false, ...decision };
        if (decision.replayed)
          return { action: command.action, ok: true, applied: true, replayed: true, purchase: decision.purchase };
        const seller = row.seller_principal ? await ports.platform.balances(row.seller_principal) : null;
        const plan = { ...decision.plan, sellerBalances: seller };
        if (!command.apply) return { action: command.action, ok: true, applied: false, plan };
        const reversed = await ports.store.reverse(
          command.purchaseId,
          purchaseRefundReason(command.category, command.requestId),
          command.actor,
        );
        const after = await ports.store.purchase(command.purchaseId);
        return {
          action: command.action,
          ok: true,
          applied: true,
          replayed: false,
          plan,
          purchase: purchaseSummary(after ?? reversed, now),
          buyerBalances: await ports.platform.balances(row.principal),
        };
      }
      case "refund-topup":
        return {
          action: command.action,
          ...(await ports.platform.topupRefund({
            orderCode: command.orderCode,
            category: command.category,
            requestId: command.requestId,
            actor: command.actor,
            receivedVnd: command.receivedVnd,
            incomingReference: command.incomingReference,
            wrongAmountVnd: command.wrongAmountVnd,
            apply: command.apply,
          })),
        };
      case "refund-transferred":
        return {
          action: command.action,
          ...(await ports.platform.topupTransferred({
            requestId: command.requestId,
            bankReference: command.bankReference,
            actor: command.actor,
          })),
        };
      default:
        throw new SupportInputError("unknown support action");
    }
  } catch (error) {
    const refusal = refusalFromError(error, command.action);
    if (refusal) return { action: command.action, applied: false, ...refusal };
    throw error;
  }
}

/** JSON for the operator's terminal: bigint as decimal strings. */
export const supportJson = (value: unknown) =>
  JSON.stringify(value, (_key, item) => (typeof item === "bigint" ? item.toString() : item));
