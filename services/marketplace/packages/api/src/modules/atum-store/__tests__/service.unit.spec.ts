import { AtumStoreService, StoreHttpError, deliverableOffer } from "../service";
import { ASSISTANT_INSTALL_DELIVERY, deliveryRefusal, installRefusal } from "../delivery-readiness";
import { LedgerError } from "../../proton-payment/ledger";

const principal = "5ea7a6e0-0000-4000-8000-00000000a001",
  offerId = "5ea7a6e0-0000-4000-8000-00000000b001",
  key = "5ea7a6e0-0000-4000-8000-00000000c001";
class Repo {
  rows = new Map<string, any>();
  entitlement: any;
  fail = false;
  offer = {
    offer_id: offerId,
    version: 1,
    item_id: "skill/writer",
    kind: "skill",
    price_micro_protons: "250",
    scope: "account",
    billing_interval: "one_time",
    delivery: "cloud",
    seller_id: "seller_1",
    seller_principal: "5ea7a6e0-0000-4000-8000-00000000d001",
    medusa_offer_id: "offer_1",
    medusa_variant_id: "variant_1",
  };
  async withPurchaseLock(_: string, __: string, ___: string | null, fn: any) {
    return fn();
  }
  async getOffer() {
    return this.offer;
  }
  async purchaseOffer() {
    return this.offer;
  }
  async getPurchase(_: string, k: string) {
    return this.rows.get(k) ?? null;
  }
  async pendingPurchase() { return null; }
  async pendingHatchPurchase() { return null; }
  async activeHatchCredit() { return null; }
  async hasReservedHatchCredit() { return false; }
  async getEntitlement() {
    return null;
  }
  async customerForPrincipal() {
    return "customer_1";
  }
  async updatePurchase(_: string, patch: any) {
    Object.assign([...this.rows.values()][0], patch);
  }
  async insertPurchase(input: any) {
    const current = this.rows.get(input.idempotencyKey);
    if (current) return current;
    const row = {
      id: "5ea7a6e0-0000-4000-8000-00000000e001",
      principal: input.principal,
      idempotency_key: input.idempotencyKey,
      offer_id: input.offerId,
      offer_version: input.offerVersion,
      assistant_id: input.assistantId,
      item_id: input.source?.item_id ?? input.offerId,
      kind: input.source?.kind,
      delivery: input.source?.delivery,
      billing_interval: input.source?.billing_interval,
      amount_micro_protons: input.source?.price_micro_protons ?? "0",
      seller_principal: input.source?.seller_principal,
      medusa_variant_id: input.source?.medusa_variant_id,
      transaction_id: "atum-store:test",
      refusal_code: input.refusal ?? null,
      refusal_offer: input.refusalOffer && {
        ...input.refusalOffer,
        priceMicroProtons: String(input.refusalOffer.priceMicroProtons),
      },
      state: "delivery_pending",
      ledger_settled: false,
      created_at: new Date().toISOString(),
    };
    this.rows.set(input.idempotencyKey, row);
    return row;
  }
  async getEntitlementForPurchase() {
    return this.entitlement ?? null;
  }
  async createEntitlement(input: any) {
    this.entitlement = {
      id: input.id,
      item_id: input.item_id,
      kind: input.kind,
      state: "active",
      assistant_id: input.assistant_id,
      delivery: input.delivery,
      granted_at: new Date().toISOString(),
      subscription_state: null,
    };
    return this.entitlement;
  }
  async pinProtectedRevisions() {}
  async listRecoverable() {
    return [];
  }
}
describe("hatch credit projection", () => {
  it("reads the usable credit in one query and takes no payer or entitlement lock", async () => {
    const repo: any = new Repo(),
      locks: string[] = [];
    let reads = 0;
    let credit: { entitlementId: string; itemId: string } | null = {
      entitlementId: "5ea7a6e0-0000-4000-8000-00000000f001",
      itemId: "pet/hatch",
    };
    // A catalog load must never wait on (or pin a pool connection behind) a payer lock
    // that a slow purchase or reversal holds.
    repo.withPurchaseLock = async (payer: string, _item: string, _assistant: string | null, fn: any) => {
      locks.push(`payer:${payer}`);
      return fn();
    };
    repo.withEntitlementLock = async (id: string, fn: any) => {
      locks.push(`entitlement:${id}`);
      return fn();
    };
    repo.usableHatchCredit = async () => {
      reads += 1;
      return credit;
    };
    const service = new AtumStoreService({} as any, {
      repo,
      ledger: {} as any,
      orders: { findByTransaction: async () => null, create: async () => ({ id: "order_1" }) },
      delivery: { complete: async () => true },
    });
    expect(await service.petCredit(principal)).toEqual({ credit });
    expect(locks).toEqual([]);
    expect(reads).toBe(1);
    credit = null;
    reads = 0;
    expect(await service.petCredit(principal)).toEqual({ credit: null });
    expect(locks).toEqual([]);
    expect(reads).toBe(1);
  });
});
describe("principal-native store recovery", () => {
  it("retains a reserved-credit refusal after the other device finishes without charging", async () => {
    const repo = new Repo(), calls: string[] = [];
    repo.offer.item_id = "pet/hatch";
    repo.offer.kind = "pet";
    let reserved = true;
    repo.hasReservedHatchCredit = async () => reserved;
    const service = new AtumStoreService({} as any, {
      repo,
      ledger: {
        hold: async () => (calls.push("hold"), { hold: "hold_1" }),
        settlePurchase: async () => (calls.push("settle"), {}),
        release: async () => ({}),
      },
      orders: {
        findByTransaction: async () => null,
        create: async () => (calls.push("order"), { id: "order_1" }),
      },
      delivery: { complete: async () => true },
    });
    const intent = { offerId, offerVersion: 1, idempotencyKey: key };
    expect(await service.purchase({ principal, assistantId: null }, intent))
      .toEqual({ outcome: "refused", code: "pet_credit_reserved" });
    reserved = false;
    expect(await service.purchase({ principal, assistantId: null }, intent))
      .toEqual({ outcome: "refused", code: "pet_credit_reserved" });
    expect(calls).toEqual([]);
  });
  it("holds and settles once, grants once, and replays the immutable purchase", async () => {
    const repo = new Repo(),
      calls: string[] = [];
    const service = new AtumStoreService({} as any, {
      repo,
      ledger: {
        hold: async () => (calls.push("hold"), { hold: "hold_1" }),
        settlePurchase: async () => (calls.push("settle"), {}),
        release: async () => ({}),
      },
      orders: {
        findByTransaction: async () => null,
        create: async () => (calls.push("order"), { id: "order_1" }),
      },
      delivery: { complete: async () => false },
      // Recovery is under test here; delivery readiness has its own tests below.
      offerable: async () => true,
    });
    const result = await service.purchase(
      { principal, assistantId: null },
      { offerId, offerVersion: 1, idempotencyKey: key },
    );
    expect(result).toMatchObject({
      outcome: "purchased",
      purchase: { state: "granted" },
      entitlement: { state: "active" },
    });
    await service.purchase(
      { principal, assistantId: null },
      { offerId, offerVersion: 1, idempotencyKey: key },
    );
    expect(calls).toEqual(["hold", "order", "settle"]);
  });
  it("retains an insufficient-funds refusal even if the ledger would later fund it", async () => {
    const repo = new Repo(),
      ledger = {
        hold: async () => {
          throw new LedgerError("ledger_insufficient_protons");
        },
        settlePurchase: async () => ({}),
        release: async () => ({}),
      };
    const service = new AtumStoreService({} as any, {
      repo,
      ledger,
      orders: {
        findByTransaction: async () => null,
        create: async () => ({ id: "order_1" }),
      },
      delivery: { complete: async () => false },
      offerable: async () => true,
    });
    expect(
      await service.purchase(
        { principal, assistantId: null },
        { offerId, offerVersion: 1, idempotencyKey: key },
      ),
    ).toEqual({ outcome: "refused", code: "insufficient_protons" });
    expect(
      await service.purchase(
        { principal, assistantId: null },
        { offerId, offerVersion: 1, idempotencyKey: key },
      ),
    ).toEqual({ outcome: "refused", code: "insufficient_protons" });
  });
});

describe("paid skill and agent delivery readiness", () => {
  const revision = "a".repeat(64);
  const recorded = () => {
    const calls: string[] = [];
    return {
      calls,
      ledger: {
        hold: async () => (calls.push("hold"), { hold: "hold_1" }),
        settlePurchase: async () => (calls.push("settle"), {}),
        release: async () => ({}),
      },
      orders: {
        findByTransaction: async () => null,
        create: async () => (calls.push("order"), { id: "order_1" }),
      },
    };
  };

  const paid = (kind: string, item: string, caps: string[] = []) => {
    const repo = new Repo() as any, { calls, ledger, orders } = recorded();
    const monthly = kind === "agent";
    Object.assign(ledger, { companyHireReady: async () => null });
    Object.assign(repo.offer, {
      kind, item_id: item, scope: "agent", protected_revision: revision,
      ...(monthly ? { billing_interval: "month", renewal_price_micro_protons: "39000" } : {}),
    });
    const asked: unknown[][] = [];
    repo.protectedRevisionLive = async (...args: unknown[]) => (asked.push(args), true);
    const service = new AtumStoreService({} as any, {
      repo, ledger, orders, delivery: { complete: async () => true },
      gatewayReadiness: { ready: async () => true },
    });
    const assistantId = "5ea7a6e0-0000-4000-8000-00000000f001";
    const intent = { offerId, offerVersion: 1, idempotencyKey: key, assistantId, ...(monthly ? { consentRenewal: true } : {}) };
    return { repo, calls, asked, buy: () => service.purchase({ principal, assistantId, caps }, intent as any) };
  };

  it("sells a paid skill with a live protected revision (the production check)", async () => {
    const { repo, calls, asked, buy } = paid("skill", "skill/writer");
    expect(await buy()).toMatchObject({ outcome: "purchased", entitlement: { state: "active" } });
    expect(calls).toEqual(["hold", "order", "settle"]);
    expect(asked).toEqual([["skill/writer", revision]]);
    expect([...repo.rows.values()].map((row: any) => row.refusal_code)).toEqual([null]);
  });

  it("sells a paid monthly agent with a live protected revision now that 0.18.2 delivers hires (P11)", async () => {
    // The desktop-version fence for older Macs is the Shell's (matrix-store-desktop-fence.test.ts).
    const { repo, calls, asked, buy } = paid("agent", "agent/researcher");
    expect(await buy()).toMatchObject({ outcome: "purchased", entitlement: { state: "active", kind: "agent" } });
    expect(calls).toEqual(["hold", "order", "settle"]);
    expect(asked).toEqual([["agent/researcher", revision]]);
    expect([...repo.rows.values()].map((row: any) => row.refusal_code)).toEqual([null]);
  });

  it("refuses an agent whose declared capabilities omit its schedule delivery requirement", async () => {
    const { repo, calls, buy } = paid("agent", "agent/researcher", ["skills.prefix.1"]);
    repo.offer.requires = ["agents.schedules.1"];
    expect(await buy()).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(calls).toEqual([]);
    expect([...repo.rows.values()].map((row: any) => row.refusal_code)).toEqual(["offer_unavailable"]);
  });

  it("refuses a paid agent whose revision is not live, before any hold, and the refusal replays", async () => {
    const { repo, calls, buy } = paid("agent", "agent/researcher");
    repo.protectedRevisionLive = async () => false;
    expect(await buy()).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(await buy()).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(calls).toEqual([]);
    expect(repo.entitlement).toBeUndefined();
  });

  it("refuses a paid skill whose revision is not live, before any hold", async () => {
    const { repo, calls, buy } = paid("skill", "skill/writer");
    repo.protectedRevisionLive = async () => false;
    expect(await buy()).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(calls).toEqual([]);
  });

  it("still sells a pet with the production check", async () => {
    const repo = new Repo() as any, { calls, ledger, orders } = recorded();
    Object.assign(repo.offer, { kind: "pet", item_id: "pet/gigi", delivery: "bundled" });
    repo.protectedRevisionLive = async () => { throw new Error("a pet needs no protected revision"); };
    const service = new AtumStoreService({} as any, { repo, ledger, orders, delivery: { complete: async () => true } });
    expect(await service.purchase({ principal, assistantId: null }, { offerId, offerVersion: 1, idempotencyKey: key }))
      .toMatchObject({ outcome: "purchased", entitlement: { state: "active" } });
    expect(calls).toEqual(["hold", "order", "settle"]);
  });

  it("once a kind is delivered, needs a live protected revision of the same item on a cloud offer", async () => {
    const asked: unknown[][] = [];
    let live = true;
    const check = deliverableOffer({
      protectedRevisionLive: async (...args: unknown[]) => (asked.push(args), live),
    } as any, { skill: true, agent: true }, { ready: async () => true });
    const skill = { kind: "skill", item_id: "skill/writer", delivery: "cloud", protected_revision: revision };
    expect(await check(skill)).toBe(true);
    expect(asked).toEqual([["skill/writer", revision]]);
    live = false;
    expect(await check(skill)).toBe(false);
    live = true;
    expect(await check({ ...skill, delivery: "bundled" })).toBe(false);
    expect(await check({ ...skill, kind: "app" })).toBe(false);
    expect(await check({ ...skill, kind: "agent" })).toBe(true);
    const production = deliverableOffer({ protectedRevisionLive: async () => true } as any, ASSISTANT_INSTALL_DELIVERY, { ready: async () => true });
    expect(await production(skill)).toBe(true);
    // 0.18.2 installs a hire's schedules and binds its scheduled runs (P11): assistants sell.
    expect(await production({ ...skill, kind: "agent", item_id: "agent/researcher" })).toBe(true);
    expect(await production({ ...skill, kind: "agent", item_id: "agent/researcher", delivery: "bundled" })).toBe(false);
    live = false;
    const unrevised = deliverableOffer({ protectedRevisionLive: async () => live } as any, ASSISTANT_INSTALL_DELIVERY, { ready: async () => true });
    expect(await unrevised({ ...skill, kind: "agent", item_id: "agent/researcher" })).toBe(false);
    live = true;
    const none = deliverableOffer({ protectedRevisionLive: async () => true } as any, { skill: false, agent: false }, { ready: async () => true });
    expect(await none(skill)).toBe(false);
  });

  it("durably refuses paid content before any hold when Gateway readiness is unavailable", async () => {
    const repo = new Repo() as any, { calls, ledger, orders } = recorded();
    Object.assign(repo.offer, { kind: "skill", item_id: "skill/writer", scope: "agent", protected_revision: revision });
    repo.protectedRevisionLive = async () => true;
    const service = new AtumStoreService({} as any, {
      repo, ledger, orders, delivery: { complete: async () => true },
      gatewayReadiness: { ready: async () => false },
    });
    const assistantId = "5ea7a6e0-0000-4000-8000-00000000f001";
    const intent = { offerId, offerVersion: 1, idempotencyKey: key, assistantId };
    expect(await service.purchase({ principal, assistantId }, intent)).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(await service.purchase({ principal, assistantId }, intent)).toEqual({ outcome: "refused", code: "offer_unavailable" });
    expect(calls).toEqual([]);
    expect([...repo.rows.values()].map((row: any) => row.refusal_code)).toEqual(["offer_unavailable"]);
  });

  it("states both halves of delivery and refuses unknown kinds", () => {
    const all = { skill: true, agent: true }, none = { skill: false, agent: false };
    // The released desktop delivers skill packs, and since 0.18.2 assistants too (P11).
    expect(installRefusal("skill")).toBeNull();
    expect(installRefusal("agent")).toBeNull();
    expect(installRefusal("agent", { skill: true, agent: false })).toMatch(/schedules installed on the hired assistant/);
    expect(installRefusal("pet")).toBeNull();
    expect(installRefusal("skill", none)).toMatch(/installed on the hired assistant/);
    expect(installRefusal("agent", all)).toBeNull();
    expect(deliveryRefusal("skill", { assistantInstall: ASSISTANT_INSTALL_DELIVERY, gatewayStore: false })).toMatch(/gateway in Store mode/);
    expect(deliveryRefusal("agent", { assistantInstall: all, gatewayStore: false })).toMatch(/gateway in Store mode/);
    expect(deliveryRefusal("skill", { assistantInstall: all, gatewayStore: true })).toBeNull();
    expect(deliveryRefusal("app", { assistantInstall: all, gatewayStore: true })).toMatch(/only skill, agent and pet/);
    expect(deliveryRefusal("pet", { assistantInstall: none, gatewayStore: false })).toBeNull();
    expect(Object.isFrozen(ASSISTANT_INSTALL_DELIVERY)).toBe(true);
  });
});

describe("Batch 5B closed recovery error logging", () => {
  it("logs closed error code/class without raw secrets across recoverOutstanding, syncCompanyHires, and processDueRenewals", async () => {
    const warnings: unknown[][] = [];
    const origWarn = console.warn;
    console.warn = (...args: unknown[]) => { warnings.push(args); };
    try {
      const repo: any = new Repo();
      repo.updatePurchase = async () => {};
      repo.listRecoverable = async () => [
        { id: "p-1", principal, item_id: "skill/writer", assistant_id: null, idempotency_key: "k-1" },
        { id: "p-2", principal, item_id: "skill/writer", assistant_id: null, idempotency_key: "k-2" },
        { id: "p-3", principal, item_id: "skill/writer", assistant_id: null, idempotency_key: "k-3" },
      ];
      let recoverAttempt = 0;
      repo.getPurchase = async () => {
        recoverAttempt++;
        if (recoverAttempt === 1) throw new StoreHttpError(503, "purchase_pending");
        if (recoverAttempt === 2) throw Object.assign(new TypeError("secret_token=SUPER_SECRET_BODY"), { name: "private_name" });
        throw new StoreHttpError(500, "private_code");
      };
      repo.listAgentEntitlements = async () => [
        { id: "e-1", principal, assistant_id: "a-1", purchase_id: "p-1", renew_at: new Date().toISOString(), state: "active", reversal_reason: null },
      ];
      repo.listDueRenewals = async () => [
        { id: "r-1", principal, item_id: "agent/researcher", assistant_id: "a-1" },
      ];
      repo.withEntitlementLock = async () => {
        throw "raw_non_error_secret_payload";
      };

      const service = new AtumStoreService({} as any, {
        repo,
        ledger: {
          hold: async () => ({ hold: "h" }),
          settlePurchase: async () => ({}),
          release: async () => ({}),
          companyHireReady: async () => { throw new Error("raw_ledger_secret_detail"); },
          companyHireSync: async () => ({}),
          companyHireEnabled: async () => true,
        },
        orders: { findByTransaction: async () => null, create: async () => ({ id: "o" }) },
        delivery: { complete: async () => true },
      });

      await service.recoverOutstanding();
      await service.syncCompanyHires();
      await service.processDueRenewals();

      expect(warnings).toEqual([
        ["atum_store_purchase_pending", "p-1", "purchase_pending"],
        ["atum_store_purchase_pending", "p-2", "TypeError"],
        ["atum_store_purchase_pending", "p-3", "StoreHttpError"],
        ["atum_store_company_sync_pending", "e-1", "Error"],
        ["atum_store_renewal_pending", "r-1", "unknown"],
      ]);
      const serialized = JSON.stringify(warnings);
      expect(serialized).not.toContain("SUPER_SECRET_BODY");
      expect(serialized).not.toContain("raw_ledger_secret_detail");
      expect(serialized).not.toContain("raw_non_error_secret_payload");
    } finally {
      console.warn = origWarn;
    }
  });
});
