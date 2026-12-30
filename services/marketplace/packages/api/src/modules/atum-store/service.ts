import { randomUUID } from "node:crypto";
import { MedusaError, Modules } from "@medusajs/framework/utils";
import { MercurModules } from "@mercurjs/types";
import { createOrderWorkflow } from "@medusajs/medusa/core-flows";
import {
  LedgerError,
  protonLedger,
  protonReversalLedger,
  type ProtonLedger,
} from "../proton-payment/ledger";
import {
  AtumStoreRepository,
  offer,
  purchase,
  type OfferableCheck,
} from "./repository";
import type {
  PurchaseIntent,
  StoreAssertion,
  StoreResult,
} from "./types";
import { ASSISTANT_INSTALL_DELIVERY, installRefusal, type InstallReadiness } from "./delivery-readiness";
import { SignedGatewayReadiness, type GatewayReadiness } from "./gateway-readiness";
import { assistantPaidContent } from "./paid-content";
import { satisfiesStoreRequirements } from "./capabilities";

export const ATUM_STORE_MODULE = "atumStore";

const petPublication = (row: any) => ({
  requestId: row.request_id,
  creditEntitlementId: row.credit_entitlement_id,
  sha256: row.sha256,
  displayName: row.display_name,
  description: row.description,
  state: row.state,
});

interface OrderPort {
  create(input: any): Promise<{ id: string }>;
  findByTransaction(transactionId: string): Promise<{ id: string } | null>;
  ensureSellerLink?(orderId: string, sellerId: string): Promise<void>;
}
interface DeliveryPort {
  complete(purchase: any): Promise<boolean>;
}
/**
 * The production check: pets as before; a paid skill or agent only when the released desktop
 * delivers that kind (delivery-readiness.ts, per kind) and its cloud offer names a live,
 * reviewed protected revision of the same item. `assistantInstall` is a parameter for tests only.
 */
export function deliverableOffer(
  repo: Pick<AtumStoreRepository, "protectedRevisionLive">,
  assistantInstall: InstallReadiness = ASSISTANT_INSTALL_DELIVERY,
  gatewayReadiness: GatewayReadiness = new SignedGatewayReadiness(),
): OfferableCheck {
  return async (offer) => {
    if (offer?.kind === "pet") return true;
    if (installRefusal(offer?.kind, assistantInstall) !== null || offer?.delivery !== "cloud")
      return false;
    const revisionLive = typeof offer.protected_revision_live === "boolean"
      ? offer.protected_revision_live
      : await repo.protectedRevisionLive(offer.item_id, offer.protected_revision);
    return revisionLive && (await gatewayReadiness.ready());
  };
}

class MedusaOrderPort implements OrderPort {
  constructor(readonly container: any) {}
  async findByTransaction(transactionId: string) {
    const query = this.container.resolve("query");
    const { data } = await query.graph({
      entity: "order",
      fields: ["id"],
      filters: { metadata: { atum_store_transaction_id: transactionId } },
    });
    return data[0] ?? null;
  }
  async create(input: any) {
    const result = await createOrderWorkflow(this.container).run({
      input,
      context: { transactionId: input.metadata.atum_store_transaction_id },
    } as any);

    return result.result;
  }
  async ensureSellerLink(orderId: string, sellerId: string) {
    const { data } = await this.container.resolve("query").graph({
      entity: "order", fields: ["id", "seller.id"], filters: { id: orderId },
    });
    const existing = data[0]?.seller?.id;
    if (existing) {
      if (existing !== sellerId) throw new Error("atum_store_seller_binding_denied");
      return;
    }
    await this.container.resolve("link").create({
      [Modules.ORDER]: { order_id: orderId },
      [MercurModules.SELLER]: { seller_id: sellerId },
    });
  }

}

// Error.name is writable and adapter error codes can carry arbitrary text.
function recoveryErrorCode(error: unknown): string {
  if (error instanceof StoreHttpError) {
    const code = error.code;
    return ["purchase_pending", "idempotency_conflict", "not_found", "forbidden", "invalid_request"].includes(code)
      ? code : "StoreHttpError";
  }
  if (error instanceof TypeError) return "TypeError";
  return error instanceof Error ? "Error" : "unknown";
}

/**
 * Durable recovery coordinator. The repository stores every effect boundary;
 * ledger and order calls are keyed from the immutable facade purchase UUID.
 */
export class AtumStoreService {
  private readonly repo: AtumStoreRepository;
  private ledger?: ProtonLedger;
  private readonly reversalLedger?: ProtonLedger;
  private readonly orders: OrderPort;
  private readonly delivery: DeliveryPort;
  private readonly offerable: OfferableCheck;
  constructor(container: any, options: any = {}) {
    this.repo = options.repo ?? new AtumStoreRepository(options.databaseUrl);
    this.ledger = options.ledger;
    this.reversalLedger = options.reversalLedger ?? options.ledger;
    this.orders = options.orders ?? new MedusaOrderPort(container);
    // A cloud entitlement is the server-side custody handoff. Its protected body
    // remains in the private revision table and is never part of a DTO.
    this.delivery = options.delivery ?? {
      complete: async (purchase) => this.repo.petDeliveryReady(purchase.id),
    };
    // A paid skill or agent is sold only when it can be delivered (delivery-readiness.ts):
    // the assistant installer exists and the offer's reviewed protected revision is live.
    // Defence in depth behind the publication checks; pets are delivered as before.
    this.offerable = options.offerable ?? deliverableOffer(
      this.repo,
      ASSISTANT_INSTALL_DELIVERY,
      options.gatewayReadiness,
    );
  }
  forRequest(container: any) {
    return new AtumStoreService(container, {
      repo: this.repo,
      ledger: this.ledger,
      reversalLedger: this.reversalLedger,
      delivery: this.delivery,
      offerable: this.offerable,
    });
  }
  async catalog(principal: string, caps: readonly string[] = []) {
    const offerable = caps.includes("store.ownership.1") ? this.offerable : undefined;
    return { items: await this.repo.listItems(principal, offerable) };
  }
  async entitlements(principal: string) {
    return { entitlements: await this.repo.listEntitlements(principal) };
  }
  async paidContent(identity: StoreAssertion) {
    if (!identity.assistantId) throw new StoreHttpError(403, "forbidden");
    return { hasPaidContent: await assistantPaidContent(this.repo.pool, identity.principal, identity.assistantId) };
  }
  async purchases(principal: string) {
    return { purchases: await this.repo.listPurchases(principal) };
  }
  async petAssets(principal: string) {
    return { assets: await this.repo.petAssets(principal) };
  }
  /** The usable hatch credit, as one query (one snapshot).  It takes no advisory lock on
   * purpose: every catalog load calls it, and a blocking payer lock here would pin one of
   * the Store's six pool connections for as long as a slow purchase or reversal holds that
   * payer, so a handful of catalog loads could stall the whole Store.  No lock is needed:
   * replacement is one UPDATE, finish is one transaction, a reversal stamps
   * `reversal_reason` first, and the Shell uses the answer after any lock would be released
   * anyway.  The Shell passes it to SQL (0193) to fund draft rounds outside the free caps. */
  async petCredit(principal: string) {
    return { credit: await this.repo.usableHatchCredit(principal) };
  }
  async beginPetPublication(
    principal: string,
    input: {
      requestId: string;
      creditEntitlementId: string;
      sha256: string;
      displayName: string;
      description: string;
    },
  ) {
    return this.repo.withPurchaseLock(principal, "pet/hatch", null, () =>
      this.repo.withEntitlementLock(input.creditEntitlementId, async () => {
      try {
        const publication = await this.repo.beginPetPublication({ principal, ...input });
        if (!publication) throw new StoreHttpError(404, "not_found");
        return petPublication(publication);
      } catch (error) {
        if (error instanceof StoreHttpError) throw error;
        if (
          error instanceof Error &&
          ["pet_publication_replay_conflict", "pet_credit_reserved"].includes(error.message)
        )
          throw new StoreHttpError(409, error.message);
        throw error;
      }
    }));
  }
  async finishPetPublication(principal: string, requestId: string) {
    const probe = await this.repo.petPublicationForRequest(principal, requestId);
    if (!probe) throw new StoreHttpError(404, "not_found");
    return this.repo.withPurchaseLock(principal, "pet/hatch", null, () =>
      this.repo.withEntitlementLock(probe.credit_entitlement_id, async () => {
      const publication = await this.repo.finishPetPublication(principal, requestId);
      if (!publication) throw new StoreHttpError(404, "not_found");
      return petPublication(publication);
    }));
  }
  async findPurchase(principal: string, id: string) {
    const row = await this.repo.getPurchaseById(principal, id);
    if (!row) return null;
    if (row.state === "completed" || row.state === "reversed")
      return this.resultFor(row);
    return this.repo.withPurchaseLock(
      principal,
      row.item_id,
      row.assistant_id,
      async () => this.recover(await this.repo.getPurchaseById(principal, id)),
    );
  }
  async purchaseByKey(principal: string, key: string) {
    const row = await this.repo.getPurchase(principal, key);
    if (!row) return { result: null };
    return this.repo.withPurchaseLock(principal, row.item_id, row.assistant_id, async () => ({
      offerId: row.offer_id, offerVersion: Number(row.offer_version), assistantId: row.assistant_id,
      amountMicroProtons: BigInt(row.amount_micro_protons),
      result: await this.recover(await this.repo.getPurchase(principal, key)),
    }));
  }
  async cancel(principal: string, id: string) {
    const value = await this.repo.withEntitlementLock(id, () =>
      this.repo.cancelEntitlement(principal, id),
    );
    if (!value) throw new StoreHttpError(404, "not_found");
    return value;
  }
  async createTask(
    identity: StoreAssertion,
    input: { assistantId: string; conversationId: string },
  ) {
    if (identity.assistantId !== input.assistantId)
      throw new StoreHttpError(403, "forbidden");
    return this.repo.createTask(
      identity.principal,
      input.assistantId,
      input.conversationId,
    );
  }
  async pinProtected(
    identity: StoreAssertion,
    input: { taskId: string; assistantId: string; conversationId: string },
  ) {
    if (identity.assistantId !== input.assistantId)
      throw new StoreHttpError(403, "forbidden");
    try {
      return await this.repo.resolveProtected(identity.principal, input.assistantId, input.conversationId, input.taskId);
    } catch (error) {
      if (error instanceof Error && ["protected_task_denied", "protected_access_denied", "protected_prefix_too_large", "protected_context_changed"].includes(error.message))
        throw new StoreHttpError(403, error.message);
      throw error;
    }
  }
  async purchase(
    assertion: StoreAssertion,
    intent: PurchaseIntent,
  ): Promise<StoreResult> {
    const assistantId = intent.assistantId ?? null;
    return this.repo.withPurchaseLock(
      assertion.principal,
      intent.offerId,
      assistantId,
      async () => {
        const current = await this.repo.purchaseOffer(
          assertion.principal,
          intent.offerId,
        );
        const replay = await this.repo.getPurchase(
          assertion.principal,
          intent.idempotencyKey,
        );
        if (replay) {
          if (
            replay.offer_id !== intent.offerId ||
            Number(replay.offer_version) !== intent.offerVersion ||
            replay.assistant_id !== assistantId
          )
            throw new StoreHttpError(409, "idempotency_conflict");
          return this.recover(replay);
        }
        if (!current)
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              refusal: "offer_unavailable",
            }),
          );
        // Refused before any hold, order or grant: nothing is charged for an offer whose
        // delivery path does not exist. Durable, so a replay of this key stays refused.
        if (!satisfiesStoreRequirements(current.requires, assertion.caps) || !(await this.offerable(current)))
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              source: current,
              refusal: "offer_unavailable",
            }),
          );
        if (current.scope === "account" && assistantId)
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              source: current,
              refusal: "forbidden",
            }),
          );
        if (
          current.scope === "agent" &&
          (!assistantId || assertion.assistantId !== assistantId)
        )
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              source: current,
              refusal: "forbidden",
            }),
          );
        if (Number(current.version) !== intent.offerVersion)
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              source: current,
              refusal: "offer_changed",
              refusalOffer: offer(current),
            }),
          );
        if (
          current.billing_interval === "month" &&
          (intent.consentRenewal !== true ||
            !current.renewal_price_micro_protons)
        )
          return this.resultFor(
            await this.repo.insertPurchase({
              principal: assertion.principal,
              idempotencyKey: intent.idempotencyKey,
              offerId: intent.offerId,
              offerVersion: intent.offerVersion,
              assistantId,
              source: current,
              refusal: "forbidden",
            }),
          );
        // The original immutable purchase key above still replays its credit.
        // A new purchase while another artwork holds that credit is a durable
        // refusal, so finishing the other request cannot silently fund this one.
        if (current.item_id.startsWith("pet/hatch") &&
            await this.repo.hasReservedHatchCredit(assertion.principal))
          return this.resultFor(await this.repo.insertPurchase({
            principal: assertion.principal,
            idempotencyKey: intent.idempotencyKey,
            offerId: intent.offerId,
            offerVersion: intent.offerVersion,
            assistantId,
            source: current,
            refusal: "pet_credit_reserved",
          }));
        const owned = current.item_id.startsWith("pet/hatch")
          ? await this.repo.activeHatchCredit(assertion.principal)
          : await this.repo.getEntitlement(
          assertion.principal,
          current.item_id,
          assistantId,
          );
        if (owned)
          return {
            outcome: "already_owned",
            purchase: null,
            entitlement: owned,
          };
        const pending = current.item_id.startsWith("pet/hatch")
          ? await this.repo.pendingHatchPurchase(assertion.principal)
          : await this.repo.pendingPurchase(assertion.principal, current.item_id, assistantId);
        if (pending) {
          const recovered = await this.recover(pending);
          if (recovered.outcome === "purchased" && recovered.entitlement)
            return { outcome: "already_owned", purchase: null, entitlement: recovered.entitlement };
          if (current.kind === "agent" && recovered.outcome === "purchased")
            return { ...recovered, outcome: "already_owned", pending: true };
          throw new StoreHttpError(503, "purchase_pending");
        }
        await this.repo.insertPurchase({
          principal: assertion.principal,
          idempotencyKey: intent.idempotencyKey,
          offerId: intent.offerId,
          offerVersion: intent.offerVersion,
          assistantId,
          source: {
            ...current,
            renewal_consent: intent.consentRenewal === true,
            renewal_price_micro_protons: current.renewal_price_micro_protons,
            renewal_offer_version: current.source_version ?? current.version,
          },
        });

        return this.recover(
          await this.repo.getPurchase(
            assertion.principal,
            intent.idempotencyKey,
          ),
        );
      },
    );
  }
  async recover(row: any): Promise<StoreResult> {
    if (row.reversal_reason && row.state !== "reversed") {
      await this.reversePurchase(
        row.id,
        row.reversal_reason,
        row.reversal_actor,
      );
      row = await this.repo.getPurchase(row.principal, row.idempotency_key);
    }
    if (row.refusal_code || row.state === "reversed")
      return this.resultFor(row);
    try {
      if (!row.medusa_customer_id) {
        await this.repo.updatePurchase(row.id, { medusa_customer_id: await this.ensureCustomer(row.principal) });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      if (BigInt(row.amount_micro_protons) > 0n && !row.ledger_hold_id) {
        const held = await (this.ledger ??= protonLedger()).hold(
          row.principal,
          BigInt(row.amount_micro_protons),
          `store:${row.id}:hold`,
        );
        await this.repo.updatePurchase(row.id, {
          ledger_hold_id: held.hold,
          ledger_hold_key: `store:${row.id}:hold`,
        });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      if (!row.medusa_order_id) {
        const existing = await this.orders.findByTransaction(
          row.transaction_id,
        );
        const order =
          existing ??
          (await this.orders.create({
            region_id: process.env.ATUM_STORE_REGION_ID,
            sales_channel_id: process.env.ATUM_STORE_SALES_CHANNEL_ID,
            seller_id: row.seller_id,
            customer_id: row.medusa_customer_id,
            status: "pending",
            currency_code: process.env.ATUM_PROTON_CURRENCY ?? "vnd",
            items: [
              {
                variant_id: row.medusa_variant_id,
                quantity: 1,
                title: row.item_id,
                unit_price: orderProtonAmount(row.amount_micro_protons),
                metadata: {
                  atum_price_micro_protons: String(row.amount_micro_protons),
                  atum_store_offer_id: row.offer_id,
                },
              },
            ],
            metadata: {
              atum_store_transaction_id: row.transaction_id,
              atum_store_purchase_id: row.id,
            },
          }));
        await this.repo.updatePurchase(row.id, { medusa_order_id: order.id });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      await this.orders.ensureSellerLink?.(row.medusa_order_id, row.seller_id);
      // NULL identifies a personal purchase. False is a preparing company hire.
      // Check before settlement; the persisted purchase clock also survives process restarts.
      const ledger = (this.ledger ??= protonLedger());
      const companyHire = row.kind === "agent" && row.assistant_id
        ? await ledger.companyHireReady!(row.principal, row.assistant_id) : null;
      if (companyHire !== null && !row.ledger_settled) {
        if (!companyHire && Date.now() >= new Date(row.created_at).getTime() + 30 * 60 * 1000) {
          try {
            if (BigInt(row.amount_micro_protons) > 0n) {
              await ledger.release(row.ledger_hold_id, `store:${row.id}:release`);
              await ledger.companyHireReleased!(row.principal, row.assistant_id, row.id);
            }
            // Reuse the existing refusal column/constraint; project the specific public code.
            await this.repo.updatePurchase(row.id, { refusal_code: "feature_unavailable", refusal_offer: { code: "delivery_unavailable" } });
            return { outcome: "refused", code: "delivery_unavailable" };
          } catch (error) {
            // A lost settle reply is already charged. Replaying its settle key below
            // repairs that receipt; it must never be mistaken for a released hold.
            if (!(error instanceof LedgerError) || error.code !== "ledger_hold_not_open") throw error;
          }
        } else if (!companyHire) return { outcome: "purchased", purchase: purchase(row), entitlement: null };
      }
      if (BigInt(row.amount_micro_protons) > 0n && !row.ledger_settled) {
        const settled = await (this.ledger ??= protonLedger()).settlePurchase(
          row.ledger_hold_id,
          row.seller_principal,
          row.medusa_order_id,
          `store:${row.id}:settle`,
        );
        await this.repo.updatePurchase(row.id, {
          ledger_settled: true,
          ...(settled.operation
            ? { ledger_settlement_id: settled.operation }
            : {}),
        });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      let granted = await this.repo.getEntitlementForPurchase(row.id);
      if (!granted) {
        const monthly = row.billing_interval === "month";
        granted = await this.repo.createEntitlement({
          id: randomUUID(),
          purchase_id: row.id,
          principal: row.principal,
          item_id: row.item_id,
          kind: row.kind,
          assistant_id: row.assistant_id,
          delivery: row.delivery,
          subscription_state: monthly ? "active" : null,
          renew_at: monthly
            ? nextCalendarMonth(new Date()).toISOString()
            : null,
          renewal_price_micro_protons: monthly
            ? row.renewal_price_micro_protons
            : null,
          renewal_offer_version: monthly ? row.renewal_offer_version : null,
          renewal_anchor_day: monthly ? new Date().getUTCDate() : null,
        });
        await this.repo.pinProtectedRevisions(row.id, row.item_id);
        await this.repo.updatePurchase(row.id, { state: "granted" });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      if (row.state === "delivery_pending" && granted) {
        await this.repo.updatePurchase(row.id, { state: "granted" });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      if (companyHire !== null) {
        if (!granted?.subscription?.renewAt) throw new Error("company_hire_subscription_missing");
        await ledger.companyHireSync!(row.principal, row.assistant_id, row.id, granted.id, granted.subscription.renewAt, false);
      }
      if (row.state === "granted" && (companyHire !== null || await this.delivery.complete(row))) {
        await this.repo.updatePurchase(row.id, { state: "completed" });
        row = await this.repo.getPurchase(row.principal, row.idempotency_key);
      }
      return {
        outcome: "purchased",
        purchase: purchase(row),
        entitlement: granted,
      };
    } catch (error) {
      if (
        error instanceof LedgerError &&
        error.code === "ledger_insufficient_protons" &&
        !row.ledger_hold_id
      ) {
        await this.repo.updatePurchase(row.id, {
          refusal_code: "insufficient_protons",
        });
        return { outcome: "refused", code: "insufficient_protons" };
      }
      throw error;
    }
  }
  private async resultFor(row: any): Promise<StoreResult> {
    if (row.refusal_code === "offer_changed") {
      const value = row.refusal_offer;
      return {
        outcome: "offer_changed",
        offer: {
          ...value,
          priceMicroProtons: BigInt(value.priceMicroProtons),
          ...(value.renewalPriceMicroProtons !== undefined
            ? {
                renewalPriceMicroProtons: BigInt(
                  value.renewalPriceMicroProtons,
                ),
              }
            : {}),
        },
      };
    }
    if (row.refusal_code) return { outcome: "refused", code: row.refusal_code === "feature_unavailable" && row.refusal_offer?.code === "delivery_unavailable" ? "delivery_unavailable" : row.refusal_code };
    return {
      outcome: "purchased",
      purchase: purchase(row),
      entitlement: await this.repo.getEntitlementForPurchase(row.id),
    };
  }
  async recoverOutstanding() {
    for (const row of await this.repo.listRecoverable())
      await this.repo
        .withPurchaseLock(
          row.principal,
          row.item_id,
          row.assistant_id,
          async () => {
            await this.repo.updatePurchase(row.id, {}); // Rotate attempted rows behind newer work.
            return this.recover(await this.repo.getPurchase(row.principal, row.idempotency_key));
          },
        )
        .catch((error) => {
          console.warn(
            "atum_store_purchase_pending",
            row.id,
            recoveryErrorCode(error),
          );
        });
  }
  /** Level-triggered reconciliation: retry every entitlement on every scheduled run.
   * Cancellation/lapse preserve the paid period; reversal ends access immediately. */
  async syncCompanyHires() {
    const ledger = (this.ledger ??= protonLedger());
    for (const row of await this.repo.listAgentEntitlements()) {
      try {
        if (await ledger.companyHireReady!(row.principal, row.assistant_id) === null) continue;
        await ledger.companyHireSync!(row.principal, row.assistant_id, row.purchase_id, row.id,
          new Date(row.renew_at).toISOString(), row.state === "revoked" || !!row.reversal_reason);
      } catch (error) {
        console.warn(
          "atum_store_company_sync_pending",
          row.id,
          recoveryErrorCode(error),
        );
      }
    }
  }
  async processDueRenewals() {
    for (const candidate of await this.repo.listDueRenewals())
      await this.repo
        .withPurchaseLock(
          candidate.principal,
          candidate.item_id,
          candidate.assistant_id,
          () =>
            this.repo.withEntitlementLock(candidate.id, async () => {
              const due = await this.repo.dueRenewal(candidate.id);
              if (!due) return;
              if (await (this.ledger ??= protonLedger()).companyHireEnabled!(due.principal, due.assistant_id) === false)
                return this.repo.lapseEntitlement(due.id);
              const now = new Date(),
                dueDate = new Date(due.renew_at),
                periodStart = dueDate.toISOString();
              let receipt = await this.repo.renewalReceipt(due.id, periodStart);
              if (!receipt) {
                if (
                  now.getTime() - dueDate.getTime() > 72 * 60 * 60 * 1000
                )
                  return this.repo.lapseEntitlement(due.id);
                const current = await this.repo.getOffer(due.offer_id);
                if (
                  !current ||
                  !(await this.repo.renewalContentAvailable(due.purchase_id)) ||
                  current.seller_id !== due.seller_id ||
                  current.seller_principal !== due.seller_principal ||
                  String(current.renewal_price_micro_protons) !==
                    String(due.renewal_price_micro_protons)
                )
                  return this.repo.lapseEntitlement(due.id);
                receipt = await this.repo.createRenewalReceipt({
                  entitlement_id: due.id,
                  period_start: periodStart,
                  purchase_id: due.purchase_id,
                });
              }
              if (receipt.refusal_code)
                return this.repo.lapseEntitlement(due.id);
              try {
                if (
                  !receipt.ledger_hold_id &&
                  BigInt(due.renewal_price_micro_protons) > 0n
                ) {
                  const held = await (this.ledger ??= protonLedger()).hold(
                    due.principal,
                    BigInt(due.renewal_price_micro_protons),
                    `renew:${receipt.id}:hold`,
                  );
                  await this.repo.updateRenewalReceipt(receipt.id, {
                    ledger_hold_id: held.hold,
                  });
                  receipt = await this.repo.renewalReceipt(due.id, periodStart);
                }
                if (!receipt.medusa_order_id) {
                  const transactionId = `atum-store-renewal:${receipt.id}`;
                  const order =
                    (await this.orders.findByTransaction(transactionId)) ??
                    (await this.orders.create({
                      region_id: process.env.ATUM_STORE_REGION_ID,
                      sales_channel_id: process.env.ATUM_STORE_SALES_CHANNEL_ID,
                      seller_id: due.seller_id,
                      customer_id: due.medusa_customer_id,
                      status: "pending",
                      currency_code: process.env.ATUM_PROTON_CURRENCY ?? "vnd",
                      items: [
                        {
                          variant_id: due.medusa_variant_id,
                          quantity: 1,
                          title: due.item_id,
                          unit_price: orderProtonAmount(
                            due.renewal_price_micro_protons,
                          ),
                          metadata: {
                            atum_price_micro_protons: String(
                              due.renewal_price_micro_protons,
                            ),
                            atum_store_offer_id: due.offer_id,
                          },
                        },
                      ],
                      metadata: {
                        atum_store_transaction_id: transactionId,
                        atum_store_purchase_id: due.purchase_id,
                        atum_store_renewal_receipt_id: receipt.id,
                        atum_store_period_start: periodStart,
                      },
                    }));
                  await this.repo.updateRenewalReceipt(receipt.id, {
                    medusa_order_id: order.id,
                  });
                  receipt = await this.repo.renewalReceipt(due.id, periodStart);
                }
                await this.orders.ensureSellerLink?.(receipt.medusa_order_id, due.seller_id);
                if (!receipt.settled) {
                  if (BigInt(due.renewal_price_micro_protons) > 0n)
                    await (this.ledger ??= protonLedger()).settlePurchase(
                      receipt.ledger_hold_id,
                      due.seller_principal,
                      receipt.medusa_order_id,
                      `renew:${receipt.id}:settle`,
                    );
                  await this.repo.updateRenewalReceipt(receipt.id, {
                    settled: true,
                  });
                }
                await this.repo.advanceRenewal(
                  due.id,
                  nextCalendarMonth(
                    dueDate,
                    due.renewal_anchor_day ?? dueDate.getUTCDate(),
                  ).toISOString(),
                );
              } catch (error) {
                if (
                  error instanceof LedgerError &&
                  error.code === "ledger_insufficient_protons" &&
                  !receipt.ledger_hold_id
                ) {
                  await this.repo.updateRenewalReceipt(receipt.id, {
                    refusal_code: "insufficient_protons",
                  });
                  await this.repo.lapseEntitlement(due.id);
                } else throw error;
              }
            }),
        )
        .catch((error) => {
          console.warn(
            "atum_store_renewal_pending",
            candidate.id,
            recoveryErrorCode(error),
          );
        });
  }
  async reversePurchase(id: string, reason: string, actor: string) {
    const found = await this.repo.tracePurchase(id);
    if (!found) throw new StoreHttpError(404, "not_found");
    if (!reason || reason.length > 500 || !actor || actor.length > 200)
      throw new StoreHttpError(400, "invalid_request");
    return this.repo.withPurchaseLock(
      found.principal,
      found.item_id,
      found.assistant_id,
      async () => {
        const row = await this.repo.tracePurchase(id);
        if (row.state === "reversed") return row;
        // Stamp the operator decision first. Failed/lost ledger replies recover
        // under the same key and cannot be turned back into a delivery by a retry.
        if (
          row.reversal_reason &&
          (row.reversal_reason !== reason || row.reversal_actor !== actor)
        )
          throw new StoreHttpError(409, "idempotency_conflict");
        await this.repo.updatePurchase(id, {
          reversal_reason: reason,
          reversal_actor: actor,
        });
        // Renewal takes the same payer lock, so it cannot create another effect
        // while a refund is stamped or resume charging a reversed hire afterward.
        for (const receipt of row.renewals ?? [])
          if (!receipt.settled && !receipt.refusal_code) {
            await this.reverseEffect(
              {
                ...row,
                amount_micro_protons: row.renewal_price_micro_protons,
                ledger_hold_id: receipt.ledger_hold_id,
                ledger_settlement_id: null,
                medusa_order_id: receipt.medusa_order_id,
                transaction_id: `atum-store-renewal:${receipt.id}`,
              },
              `renew:${receipt.id}`,
              reason,
              actor,
            );
            await this.repo.updateRenewalReceipt(receipt.id, {
              refusal_code: "purchase_reversed",
            });
          }
        await this.reverseEffect(row, `store:${id}`, reason, actor);
        await this.repo.revokePurchase(id);
        await this.repo.updatePurchase(id, { state: "reversed" });
        return this.repo.tracePurchase(id);
      },
    );
  }
  private async reverseEffect(
    row: any,
    key: string,
    reason: string,
    actor: string,
  ) {
    if (BigInt(row.amount_micro_protons) <= 0n) return;
    const ledger = (this.ledger ??= protonLedger());
    let settlement = row.ledger_settlement_id;
    if (!settlement) {
      // Replaying the original hold also recovers a committed hold whose reply
      // was lost. If it never existed, the hold is immediately released.
      let hold = row.ledger_hold_id;
      if (!hold) {
        try {
          hold = (
            await ledger.hold(
              row.principal,
              BigInt(row.amount_micro_protons),
              `${key}:hold`,
            )
          ).hold;
        } catch (error) {
          if (
            error instanceof LedgerError &&
            error.code === "ledger_insufficient_protons"
          )
            return;
          throw error;
        }
      }
      try {
        await ledger.release(hold, `${key}:release`);
        return;
      } catch (error) {
        if (
          !(error instanceof LedgerError) ||
          error.code !== "ledger_hold_not_open"
        )
          throw error;
      }
      // A lost settlement reply must be refunded, never mistaken for an open
      // hold. Resolve its original order and replay its original settle key.
      const order =
        row.medusa_order_id ??
        (await this.orders.findByTransaction(row.transaction_id))?.id;
      if (!order) throw new Error("atum_store_reversal_unresolved");
      settlement = (
        await ledger.settlePurchase(
          hold,
          row.seller_principal,
          order,
          `${key}:settle`,
        )
      ).operation;
    }
    const reverser = this.reversalLedger ?? protonReversalLedger();
    if (!settlement || !reverser.reverse)
      throw new Error("atum_store_reversal_unavailable");
    await reverser.reverse(settlement, reason, actor, `${key}:reverse`);
  }
  async tracePurchase(id: string) {
    return this.repo.tracePurchase(id);
  }
  private async ensureCustomer(principal: string) {
    const bound = await this.repo.customerForPrincipal(principal);
    if (bound) return bound;
    const customers =
      this.orders instanceof MedusaOrderPort
        ? this.orders.container.resolve(Modules.CUSTOMER)
        : null;
    if (!customers) throw new Error("atum_store_customer_binding_unavailable");
    const id = `atum_store_${principal.replaceAll("-", "")}`;
    let customer: any;
    try {
      customer = await customers.retrieveCustomer(id);
    } catch (error) {
      if (
        !(error instanceof MedusaError) ||
        error.type !== MedusaError.Types.NOT_FOUND
      )
        throw error;
      const created = await customers.createCustomers({
        id,
        email: `store+${principal}@atum.invalid`,
        metadata: { atum_principal: principal },
      });
      customer = Array.isArray(created) ? created[0] : created;
    }
    if (customer.id !== id || customer.metadata?.atum_principal !== principal)
      throw new Error("atum_store_customer_binding_denied");
    return this.repo.bindCustomer(principal, customer.id);
  }
}

export class StoreHttpError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
  ) {
    super(code);
  }
}
function orderProtonAmount(amount: string | bigint) {
  const n = BigInt(amount);
  return `${n / 1000000n}.${(n % 1000000n).toString().padStart(6, "0")}`;
}
function nextCalendarMonth(date: Date, anchor = date.getUTCDate()) {
  const year = date.getUTCFullYear(),
    month = date.getUTCMonth(),
    day = anchor,
    max = new Date(Date.UTC(year, month + 2, 0)).getUTCDate();
  return new Date(
    Date.UTC(
      year,
      month + 1,
      Math.min(day, max),
      date.getUTCHours(),
      date.getUTCMinutes(),
      date.getUTCSeconds(),
      date.getUTCMilliseconds(),
    ),
  );
}
export default AtumStoreService;
