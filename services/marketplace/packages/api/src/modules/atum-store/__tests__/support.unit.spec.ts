import {
  decidePurchaseRefund,
  parseSupportCommand,
  purchaseRefundReason,
  runSupport,
  SupportInputError,
  supportJson,
} from "../support";
import { LedgerError } from "../../proton-payment/ledger";
import { StoreHttpError } from "../service";

const buyer = "5ea7a6e0-0000-4000-8000-00000000a001",
  seller = "5ea7a6e0-0000-4000-8000-00000000d001",
  purchaseId = "5ea7a6e0-0000-4000-8000-00000000e001",
  now = new Date("2026-10-08T00:00:00Z");

const pet = (patch: Record<string, unknown> = {}) => ({
  id: purchaseId,
  principal: buyer,
  item_id: "pet/gigi",
  kind: "pet",
  state: "completed",
  amount_micro_protons: "90000000000",
  seller_principal: seller,
  created_at: "2026-10-07T04:00:00Z",
  ledger_settled: true,
  ledger_hold_id: "hold-1",
  refusal_code: null,
  reversal_reason: null,
  reversal_actor: null,
  idempotency_key: "5ea7a6e0-0000-4000-8000-00000000c001",
  medusa_order_id: "order_secret_1",
  entitlements: [{ id: "ent-1", state: "active", granted_at: "2026-10-07T04:00:01Z", consumed_at: null }],
  publications: null,
  ...patch,
});

class Ports {
  rows = new Map<string, any>([[purchaseId, pet()]]);
  reversed: Array<[string, string, string]> = [];
  refunds: any[] = [];
  reverseError: unknown = null;
  topupError: unknown = null;
  dueDays: Array<string | null> = [];
  platform = {
    lookup: async (query: string) =>
      query === "@gigi_owner" || query === buyer
        ? { found: true, principal: { id: buyer, handle: "gigi_owner" } }
        : { found: false, query },
    balances: async (principal: string) => ({ principal, available: 1 }),
    refundsDue: async (days: string | null) => {
      this.dueDays.push(days);
      return { older_than_days: Number(days ?? 7), awaiting_transfer: [], paid_after_failed_refund: [] };
    },
    topupRefund: async (input: any) => {
      if (this.topupError) throw this.topupError;
      this.refunds.push(input);
      return { ok: true, applied: input.apply, plan: { refund_vnd: 95000 } };
    },
    topupTransferred: async (input: any) => {
      if (input.bankReference === "OTHER-REF") throw Object.assign(new Error("refund_transfer_conflict"), { code: "P0001" });
      if (input.bankReference === "USED-REF") throw Object.assign(new Error("refund_bank_reference_used"), { code: "P0001" });
      return { ok: true, replayed: false, refund: { state: "transferred" } };
    },
  };
  store = {
    purchase: async (id: string) => this.rows.get(id) ?? null,
    purchasesFor: async (principal: string) => [...this.rows.values()].filter((row) => row.principal === principal),
    reverse: async (id: string, reason: string, actor: string) => {
      if (this.reverseError) throw this.reverseError;
      this.reversed.push([id, reason, actor]);
      const row = this.rows.get(id);
      Object.assign(row, { state: "reversed", reversal_reason: reason, reversal_actor: actor });
      row.entitlements = row.entitlements.map((e: any) => ({ ...e, state: "revoked" }));
      return row;
    },
  };
}

const env = (patch: Record<string, string>) => ({
  ATUM_SUPPORT_ACTION: "refund-purchase",
  ATUM_SUPPORT_PURCHASE_ID: purchaseId,
  ATUM_SUPPORT_CATEGORY: "defective",
  ATUM_SUPPORT_REQUEST_ID: "SUP-20261008-0001",
  ATUM_SUPPORT_ACTOR: "aws:user/coding-agent",
  ...patch,
});

describe("operator support commands", () => {
  it("is a dry run unless apply is exactly yes", () => {
    expect((parseSupportCommand(env({})) as any).apply).toBe(false);
    expect((parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "no" })) as any).apply).toBe(false);
    expect((parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })) as any).apply).toBe(true);
    expect(() => parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "true" }))).toThrow(SupportInputError);
  });

  it("refuses malformed or unknown input before touching anything", () => {
    const patches: Record<string, string>[] = [
      { ATUM_SUPPORT_ACTION: "delete" },
      { ATUM_SUPPORT_PURCHASE_ID: "not-a-uuid" },
      { ATUM_SUPPORT_CATEGORY: "unused" },
      { ATUM_SUPPORT_REQUEST_ID: "x" },
      { ATUM_SUPPORT_REQUEST_ID: "SUP 1; rm -rf /" },
      { ATUM_SUPPORT_ACTOR: "" },
    ];
    for (const patch of patches)
      expect(() => parseSupportCommand(env(patch))).toThrow(SupportInputError);
    expect(() =>
      parseSupportCommand({ ...env({}), ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_CATEGORY: "uncredited" }),
    ).toThrow(/received VND/);
    expect(() =>
      parseSupportCommand({
        ...env({}), ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_CATEGORY: "unused",
        ATUM_SUPPORT_ORDER_CODE: "9000000001", ATUM_SUPPORT_RECEIVED_VND: "95000",
      }),
    ).toThrow(/no received VND/);
    expect(parseSupportCommand({ ATUM_SUPPORT_ACTION: "lookup", ATUM_SUPPORT_QUERY: "@gigi_owner" })).toEqual({
      action: "lookup", query: "@gigi_owner",
    });
  });

  it("needs the incoming transfer reference for every uncredited refund, and normalises it", () => {
    const uncredited = {
      ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_CATEGORY: "uncredited", ATUM_SUPPORT_REQUEST_ID: "SUP-4",
      ATUM_SUPPORT_ACTOR: "aws:user/x", ATUM_SUPPORT_RECEIVED_VND: "95000",
    };
    // With an order code too: one transfer must be refundable once, by code or without.
    expect(() => parseSupportCommand({ ...uncredited, ATUM_SUPPORT_ORDER_CODE: "9000000001" })).toThrow(/incoming/);
    expect(() => parseSupportCommand(uncredited)).toThrow(/incoming/);
    expect(parseSupportCommand({ ...uncredited, ATUM_SUPPORT_ORDER_CODE: "9000000001",
      ATUM_SUPPORT_INCOMING_REFERENCE: "ft26280abc" })).toMatchObject({
      orderCode: "9000000001", incomingReference: "FT26280ABC", wrongAmountVnd: null,
    });
    // Separators are dropped as the platform does: ft-262.80/abc is the same transfer.
    expect(parseSupportCommand({ ...uncredited, ATUM_SUPPORT_INCOMING_REFERENCE: "ft-262.80/a:b#c_" })).toMatchObject({
      incomingReference: "FT26280ABC",
    });
    expect(() => parseSupportCommand({ ...uncredited, ATUM_SUPPORT_INCOMING_REFERENCE: "A-.-B" })).toThrow(
      /at least 3 letters or digits/,
    );
    expect(() => parseSupportCommand({
      ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_CATEGORY: "unused", ATUM_SUPPORT_ORDER_CODE: "9000000001",
      ATUM_SUPPORT_REQUEST_ID: "SUP-4", ATUM_SUPPORT_ACTOR: "aws:user/x", ATUM_SUPPORT_INCOMING_REFERENCE: "FT1234",
    })).toThrow(SupportInputError);
  });

  it("accepts a wrong-amount override only for an order-linked transfer and only repeating the amount", () => {
    const base = {
      ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_CATEGORY: "uncredited", ATUM_SUPPORT_REQUEST_ID: "SUP-5",
      ATUM_SUPPORT_ACTOR: "aws:user/x", ATUM_SUPPORT_RECEIVED_VND: "90000", ATUM_SUPPORT_INCOMING_REFERENCE: "FT5555",
    };
    expect(() => parseSupportCommand({ ...base, ATUM_SUPPORT_WRONG_AMOUNT_VND: "90000" })).toThrow(/wrong-amount/);
    expect(() => parseSupportCommand({ ...base, ATUM_SUPPORT_ORDER_CODE: "9000000001",
      ATUM_SUPPORT_WRONG_AMOUNT_VND: "900000" })).toThrow(/wrong-amount/);
    expect(parseSupportCommand({ ...base, ATUM_SUPPORT_ORDER_CODE: "9000000001",
      ATUM_SUPPORT_WRONG_AMOUNT_VND: "90000" })).toMatchObject({ receivedVnd: "90000", wrongAmountVnd: "90000" });
  });

  it("plans a pet refund that returns the Protons and revokes the pet", () => {
    const decision = decidePurchaseRefund(pet(), "defective", "SUP-1", now) as any;
    expect(decision.ok).toBe(true);
    expect(decision.plan.reason).toBe("refund:defective:SUP-1");
    expect(decision.plan.purchase.amountProtons).toBe("90000");
    expect(decision.plan.effects.join(" ")).toMatch(/Revoke the item/);
    expect(decision.plan.effects.join(" ")).toMatch(/no longer served/);
  });

  it("refuses what was never charged, and a refund under another request", () => {
    expect((decidePurchaseRefund(pet({ refusal_code: "insufficient_protons", ledger_hold_id: null }), "fault", "SUP-1", now) as any)
      .refusal).toBe("purchase_never_charged");
    expect((decidePurchaseRefund(pet({ state: "reversed", reversal_reason: "refund:fault:SUP-0" }), "fault", "SUP-1", now) as any)
      .refusal).toBe("purchase_already_refunded");
    expect((decidePurchaseRefund(pet({ state: "granted", reversal_reason: "refund:fault:SUP-0" }), "fault", "SUP-1", now) as any)
      .refusal).toBe("purchase_refund_in_progress");
    expect((decidePurchaseRefund(null, "fault", "SUP-1", now) as any).refusal).toBe("purchase_not_found");
  });

  it("resumes an unfinished refund of the same request and replays a finished one", () => {
    const reason = purchaseRefundReason("fault", "SUP-1");
    expect((decidePurchaseRefund(pet({ state: "granted", reversal_reason: reason }), "fault", "SUP-1", now) as any).resume)
      .toBe(true);
    expect((decidePurchaseRefund(pet({ state: "reversed", reversal_reason: reason }), "fault", "SUP-1", now) as any).replayed)
      .toBe(true);
  });

  it("notes that a refunded first hatch keeps its once-only price used", () => {
    const decision = decidePurchaseRefund(pet({ item_id: "pet/hatch-first" }), "fault", "SUP-1", now) as any;
    expect(decision.plan.effects.join(" ")).toMatch(/once per account/);
    expect(decision.plan.effects.join(" ")).toMatch(/hatched with it is no longer served/);
  });

  it("a dry run reverses nothing; apply reverses once with the deterministic reason", async () => {
    const ports = new Ports();
    const dry = await runSupport(parseSupportCommand(env({})), ports, now);
    expect(dry).toMatchObject({ ok: true, applied: false });
    expect(ports.reversed).toEqual([]);
    const applied = await runSupport(parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })), ports, now);
    expect(applied).toMatchObject({ ok: true, applied: true, replayed: false });
    expect(ports.reversed).toEqual([[purchaseId, "refund:defective:SUP-20261008-0001", "aws:user/coding-agent"]]);
    const again = await runSupport(parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })), ports, now);
    expect(again).toMatchObject({ ok: true, applied: true, replayed: true });
    expect(ports.reversed).toHaveLength(1);
  });

  it("turns ledger and idempotency refusals into results with what to do", async () => {
    const ports = new Ports();
    ports.reverseError = new LedgerError("ledger_insufficient_protons");
    expect(await runSupport(parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })), ports, now)).toMatchObject({
      ok: false, refusal: "ledger_insufficient_protons",
    });
    ports.reverseError = new StoreHttpError(409, "idempotency_conflict");
    expect(await runSupport(parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })), ports, now)).toMatchObject({
      ok: false, refusal: "idempotency_conflict",
    });
    ports.reverseError = new Error("connection reset");
    await expect(runSupport(parseSupportCommand(env({ ATUM_SUPPORT_APPLY: "yes" })), ports, now)).rejects.toThrow(
      "connection reset",
    );
  });

  it("passes top-up refunds through dry-run first and maps platform refusals", async () => {
    const ports = new Ports();
    const topup = {
      ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_ORDER_CODE: "9000000001",
      ATUM_SUPPORT_CATEGORY: "unused", ATUM_SUPPORT_REQUEST_ID: "SUP-2", ATUM_SUPPORT_ACTOR: "aws:user/x",
    };
    expect(await runSupport(parseSupportCommand(topup), ports, now)).toMatchObject({ applied: false });
    expect(ports.refunds[0]).toMatchObject({ orderCode: "9000000001", apply: false, receivedVnd: null, wrongAmountVnd: null });
    const conflict = await runSupport(parseSupportCommand({
      ATUM_SUPPORT_ACTION: "refund-transferred", ATUM_SUPPORT_REQUEST_ID: "SUP-2",
      ATUM_SUPPORT_BANK_REFERENCE: "OTHER-REF", ATUM_SUPPORT_ACTOR: "aws:user/x",
    }), ports, now);
    expect(conflict).toMatchObject({ ok: false, refusal: "refund_transfer_conflict" });
    const used = (await runSupport(parseSupportCommand({
      ATUM_SUPPORT_ACTION: "refund-transferred", ATUM_SUPPORT_REQUEST_ID: "SUP-2",
      ATUM_SUPPORT_BANK_REFERENCE: "USED-REF", ATUM_SUPPORT_ACTOR: "aws:user/x",
    }), ports, now)) as any;
    expect(used).toMatchObject({ ok: false, refusal: "refund_bank_reference_used" });
    expect(used.hint).toMatch(/one transfer pays one refund/);
  });

  it("explains a ledger refusal during a top-up refund as a concurrent spend, not a seller problem", async () => {
    const ports = new Ports();
    ports.topupError = Object.assign(new Error("ledger_insufficient_protons"), { code: "P0001" });
    const result = (await runSupport(parseSupportCommand({
      ATUM_SUPPORT_ACTION: "refund-topup", ATUM_SUPPORT_ORDER_CODE: "9000000001", ATUM_SUPPORT_CATEGORY: "unused",
      ATUM_SUPPORT_REQUEST_ID: "SUP-3", ATUM_SUPPORT_ACTOR: "aws:user/x", ATUM_SUPPORT_APPLY: "yes",
    }), ports, now)) as any;
    expect(result).toMatchObject({ ok: false, refusal: "ledger_insufficient_protons" });
    expect(result.hint).toMatch(/Plan the refund again/);
    expect(result.hint).not.toMatch(/seller/);
  });

  it("lists refunds awaiting their bank transfer, read-only, with an optional age in days", async () => {
    const ports = new Ports();
    expect(parseSupportCommand({ ATUM_SUPPORT_ACTION: "refunds-due" })).toEqual({ action: "refunds-due", days: null });
    expect(parseSupportCommand({ ATUM_SUPPORT_ACTION: "refunds-due", ATUM_SUPPORT_DAYS: "3" })).toEqual({
      action: "refunds-due", days: "3",
    });
    expect(() => parseSupportCommand({ ATUM_SUPPORT_ACTION: "refunds-due", ATUM_SUPPORT_DAYS: "-1" })).toThrow(
      SupportInputError,
    );
    expect(await runSupport({ action: "refunds-due", days: null }, ports, now)).toMatchObject({
      action: "refunds-due", older_than_days: 7, awaiting_transfer: [],
    });
    expect(ports.dueDays).toEqual([null]);
    expect(ports.refunds).toEqual([]);
  });

  it("looks a person up by handle or by purchase ID without keys or order IDs", async () => {
    const ports = new Ports();
    const byHandle = await runSupport({ action: "lookup", query: "@gigi_owner" }, ports, now);
    expect(byHandle).toMatchObject({ found: true, via: "platform" });
    const byPurchase = await runSupport({ action: "lookup", query: purchaseId }, ports, now);
    expect(byPurchase).toMatchObject({ found: true, via: "store_purchase" });
    const text = supportJson(byPurchase);
    expect(text).not.toMatch(/order_secret_1|idempotency|5ea7a6e0-0000-4000-8000-00000000c001|hold-1/);
    expect((await runSupport({ action: "lookup", query: "@nobody" }, ports, now)).found).toBe(false);
  });
});
