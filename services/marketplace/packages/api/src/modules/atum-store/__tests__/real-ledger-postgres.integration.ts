import { personalHireProof } from "./personal-ledger-proof";
/**
 * Disposable integration proof. Run through scripts/prove-atum-store-postgres.sh.
 * It deliberately uses the real PostgreSQL ledger functions rather than a mocked balance.
 */
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { Pool } from "pg";
import { AtumStoreRepository } from "../repository";
import { AtumStoreService, deliverableOffer } from "../service";
import { LedgerError } from "../../proton-payment/ledger";

async function main() {
  const dsn = process.env.ATUM_STORE_TEST_DSN;
  if (!dsn) throw new Error("ATUM_STORE_TEST_DSN is required");
  const buyer = "5ea7a6e0-0000-4000-8000-000000000001",
    seller = "5ea7a6e0-0000-4000-8000-000000000002";
  const pool = new Pool({ connectionString: dsn });
  try {
    const schema = await readFile(
      join(__dirname, "../migrations/20261003000000_atum_store.sql"),
      "utf8",
    );
    const petsSchema = await readFile(
      join(__dirname, "../migrations/20261003010000_store_pets.sql"),
      "utf8",
    );
    await pool.query(schema);
    await pool.query(petsSchema);
    const capabilitiesSchema = await readFile(join(__dirname, "../migrations/20261007000000_store_capabilities.sql"), "utf8");
    await pool.query(capabilitiesSchema);
    await pool.query(capabilitiesSchema); // Additive runner is safe to replay.
    const grantsSchema = await readFile(join(__dirname, "../migrations/20261007010000_store_grants.sql"), "utf8");
    await pool.query(grantsSchema);
    await pool.query(grantsSchema);

    await pool.query(
      "select ledger.topup($1, $2, 'atum-store-integration', 'atum-store-integration:topup')",
      [buyer, "1000000"],
    );
    const held = (
      await pool.query("select ledger.hold($1,$2,'purchase',$3) result", [
        buyer,
        "19000",
        "atum-store-integration:hold",
      ])
    ).rows[0].result;
    await pool.query("select ledger.settle_purchase($1,$2,$3,$4)", [
      held.hold,
      seller,
      "atum-store-integration-order",
      "atum-store-integration:settle",
    ]);
    await pool.query("select ledger.hold($1,$2,'purchase',$3)", [
      buyer,
      "19000",
      "atum-store-integration:hold",
    ]);
    const operations = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key in ('atum-store-integration:hold','atum-store-integration:settle')",
    );
    const balances = await pool.query("select ledger.balances($1) balance", [
      buyer,
    ]);
    if (
      operations.rows[0].count !== 2 ||
      BigInt(balances.rows[0].balance.held) !== 0n
    )
      throw new Error("ledger replay did not preserve one hold/settlement");
    // Exercise the provider with six concurrent confirmations. Orders are the only
    // boundary stubbed here; repository state and money movements are PostgreSQL.
    const repo = new AtumStoreRepository(dsn);
    const item = "skill/integration",
      offerId = "5ea7a6e0-0000-4000-8000-000000000010";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ($1,'skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123456')",
      [item],
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,$2,'offer_test','variant_test','seller_test',$3,19000,'account','one_time','cloud')",
      [offerId, item, seller],
    );
    await repo.bindCustomer(buyer, "customer_test");
    // Delivery readiness on real rows. The check refuses a paid agent before any ledger
    // operation or order while the desktop cannot deliver it (agent: false, as before 0.18.2),
    // even with a live revision; the revision query matches the item and ignores a retired
    // revision. A paid skill with a live revision sells (proved at the end, on the real ledger).
    const revision = "c".repeat(64);
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ($1,$2,'reviewed body')",
      [revision, item],
    );
    if (!(await repo.protectedRevisionLive(item, revision)) || (await repo.protectedRevisionLive("skill/other", revision)))
      throw new Error("protected revision liveness does not follow the item");
    const untouched = async () => {
      throw new Error("an undeliverable offer reached the ledger or an order");
    };
    const unready = new AtumStoreService({} as any, {
      repo,
      ledger: { hold: untouched, settlePurchase: untouched, release: untouched },
      orders: { findByTransaction: untouched, create: untouched },
      delivery: { complete: async () => true },
      offerable: deliverableOffer(repo, { skill: true, agent: false }),
    });
    const agentItem = "agent/integration",
      agentOffer = "5ea7a6e0-0000-4000-8000-0000000000f2",
      agentRevision = "d".repeat(64),
      hirer = "5ea7a6e0-0000-4000-8000-000000000003",
      hired = "5ea7a6e0-0000-4000-8000-0000000000f3";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ($1,'agent','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123456')",
      [agentItem],
    );
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ($1,$2,'reviewed agent body')",
      [agentRevision, agentItem],
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,1,$2,'offer_agent_test','variant_agent_test','seller_test',$3,8000,39000,'agent','month','cloud',$4)",
      [agentOffer, agentItem, seller, agentRevision],
    );
    if (!(await repo.protectedRevisionLive(agentItem, agentRevision)))
      throw new Error("the agent's revision is not live, so this would not prove the kind check");
    const refused = await unready.purchase(
      { principal: hirer, assistantId: hired },
      { offerId: agentOffer, offerVersion: 1, idempotencyKey: "5ea7a6e0-0000-4000-8000-0000000000f1",
        assistantId: hired, consentRenewal: true } as any,
    );
    if (JSON.stringify(refused) !== JSON.stringify({ outcome: "refused", code: "offer_unavailable" }))
      throw new Error("a paid agent was sold while the desktop cannot deliver it: " + JSON.stringify(refused));
    await repo.pool.query("update atum_store.protected_revision set retired_at=now() where revision=$1", [revision]);
    if (await repo.protectedRevisionLive(item, revision)) throw new Error("a retired revision is still live");
    const ledger = {
      ...personalHireProof,
      hold: async (owner: string, amount: bigint, key: string) => {
        try {
          return (
            await pool.query("select ledger.hold($1,$2,'purchase',$3) result", [
              owner,
              amount.toString(),
              key,
            ])
          ).rows[0].result;
        } catch (error: any) {
          if (error.code === "P0001") throw new LedgerError(error.message);
          throw error;
        }
      },
      settlePurchase: async (
        hold: string,
        payee: string,
        order: string,
        key: string,
      ) =>
        (
          await pool.query(
            "select ledger.settle_purchase($1,$2,$3,$4) result",
            [hold, payee, order, key],
          )
        ).rows[0].result,
      release: async (hold: string, key: string) => {
        try {
          return (
            await pool.query("select ledger.release($1,$2) result", [hold, key])
          ).rows[0].result;
        } catch (error: any) {
          if (error.code === "P0001") throw new LedgerError(error.message);
          throw error;
        }
      },
      reverse: async (
        operation: string,
        reason: string,
        actor: string,
        operationKey: string,
      ) =>
        (
          await pool.query("select ledger.reverse($1,$2,$3,$4) result", [
            operation,
            reason,
            actor,
            operationKey,
          ])
        ).rows[0].result,
    };
    let created = 0;
    const orderByTransaction = new Map<string, string>();
    const orders = {
      findByTransaction: async (transaction: string) =>
        orderByTransaction.has(transaction)
          ? { id: orderByTransaction.get(transaction)! }
          : null,
      create: async (input: any) => {
        const id = `order_service_${++created}`;
        orderByTransaction.set(input.metadata.atum_store_transaction_id, id);
        return { id };
      },
    };
    const service = new AtumStoreService({} as any, {
      repo,
      ledger,
      orders,
      delivery: { complete: async () => true },
      // Recovery is under test; the production delivery check is proven above.
      offerable: async () => true,
    });
    // Hatch credit is a normal Store debit/settlement with a durable, reusable
    // entitlement.  A second concurrent buy (including the regular offer) sees
    // the unused credit before it can reach the ledger.
    const hatchFirstOffer = "5ea7a6e0-0000-4000-8000-000000000090",
      hatchOffer = "5ea7a6e0-0000-4000-8000-000000000091",
      hatchFirstKey = "5ea7a6e0-0000-4000-8000-000000000092",
      hatchRegularKey = "5ea7a6e0-0000-4000-8000-000000000093",
      hatchRequest = "5ea7a6e0-0000-4000-8000-000000000094";
    for (const item of ["pet/hatch-first", "pet/hatch"])
      await repo.pool.query(
        "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ($1,'pet','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123456')",
        [item],
      );
    for (const [offer, item, price] of [
      [hatchFirstOffer, "pet/hatch-first", 65000],
      [hatchOffer, "pet/hatch", 180000],
    ])
      await repo.pool.query(
        "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,runtime_metadata) values ($1,1,$2,$3,$4,'seller_test',$5,$6,'account','one_time','bundled','{\"pet\":{\"type\":\"hatch_credit\"}}')",
        [offer, item, `offer_${item}`, `variant_${item}`, seller, price],
      );
    const hatch = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: hatchFirstOffer, offerVersion: 1, idempotencyKey: hatchFirstKey },
    );
    if (hatch.outcome !== "purchased" || !hatch.entitlement || hatch.purchase.state !== "completed")
      throw new Error("hatch credit did not settle and grant");
    const regular = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: hatchOffer, offerVersion: 1, idempotencyKey: hatchRegularKey },
    );
    if (regular.outcome !== "already_owned" || regular.entitlement?.id !== hatch.entitlement.id)
      throw new Error("active hatch credit did not prevent a second charge");
    const beginInput = {
      requestId: hatchRequest,
      creditEntitlementId: hatch.entitlement.id,
      sha256: "a".repeat(64),
      displayName: "Hatch proof",
      description: "proof",
    };
    const [firstBegin, replayBegin] = await Promise.all([
      service.beginPetPublication(buyer, beginInput),
      service.beginPetPublication(buyer, beginInput),
    ]);
    if (firstBegin.state !== "reserved" || replayBegin.requestId !== hatchRequest)
      throw new Error("same hatch publication request was not an idempotent reservation");
    // An unfinished reservation never hides the paid credit: another device (or this one
    // after a reinstall) must be able to publish it, and it can still draft (0193).
    if (!(await service.entitlements(buyer)).entitlements.some((e) => e.id === hatch.entitlement!.id))
      throw new Error("a reserved but unfinished credit disappeared from the person's entitlements");
    if (await repo.activeHatchCredit(buyer))
      throw new Error("a reserved credit was offered as a fresh purchase result");
    const reservedCredit = await service.petCredit(buyer);
    if (reservedCredit.credit?.entitlementId !== hatch.entitlement.id || reservedCredit.credit.itemId !== "pet/hatch-first")
      throw new Error("a reserved but unfinished credit could not fund draft rounds");
    if ((await repo.listItems(buyer)).some((item) => item.itemId.startsWith("pet/hatch")))
      throw new Error("reserved hatch allowed a fresh catalog offer");
    const competingPurchaseKey = "5ea7a6e0-0000-4000-8000-000000000097";
    const competingPurchase = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: hatchOffer, offerVersion: 1, idempotencyKey: competingPurchaseKey },
    );
    if (competingPurchase.outcome !== "refused" || competingPurchase.code !== "pet_credit_reserved")
      throw new Error("reserved credit permitted a new charge");
    const originalReplay = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: hatchFirstOffer, offerVersion: 1, idempotencyKey: hatchFirstKey },
    );
    if (originalReplay.outcome !== "purchased" || originalReplay.entitlement?.id !== hatch.entitlement.id)
      throw new Error("original credit purchase could not recover its own reservation");
    // A lost local request is replaced, never left holding the credit: concurrent new
    // requests serialize under the payer and entitlement locks and each replaces the
    // reservation; the credit still backs exactly one publication row.
    const competingRequests = ["5ea7a6e0-0000-4000-8000-000000000095", "5ea7a6e0-0000-4000-8000-000000000096"];
    const competing = await Promise.allSettled(competingRequests.map((requestId) =>
      service.beginPetPublication(buyer, { ...beginInput, requestId })));
    if (!competing.every((result) => result.status === "fulfilled" && result.value.state === "reserved"))
      throw new Error("a new request could not replace an unfinished reservation");
    const reservations = await pool.query(
      "select request_id from atum_store.pet_publication where credit_entitlement_id=$1",
      [hatch.entitlement.id],
    );
    if (reservations.rows.length !== 1 || !competingRequests.includes(reservations.rows[0].request_id))
      throw new Error("one hatch credit reserved more than one personal pet");
    // The person redrafts on a new device: a new request with new artwork replaces it.
    const redraftRequest = "5ea7a6e0-0000-4000-8000-000000000098";
    const redraft = { ...beginInput, requestId: redraftRequest, sha256: "b".repeat(64), displayName: "Redrafted" };
    const replaced = await service.beginPetPublication(buyer, redraft);
    if (replaced.requestId !== redraftRequest || replaced.sha256 !== redraft.sha256 || replaced.state !== "reserved")
      throw new Error("the new request did not replace the unfinished reservation");
    for (const stale of [hatchRequest, ...competingRequests])
      await service.finishPetPublication(buyer, stale).then(
        () => { throw new Error("a replaced request still finished"); },
        (error) => { if (error?.status !== 404) throw error; });
    const finished = await service.finishPetPublication(buyer, redraftRequest);
    const finishedReplay = await service.finishPetPublication(buyer, redraftRequest);
    if (finished.state !== "completed" || finishedReplay.state !== "completed" || finished.sha256 !== redraft.sha256)
      throw new Error("hatch publication completion was not idempotent");
    // A finish interrupted between consuming the credit and completing the publication
    // (an older build wrote them separately) completes on retry instead of losing the pet.
    const consumedAt = (await pool.query("select consumed_at from atum_store.entitlement where id=$1", [hatch.entitlement.id]))
      .rows[0].consumed_at;
    await pool.query("update atum_store.pet_publication set state='reserved',completed_at=null where request_id=$1", [redraftRequest]);
    if ((await service.finishPetPublication(buyer, redraftRequest)).state !== "completed")
      throw new Error("an interrupted finish left a consumed credit undelivered");
    const reconsumed = await pool.query("select consumed_at from atum_store.entitlement where id=$1", [hatch.entitlement.id]);
    if (reconsumed.rows[0].consumed_at.getTime() !== consumedAt.getTime())
      throw new Error("an interrupted finish consumed the credit again");
    await service.beginPetPublication(buyer, { ...redraft, requestId: "5ea7a6e0-0000-4000-8000-000000000099" }).then(
      () => { throw new Error("a consumed credit reserved another publication"); },
      (error) => { if (error?.status !== 404) throw error; });
    if ((await service.petCredit(buyer)).credit !== null)
      throw new Error("a consumed credit still funds draft rounds");
    const shelf = (await repo.listItems(buyer)).map((item) => item.itemId);
    if (!shelf.includes("pet/hatch") || shelf.includes("pet/hatch-first"))
      throw new Error("publishing the credit did not bring back the regular hatch offer");
    const refusalReplay = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: hatchOffer, offerVersion: 1, idempotencyKey: competingPurchaseKey },
    );
    if (refusalReplay.outcome !== "refused" || refusalReplay.code !== "pet_credit_reserved")
      throw new Error("completed competing artwork silently charged a previously refused key");
    const refusalRow = await repo.getPurchase(buyer, competingPurchaseKey);
    if (refusalRow.ledger_settled || refusalRow.ledger_hold_id || refusalRow.medusa_order_id)
      throw new Error("reserved-credit refusal created financial or order effects");
    const creditState = await pool.query(
      "select consumed_at is not null consumed,(select count(*)::int from atum_store.entitlement where principal=$1 and item_id in ('pet/hatch-first','pet/hatch') and state='active') active from atum_store.entitlement where id=$2",
      [buyer, hatch.entitlement.id],
    );
    if (!creditState.rows[0].consumed || creditState.rows[0].active !== 1)
      throw new Error("hatch credit was lost or consumed more than once");
    if ((await service.entitlements(buyer)).entitlements.some((entitlement) => entitlement.id === hatch.entitlement!.id))
      throw new Error("consumed hatch credit leaked through public entitlements");
    const delivered = (await service.petAssets(buyer)).assets;
    if (delivered.length !== 1 || delivered[0].requestId !== redraftRequest || delivered[0].sha256 !== redraft.sha256)
      throw new Error("completed personal pet was not backed by its paid credit");
    await service.reversePurchase(hatch.purchase.id, "pet proof reversal", "integration");
    if ((await service.petAssets(buyer)).assets.length !== 0)
      throw new Error("reversed hatch purchase retained a personal pet asset grant");
    const ids = ["11", "12", "13", "14", "15", "16"].map(
      (t) => `5ea7a6e0-0000-4000-8000-0000000000${t}`,
    );
    await pool.query(
      "select ledger.grant_promo($1,21000,'integration promo','store-proof:promo')",
      [buyer],
    );
    const results = await Promise.all(
      ids.map((id) =>
        service.purchase(
          { principal: buyer, assistantId: null },
          { offerId, offerVersion: 1, idempotencyKey: id },
        ),
      ),
    );
    if (
      results.filter((r) => r.outcome === "purchased").length !== 1 ||
      results.filter((r) => r.outcome === "already_owned").length !== 5
    )
      throw new Error("parallel confirmations did not serialize ownership");
    const serviceHolds = await pool.query(
      "select count(*)::int count from ledger.operations o join atum_store.purchase p on o.idempotency_key=('store:' || p.id || ':hold') where p.item_id='skill/integration'",
    );
    if (serviceHolds.rows[0].count !== 1)
      throw new Error("parallel confirmations charged more than once");
    const provenance = await pool.query(
      "select ledger.balances($1) buyer,ledger.balances($2) seller",
      [buyer, seller],
    );
    if (
      Number(provenance.rows[0].buyer.promo) !== 2000 ||
      Number(provenance.rows[0].seller.promo) !== 13300 ||
      Number(provenance.rows[0].seller.earned) !== 13300
    )
      throw new Error("70/30 payout lost paid/promo provenance");
    // Commit a real settlement then lose its response. Exact-key recovery must
    // replay the ledger operation and finish the original purchase, never charge again.
    const lossOffer = "5ea7a6e0-0000-4000-8000-000000000020",
      lossKey = "5ea7a6e0-0000-4000-8000-000000000021";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/lost-reply','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123457')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'skill/lost-reply','offer_loss','variant_loss','seller_test',$2,17000,'account','one_time','cloud')",
      [lossOffer, seller],
    );
    let loseReply = true;
    const flaky = {
      ...ledger,
      settlePurchase: async (
        hold: string,
        payee: string,
        order: string,
        operationKey: string,
      ) => {
        const value = await ledger.settlePurchase(
          hold,
          payee,
          order,
          operationKey,
        );
        if (loseReply) {
          loseReply = false;
          throw new Error("lost_settle_reply");
        }
        return value;
      },
    };
    const recovering = new AtumStoreService({} as any, {
      repo,
      ledger: flaky,
      orders,
      delivery: { complete: async () => true },
      // Recovery is under test; the production delivery check is proven above.
      offerable: async () => true,
    });
    await recovering
      .purchase(
        { principal: buyer, assistantId: null },
        { offerId: lossOffer, offerVersion: 1, idempotencyKey: lossKey },
      )
      .then(
        () => {
          throw new Error("lost reply unexpectedly completed");
        },
        () => undefined,
      );
    const recovered = await recovering.purchase(
      { principal: buyer, assistantId: null },
      { offerId: lossOffer, offerVersion: 1, idempotencyKey: lossKey },
    );
    if (
      recovered.outcome !== "purchased" ||
      recovered.purchase.state !== "completed"
    )
      throw new Error("lost settle reply did not recover original purchase");
    const recoveredSettles = await pool.query(
      "select count(*)::int count from ledger.operations o join atum_store.purchase p on o.idempotency_key=('store:' || p.id || ':settle') where p.item_id in ('skill/integration','skill/lost-reply')",
    );
    if (recoveredSettles.rows[0].count !== 2)
      throw new Error("lost reply replay duplicated settlement");
    // H1: a transient customer-bind failure must leave money untouched, and an
    // exact-key replay must bind the customer before it enters the hold phase.
    const bindingBuyer = "5ea7a6e0-0000-4000-8000-000000000024";
    const bindingOffer = "5ea7a6e0-0000-4000-8000-000000000025";
    const bindingKey = "5ea7a6e0-0000-4000-8000-000000000026";
    await pool.query(
      "insert into atum.principals values ($1,'human','active')",
      [bindingBuyer],
    );
    await pool.query(
      "select ledger.topup($1,$2,'customer-retry-funds','customer-retry-funds')",
      [bindingBuyer, "100000"],
    );
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/customer-retry','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345c')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'skill/customer-retry','offer_customer_retry','variant_customer_retry','seller_test',$2,13000,'account','one_time','cloud')",
      [bindingOffer, seller],
    );
    let bindFails = true;
    const bindingLedger = {
      ...ledger,
      hold: async (owner: string, amount: bigint, key: string) => {
        const current = await repo.getPurchase(bindingBuyer, bindingKey);
        if (!current?.medusa_customer_id)
          throw new Error("customer binding was absent at hold boundary");
        return ledger.hold(owner, amount, key);
      },
    };
    const bindingRecovery = new AtumStoreService({} as any, {
      repo,
      ledger: bindingLedger,
      orders,
      delivery: { complete: async () => true },
      offerable: async () => true,
    }) as any;
    bindingRecovery.ensureCustomer = async (principal: string) => {
      if (bindFails) throw new Error("customer_bind_lost_reply");
      return repo.bindCustomer(principal, `customer_${principal}`);
    };
    await bindingRecovery
      .purchase(
        { principal: bindingBuyer, assistantId: null },
        { offerId: bindingOffer, offerVersion: 1, idempotencyKey: bindingKey },
      )
      .then(
        () => {
          throw new Error("customer bind fault unexpectedly completed");
        },
        () => undefined,
      );
    const bindingRow = await repo.getPurchase(bindingBuyer, bindingKey);
    const holdsBeforeBindingRecovery = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key=$1",
      [`store:${bindingRow.id}:hold`],
    );
    if (holdsBeforeBindingRecovery.rows[0].count !== 0)
      throw new Error("customer binding failure reached the ledger hold phase");
    bindFails = false;
    const bindingRecovered = await bindingRecovery.purchase(
      { principal: bindingBuyer, assistantId: null },
      { offerId: bindingOffer, offerVersion: 1, idempotencyKey: bindingKey },
    );
    if (bindingRecovered.outcome !== "purchased")
      throw new Error("exact-key recovery did not finish customer binding");
    const bindingAfter = await pool.query(
      "select p.medusa_customer_id,count(o.*)::int holds from atum_store.purchase p left join ledger.operations o on o.idempotency_key=$2 where p.id=$1 group by p.medusa_customer_id",
      [bindingRow.id, `store:${bindingRow.id}:hold`],
    );
    if (!bindingAfter.rows[0].medusa_customer_id || bindingAfter.rows[0].holds !== 1)
      throw new Error(`customer recovery bound after, or duplicated, the hold: ${JSON.stringify(bindingAfter.rows[0])}`);
    // H3: a failed grant after settlement remains the single durable purchase;
    // a different key may recover it but must not produce another charge.
    const inflightOffer = "5ea7a6e0-0000-4000-8000-000000000027";
    const inflightFirstKey = "5ea7a6e0-0000-4000-8000-000000000028";
    const inflightSecondKey = "5ea7a6e0-0000-4000-8000-000000000029";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/inflight-grant','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345d')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'skill/inflight-grant','offer_inflight','variant_inflight','seller_test',$2,14000,'account','one_time','cloud')",
      [inflightOffer, seller],
    );
    const createEntitlement = repo.createEntitlement.bind(repo);
    let grantFails = true;
    (repo as any).createEntitlement = async (row: any) => {
      if (grantFails) throw new Error("grant_after_settle_lost_reply");
      return createEntitlement(row);
    };
    await service
      .purchase(
        { principal: buyer, assistantId: null },
        { offerId: inflightOffer, offerVersion: 1, idempotencyKey: inflightFirstKey },
      )
      .then(
        () => {
          throw new Error("in-flight grant fault unexpectedly completed");
        },
        () => undefined,
      );
    const inFlightRow = await repo.getPurchase(buyer, inflightFirstKey);
    grantFails = false;
    const inFlightRecovered = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: inflightOffer, offerVersion: 1, idempotencyKey: inflightSecondKey },
    );
    if (!["purchased", "already_owned"].includes(inFlightRecovered.outcome))
      throw new Error("second key did not recover or observe pending purchase");
    const inflight = await repo.pool.query(
      "select (select count(*)::int from atum_store.purchase where principal=$1 and item_id='skill/inflight-grant' and refusal_code is null) purchases,(select count(*)::int from atum_store.entitlement where principal=$1 and item_id='skill/inflight-grant') entitlements,(select count(*)::int from ledger.operations where idempotency_key=$2) settles",
      [buyer, `store:${inFlightRow.id}:settle`],
    );
    if (inflight.rows[0].purchases !== 1 || inflight.rows[0].entitlements !== 1 || inflight.rows[0].settles !== 1)
      throw new Error("second in-flight key created a competing purchase or grant");
    // H4: create can commit the Medusa order before seller linking fails. The
    // replay finds that order and repairs the link without another order/charge.
    const linkOffer = "5ea7a6e0-0000-4000-8000-000000000033";
    const linkKey = "5ea7a6e0-0000-4000-8000-000000000034";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/seller-link','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345e')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'skill/seller-link','offer_link','variant_link','seller_test',$2,15000,'account','one_time','cloud')",
      [linkOffer, seller],
    );
    let linkAttempts = 0;
    let sellerLinkFails = true;
    const linkingOrders = {
      ...orders,
      ensureSellerLink: async (_orderId: string, sellerId: string) => {
        linkAttempts++;
        if (sellerId !== "seller_test") throw new Error("wrong seller link");
        if (sellerLinkFails) {
          sellerLinkFails = false;
          throw new Error("seller_link_lost_reply");
        }
      },
    };
    const linkRecovery = new AtumStoreService({} as any, {
      repo,
      ledger,
      orders: linkingOrders,
      delivery: { complete: async () => true },
      // Recovery is under test; the production delivery check is proven above.
      offerable: async () => true,
    });
    const createdBeforeLink = created;
    await linkRecovery
      .purchase(
        { principal: buyer, assistantId: null },
        { offerId: linkOffer, offerVersion: 1, idempotencyKey: linkKey },
      )
      .then(
        () => {
          throw new Error("seller-link fault unexpectedly completed");
        },
        () => undefined,
      );
    const linkedRecovery = await linkRecovery.purchase(
      { principal: buyer, assistantId: null },
      { offerId: linkOffer, offerVersion: 1, idempotencyKey: linkKey },
    );
    if (linkedRecovery.outcome !== "purchased" || linkAttempts !== 2 || created !== createdBeforeLink + 1)
      throw new Error("seller-link recovery did not repair the original order");
    // Monthly assistant-scoped entitlement: concurrent due workers share one
    // receipt/order/settlement, and a later period receives a different order id.
    const assistant = "5ea7a6e0-0000-4000-8000-000000000030",
      monthlyOffer = "5ea7a6e0-0000-4000-8000-000000000031",
      monthlyKey = "5ea7a6e0-0000-4000-8000-000000000032";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('agent/monthly','agent','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123458')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery) values ($1,1,'agent/monthly','offer_month','variant_month','seller_test',$2,19000,39000,'agent','month','cloud')",
      [monthlyOffer, seller],
    );
    const monthly = await service.purchase(
      { principal: buyer, assistantId: assistant },
      {
        offerId: monthlyOffer,
        offerVersion: 1,
        idempotencyKey: monthlyKey,
        assistantId: assistant,
        consentRenewal: true,
      },
    );
    if (monthly.outcome !== "purchased" || !monthly.entitlement)
      throw new Error("monthly consent purchase failed");
    const renewedQuote = await repo.purchaseOffer(buyer, monthlyOffer);
    if (
      !renewedQuote ||
      Number(renewedQuote.version) !== 2 ||
      Number(renewedQuote.price_micro_protons) !== 39000
    )
      throw new Error("introductory price was offered twice to one account");
    const rehire = await service.purchase(
      { principal: buyer, assistantId: "5ea7a6e0-0000-4000-8000-000000000039" },
      {
        offerId: monthlyOffer,
        offerVersion: 1,
        idempotencyKey: "5ea7a6e0-0000-4000-8000-000000000038",
        assistantId: "5ea7a6e0-0000-4000-8000-000000000039",
        consentRenewal: true,
      },
    );
    if (
      rehire.outcome !== "offer_changed" ||
      Number(rehire.offer.priceMicroProtons) !== 39000
    )
      throw new Error("stale introductory quote silently charged");
    // H2: a job reaching a due renewal over a UTC month boundary still has a
    // bounded grace period. A publication that only changes the protected
    // revision keeps the already-consented renewal terms valid.
    const graceAssistant = "5ea7a6e0-0000-4000-8000-000000000036";
    const graceOffer = "5ea7a6e0-0000-4000-8000-000000000037";
    const graceKey = "5ea7a6e0-0000-4000-8000-000000000035";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('agent/month-grace','agent','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345f')",
    );
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ('proof-grace-r1','agent/month-grace','consented private revision')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,1,'agent/month-grace','offer_month_grace','variant_month_grace','seller_test',$2,18000,42000,'agent','month','cloud','proof-grace-r1')",
      [graceOffer, seller],
    );
    const gracePurchase = await service.purchase(
      { principal: buyer, assistantId: graceAssistant },
      {
        offerId: graceOffer,
        offerVersion: 1,
        idempotencyKey: graceKey,
        assistantId: graceAssistant,
        consentRenewal: true,
      },
    ) as any;
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ('proof-grace-r2','agent/month-grace','newly published private revision')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,2,'agent/month-grace','offer_month_grace_v2','variant_month_grace_v2','seller_test',$2,18000,42000,'agent','month','cloud','proof-grace-r2')",
      [graceOffer, seller],
    );
    const nativeDate = Date;
    const now = new nativeDate();
    const justBeforeBoundary = new nativeDate(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 0, 23, 0, 0));
    await repo.pool.query(
      "update atum_store.entitlement set renew_at=$2 where id=$1",
      [gracePurchase.entitlement.id, justBeforeBoundary.toISOString()],
    );
    // PostgreSQL still evaluates the due row against its real clock. Freeze
    // only the service clock just past the preceding UTC boundary so the
    // 72-hour grace assertion runs on every calendar day.
    const graceNow = justBeforeBoundary.getTime() + 60 * 60 * 1000;
    (globalThis as any).Date = class extends nativeDate {
      constructor(value?: any) {
        super(arguments.length ? value : graceNow);
      }
      static now() { return graceNow; }
    };
    try {
      await service.processDueRenewals();
    } finally {
      (globalThis as any).Date = nativeDate;
    }
    const graceResult = await repo.pool.query(
      "select e.subscription_state,r.settled,(select array_agg(revision order by revision) from atum_store.purchase_protected_revision where purchase_id=$2) revisions from atum_store.entitlement e join atum_store.renewal_receipt r on r.entitlement_id=e.id where e.id=$1",
      [gracePurchase.entitlement.id, gracePurchase.purchase.id],
    );
    if (graceResult.rows[0]?.subscription_state !== "active" || !graceResult.rows[0]?.settled || graceResult.rows[0]?.revisions?.join(",") !== "proof-grace-r1")
      throw new Error("month-boundary grace or immutable consent snapshot was not preserved");
    // Retiring the purchased private revision stops renewal even if a newer
    // active public offer exists at the same price.
    await repo.pool.query("update atum_store.protected_revision set retired_at=now() where revision='proof-grace-r1'");
    await repo.pool.query("update atum_store.entitlement set renew_at=now()-interval '1 minute' where id=$1", [gracePurchase.entitlement.id]);
    await service.processDueRenewals();
    const retiredRenewal = await repo.pool.query("select subscription_state,(select count(*)::int from atum_store.renewal_receipt where entitlement_id=e.id) receipts from atum_store.entitlement e where id=$1", [gracePurchase.entitlement.id]);
    if (retiredRenewal.rows[0]?.subscription_state !== "lapsed" || retiredRenewal.rows[0]?.receipts !== 1)
      throw new Error("retired purchased body was automatically charged again");
    // Keep the fixture on a real calendar schedule: a purchase made today has
    // today's UTC anchor and is only one minute overdue.  Rewriting a day-1
    // subscription to the previous month's final day while retaining anchor 1
    // makes its next period due immediately, so queued workers legitimately
    // create two period receipts and the concurrency assertion becomes date-
    // dependent on the first UTC day of a month.
    await repo.pool.query(
      "update atum_store.entitlement set renew_at=now()-interval '1 minute', renewal_anchor_day=extract(day from now() at time zone 'UTC')::int where id=$1",
      [monthly.entitlement.id],
    );
    await Promise.all(
      Array.from({ length: 6 }, () => service.processDueRenewals()),
    );
    const firstReceipts = await repo.pool.query(
      "select medusa_order_id from atum_store.renewal_receipt where entitlement_id=$1",
      [monthly.entitlement.id],
    );
    if (
      firstReceipts.rows.length !== 1 ||
      !firstReceipts.rows[0].medusa_order_id
    )
      throw new Error("concurrent renewal did not yield one durable order");
    const later = new Date();
    later.setUTCDate(later.getUTCDate() - 2);
    await repo.pool.query(
      "update atum_store.entitlement set renew_at=$2, subscription_state='active' where id=$1",
      [monthly.entitlement.id, later.toISOString()],
    );
    await service.processDueRenewals();
    const secondReceipts = await repo.pool.query(
      "select count(distinct medusa_order_id)::int count from atum_store.renewal_receipt where entitlement_id=$1",
      [monthly.entitlement.id],
    );
    if (secondReceipts.rows[0].count !== 2)
      throw new Error("renewal periods reused an order reference");
    // Cancellation is fenced by the entitlement lock: a due worker cannot bill a
    // cancelled subscription and paid identity remains visible through renew_at.
    await service.cancel(buyer, monthly.entitlement.id);
    const renewCount = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    await service.processDueRenewals();
    const renewAfterCancel = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    if (renewCount.rows[0].count !== renewAfterCancel.rows[0].count)
      throw new Error("cancelled subscription was renewed");
    const retained = await pool.query(
      "select assistant_id,subscription_state from atum_store.entitlement where id=$1",
      [monthly.entitlement.id],
    );
    if (
      retained.rows[0].assistant_id !== assistant ||
      retained.rows[0].subscription_state !== "cancelled"
    )
      throw new Error("cancel did not preserve paid assistant identity");
    // Insufficient renewal becomes a terminal receipt. Funding later cannot turn
    // that old period into a charge.
    const poorOffer = "5ea7a6e0-0000-4000-8000-000000000040",
      poorKey = "5ea7a6e0-0000-4000-8000-000000000041";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('agent/insufficient','agent','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123459')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery) values ($1,1,'agent/insufficient','offer_poor','variant_poor','seller_test',$2,1000,9000000,'agent','month','cloud')",
      [poorOffer, seller],
    );
    const poor = (await service.purchase(
      { principal: buyer, assistantId: assistant },
      {
        offerId: poorOffer,
        offerVersion: 1,
        idempotencyKey: poorKey,
        assistantId: assistant,
        consentRenewal: true,
      },
    )) as any;
    await repo.pool.query(
      "update atum_store.entitlement set renew_at=now()-interval '1 minute' where id=$1",
      [poor.entitlement.id],
    );
    await service.processDueRenewals();
    const refusal = await repo.pool.query(
      "select r.refusal_code,e.subscription_state from atum_store.renewal_receipt r join atum_store.entitlement e on e.id=r.entitlement_id where r.entitlement_id=$1",
      [poor.entitlement.id],
    );
    if (
      refusal.rows[0].refusal_code !== "insufficient_protons" ||
      refusal.rows[0].subscription_state !== "lapsed"
    )
      throw new Error("insufficient renewal was not terminal");
    const terminalBeforeTopup = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    await pool.query(
      "select ledger.topup($1,$2,'atum-store-late-funds','atum-store-late-funds')",
      [buyer, "10000000"],
    );
    await service.processDueRenewals();
    const terminalOps = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    if (terminalOps.rows[0].count !== terminalBeforeTopup.rows[0].count)
      throw new Error("funded replay charged an insufficient terminal renewal");
    // The first protected prefix is frozen to the entitlement's purchased
    // revision. A later purchase cannot rewrite an existing task, while a
    // revoked entitlement attached to that task denies further resolution.
    const protectedOffer = "5ea7a6e0-0000-4000-8000-000000000050",
      protectedKey = "5ea7a6e0-0000-4000-8000-000000000051";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/protected-one','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345a')",
    );
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ('proof-protected-r1','skill/protected-one','first immutable private instruction')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,1,'skill/protected-one','offer_protected_one','variant_protected_one','seller_test',$2,1000,'agent','one_time','cloud','proof-protected-r1')",
      [protectedOffer, seller],
    );
    const conversationId = "!atum-store-proof:example.test";
    const emptyTask = await service.createTask(
      { principal: buyer, assistantId: assistant },
      { assistantId: assistant, conversationId },
    );
    const emptyPin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: emptyTask.taskId, assistantId: assistant, conversationId },
    );
    const unpinnedEmpty = await repo.pool.query(
      "select prefix from atum_store.conversation_pin where task_id=$1",
      [emptyTask.taskId],
    );
    if (emptyPin.prefix !== "" || unpinnedEmpty.rows[0]?.prefix !== null)
      throw new Error("empty protected resolve persisted a blocking prefix");
    const protectedPurchase = (await service.purchase(
      { principal: buyer, assistantId: assistant },
      {
        offerId: protectedOffer,
        offerVersion: 1,
        idempotencyKey: protectedKey,
        assistantId: assistant,
      },
    )) as any;
    if (protectedPurchase.outcome !== "purchased")
      throw new Error("protected entitlement purchase failed");
    const task = await service.createTask(
      { principal: buyer, assistantId: assistant },
      { assistantId: assistant, conversationId },
    );
    if (task.taskId === emptyTask.taskId)
      throw new Error("purchase did not mint fresh task context for same room");
    const initialPin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: task.taskId, assistantId: assistant, conversationId },
    );
    if (
      initialPin.prefix !== "first immutable private instruction" ||
      !initialPin.revision
    )
      throw new Error(
        "protected task did not use purchased immutable revision",
      );
    const nextProtectedOffer = "5ea7a6e0-0000-4000-8000-000000000052",
      nextProtectedKey = "5ea7a6e0-0000-4000-8000-000000000053";
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ('skill/protected-two','skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#12345b')",
    );
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ('proof-protected-r2','skill/protected-two','later private instruction')",
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,1,'skill/protected-two','offer_protected_two','variant_protected_two','seller_test',$2,1000,'agent','one_time','cloud','proof-protected-r2')",
      [nextProtectedOffer, seller],
    );
    const nextProtectedPurchase = (await service.purchase(
      { principal: buyer, assistantId: assistant },
      {
        offerId: nextProtectedOffer,
        offerVersion: 1,
        idempotencyKey: nextProtectedKey,
        assistantId: assistant,
      },
    )) as any;
    if (nextProtectedPurchase.outcome !== "purchased")
      throw new Error("later protected grant purchase failed");
    const stablePin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: task.taskId, assistantId: assistant, conversationId },
    );
    if (
      stablePin.prefix !== initialPin.prefix ||
      stablePin.revision !== initialPin.revision
    )
      throw new Error("later protected grant rewrote existing task prefix");
    const bothTask = await service.createTask(
      { principal: buyer, assistantId: assistant },
      { assistantId: assistant, conversationId },
    );
    if (bothTask.taskId === task.taskId)
      throw new Error("second protected grant did not mint a fresh task context");
    const bothPin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: bothTask.taskId, assistantId: assistant, conversationId },
    );
    if (bothPin.prefix !== "first immutable private instruction\nlater private instruction")
      throw new Error("fresh task did not append both purchased protected revisions");
    await repo.pool.query("update atum_store.protected_revision set retired_at=now() where revision='proof-protected-r1'");
    const retiredTask = await service.createTask({ principal: buyer, assistantId: assistant }, { assistantId: assistant, conversationId });
    for (let attempt = 0; attempt < 2; attempt++) {
      const retiredPin = await service.pinProtected({ principal: buyer, assistantId: assistant }, { taskId: retiredTask.taskId, assistantId: assistant, conversationId });
      if (retiredPin.prefix !== "later private instruction") throw new Error("retired revision poisoned another valid grant on repeated resolve");
    }
    await repo.pool.query(
      "update atum_store.entitlement set state='revoked' where id=$1",
      [protectedPurchase.entitlement.id],
    );
    let denied: any;
    try {
      await service.pinProtected(
        { principal: buyer, assistantId: assistant },
        { taskId: bothTask.taskId, assistantId: assistant, conversationId },
      );
    } catch (error) {
      denied = error;
    }
    if (denied?.status !== 403 || denied?.code !== "protected_access_denied")
      throw new Error("revoked pinned entitlement was not a stable 403 denial");
    const remainingTask = await service.createTask(
      { principal: buyer, assistantId: assistant },
      { assistantId: assistant, conversationId },
    );
    const remainingPin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: remainingTask.taskId, assistantId: assistant, conversationId },
    );
    if (remainingPin.prefix !== "later private instruction")
      throw new Error("fresh task after a partial revoke did not retain remaining content");
    await repo.pool.query(
      "update atum_store.entitlement set state='revoked' where id=$1",
      [nextProtectedPurchase.entitlement.id],
    );
    const freeTask = await service.createTask(
      { principal: buyer, assistantId: assistant },
      { assistantId: assistant, conversationId },
    );
    const freePin = await service.pinProtected(
      { principal: buyer, assistantId: assistant },
      { taskId: freeTask.taskId, assistantId: assistant, conversationId },
    );
    if (freePin.prefix !== "")
      throw new Error("last protected revoke did not restore free chat prefix");
    // A paid purchase reversal invokes the real ledger reverse function and
    // revokes its entitlement rather than deleting purchase history.
    const basePurchase = results.find(
      (r: any) => r.outcome === "purchased",
    ) as any;
    await service.reversePurchase(
      basePurchase.purchase.id,
      "integration reversal",
      "operator@test",
    );
    const reversed = await repo.pool.query(
      "select p.state,e.state entitlement_state from atum_store.purchase p join atum_store.entitlement e on e.purchase_id=p.id where p.id=$1",
      [basePurchase.purchase.id],
    );
    if (
      reversed.rows[0].state !== "reversed" ||
      reversed.rows[0].entitlement_state !== "revoked"
    )
      throw new Error("reversal did not revoke entitlement");
    // A committed renewal whose reply was lost is refunded under its original
    // effect keys when the operator reverses the hire. No due worker can resume it.
    await repo.pool.query(
      "update atum_store.entitlement set renew_at=$2,subscription_state='active' where id=$1",
      [monthly.entitlement.id, new Date(Date.now() - 3600000).toISOString()],
    );
    loseReply = true;
    await recovering.processDueRenewals();
    const pendingRenewal = await pool.query(
      "select count(*)::int count from atum_store.renewal_receipt where entitlement_id=$1 and not settled and refusal_code is null",
      [monthly.entitlement.id],
    );
    if (pendingRenewal.rows[0].count !== 1)
      throw new Error("lost renewal receipt was not retained");
    await Promise.all([
      service.reversePurchase(
        monthly.purchase.id,
        "hire refund",
        "operator@test",
      ),
      service.processDueRenewals(),
    ]);
    const refundOps = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    await service.processDueRenewals();
    const afterRefund = await pool.query(
      "select count(*)::int count from ledger.operations where idempotency_key like 'renew:%'",
    );
    if (afterRefund.rows[0].count !== refundOps.rows[0].count)
      throw new Error("reversed hire incurred a later renewal");
    // A paid skill pack with a live, same-item protected revision sells through the production
    // delivery check (skill: true) on the real ledger: one hold, one settlement, one grant.
    const packBuyer = "5ea7a6e0-0000-4000-8000-0000000000a1",
      packSeller = "5ea7a6e0-0000-4000-8000-0000000000a2",
      packAssistant = "5ea7a6e0-0000-4000-8000-0000000000a3",
      packItem = "skill/integration-pack",
      packOffer = "5ea7a6e0-0000-4000-8000-0000000000a4",
      packRevision = "e".repeat(64),
      packPrice = 19000n;
    await pool.query(
      "insert into atum.principals (id,kind,state) values ($1,'human','active'),($2,'human','active') on conflict do nothing",
      [packBuyer, packSeller],
    );
    await pool.query("select ledger.topup($1, $2, 'atum-store-pack', 'atum-store-pack:topup')", [packBuyer, "100000"]);
    await repo.pool.query(
      "insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent) values ($1,'skill','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','{\"vi\":\"x\"}','[]','x','#123456')",
      [packItem],
    );
    await repo.pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ($1,$2,'reviewed pack body')",
      [packRevision, packItem],
    );
    await repo.pool.query(
      "insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,protected_revision) values ($1,1,$2,'offer_pack_test','variant_pack_test','seller_pack',$3,$4,'agent','one_time','cloud',$5)",
      [packOffer, packItem, packSeller, packPrice.toString(), packRevision],
    );
    await repo.bindCustomer(packBuyer, "customer_pack_test");
    let packOrders = 0;
    const productionService = new AtumStoreService({} as any, {
      repo,
      ledger,
      orders: { findByTransaction: async () => null, create: async () => ({ id: `order_pack_${++packOrders}` }) },
      delivery: { complete: async () => true },
      // The real Store transaction is under test; the Gateway statement is separately
      // exercised as an actual signed HTTP/verifier seam in gateway-readiness.unit.spec.ts.
      gatewayReadiness: { ready: async () => true },
    });
    const before = (await pool.query("select ledger.balances($1) balance", [packBuyer])).rows[0].balance;
    const pack = await productionService.purchase(
      { principal: packBuyer, assistantId: packAssistant },
      { offerId: packOffer, offerVersion: 1, idempotencyKey: "5ea7a6e0-0000-4000-8000-0000000000a5", assistantId: packAssistant } as any,
    );
    if (pack.outcome !== "purchased" || !pack.entitlement || pack.purchase.state !== "completed" || packOrders !== 1)
      throw new Error("a deliverable paid skill pack did not sell: " + JSON.stringify(pack));
    const after = (await pool.query("select ledger.balances($1) balance", [packBuyer])).rows[0].balance;
    if (BigInt(before.available) - BigInt(after.available) !== packPrice || BigInt(after.held) !== 0n)
      throw new Error("the paid skill pack was not charged exactly once");
    // New caps never override the production delivery/revision check. Missing requires
    // is durably refused through the real coordinator, with zero PostgreSQL hold rows.
    await repo.pool.query("update atum_store.catalog_item set requires='[\"skills.prefix.1\"]' where item_id=$1", [packItem]);
    const capAssistant = "5ea7a6e0-0000-4000-8000-0000000000b3";
    const capIntent = { offerId: packOffer, offerVersion: 1, assistantId: capAssistant,
      idempotencyKey: "5ea7a6e0-0000-4000-8000-0000000000b5" };
    const countOps = async () => (await pool.query("select count(*)::int n from ledger.operations")).rows[0].n;
    const beforeOps = await countOps();
    const refusedCaps = await productionService.purchase({ principal: packBuyer, assistantId: capAssistant }, capIntent);
    if (JSON.stringify(refusedCaps) !== JSON.stringify({ outcome: "refused", code: "offer_unavailable" }))
      throw new Error("missing capability was not refused");
    const capRefusal = await repo.getPurchase(packBuyer, capIntent.idempotencyKey);
    const effects = (await pool.query("select count(*)::int n from ledger.operations where idempotency_key like $1", [`store:${capRefusal.id}:%`])).rows[0].n;
    if (effects !== 0 || capRefusal.ledger_hold_id !== null || packOrders !== 1 || await countOps() !== beforeOps)
      throw new Error("capability refusal created a hold/order/effect");
    const identity = { principal: packBuyer, assistantId: capAssistant, caps: ["skills.prefix.1"] };
    if (JSON.stringify(await productionService.purchase(identity, capIntent)) !== JSON.stringify(refusedCaps))
      throw new Error("a capability change reopened a durable refusal");
    const admittedCaps = await productionService.purchase(identity, { ...capIntent, idempotencyKey: "5ea7a6e0-0000-4000-8000-0000000000b6" });
    if (admittedCaps.outcome !== "purchased" || admittedCaps.purchase.state !== "completed" || Number(packOrders) !== 2)
      throw new Error("a deliverable capability-declared item did not sell");
    const ordersAfterAdmission = packOrders;
    const unreadyIntent = { ...capIntent, idempotencyKey: "5ea7a6e0-0000-4000-8000-0000000000b7" };
    const beforeUnavailable = await countOps();
    const unavailable = new AtumStoreService({} as any, {
      repo, ledger,
      orders: { findByTransaction: async () => null, create: async () => ({ id: `order_pack_${++packOrders}` }) },
      delivery: { complete: async () => true },
      gatewayReadiness: { ready: async () => false },
    });
    const unavailableResult = await unavailable.purchase(identity, unreadyIntent);
    const unavailablePurchase = await repo.getPurchase(packBuyer, unreadyIntent.idempotencyKey);
    const unavailableEffects = (await pool.query("select count(*)::int n from ledger.operations where idempotency_key like $1", [`store:${unavailablePurchase.id}:%`])).rows[0].n;
    if (JSON.stringify(unavailableResult) !== JSON.stringify({ outcome: "refused", code: "offer_unavailable" }) ||
        unavailableEffects !== 0 || unavailablePurchase.ledger_hold_id !== null || packOrders !== ordersAfterAdmission || await countOps() !== beforeUnavailable)
      throw new Error("Gateway-unready paid offer created a money effect");
    const visible = (await repo.listItems(packBuyer)).find(row => row.itemId === packItem);
    if (JSON.stringify(visible?.requires) !== '["skills.prefix.1"]') throw new Error("repository lost internal requirements");
    console.log("Store requires proof: durable capability and Gateway refusals, zero holds/orders, declared capability sells");
    const invariants = await pool.query(
      "select * from ledger.check_invariants()",
    );
    if (
      !invariants.rows.length ||
      invariants.rows.some((row) => row.ok !== true)
    )
      throw new Error(
        `ledger invariants failed: ${JSON.stringify(invariants.rows)}`,
      );
    await repo.close();
    console.log("atum-store real PostgreSQL ledger proof passed");
  } finally {
    await pool.end();
  }
}

void main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
