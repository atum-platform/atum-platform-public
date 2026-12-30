import { personalHireProof } from "./personal-ledger-proof";
/** Real disposable Postgres/ledger proof, invoked by prove-atum-store-postgres.sh. */
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { AtumStoreRepository } from "../repository";
import { AtumStoreService } from "../service";
import { giftExport, type GrantInput } from "../grants";

async function main() {
  const dsn = process.env.ATUM_STORE_TEST_DSN;
  if (!dsn) throw new Error("ATUM_STORE_TEST_DSN is required");
  const repo = new AtumStoreRepository(dsn);
  const principal = "5ea7a6e0-0000-4000-8000-000000001001";
  const other = "5ea7a6e0-0000-4000-8000-000000001002";
  const seller = "5ea7a6e0-0000-4000-8000-000000000002";
  const sql = (text: string, args: unknown[] = []) =>
    repo.pool.query(text, args);
  const input: GrantInput = {
    principal,
    itemId: "pet/gigi",
    reason: "rollout_gift",
    idempotencyKey: "rollout-gift/gigi",
    grantedBy: "store_operator",
    note: "rollout-gift-backfill",
  };
  try {
    const migration = await readFile(
      `${__dirname}/../migrations/20261007010000_store_grants.sql`,
      "utf8",
    );
    await sql(migration);
    await sql(migration);
    const offers = new Map<string, string>();
    for (const slug of ["gigi", "cookie", "mochi", "bailey"]) {
      const itemId = `pet/${slug}`,
        offerId = randomUUID();
      offers.set(itemId, offerId);
      await sql(
        `insert into atum_store.catalog_item(item_id,kind,title,summary,description,try_prompt,glyph,accent)
      values($1,'pet','{}','{}','{}','{}','x','#123456') on conflict do nothing`,
        [itemId],
      );
      await sql(
        `insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,runtime_metadata)
      values($1,1,$2,$3,$4,'seller_test',$5,1000,'account','one_time','bundled',$6)`,
        [
          offerId,
          itemId,
          `offer-${slug}`,
          `variant-${slug}`,
          seller,
          JSON.stringify({
            pet: { type: "house_asset", petId: slug, sha256: "e".repeat(64) },
          }),
        ],
      );
    }
    const counts = async () =>
      (
        await sql(`select (select count(*)::int from atum_store."grant") grants,
    (select count(*)::int from atum_store.purchase) purchases,(select count(*)::int from ledger.operations) operations`)
      ).rows[0];
    const before = await counts();
    assert.equal((await repo.grant(input)).outcome, "planned");
    assert.deepEqual(await counts(), before);
    const results = await Promise.all(
      Array.from({ length: 6 }, () => repo.grant(input, true)),
    );
    assert.equal(results.filter((r) => r.outcome === "granted").length, 1);
    assert.equal(new Set(results.map((r) => r.entitlementId)).size, 1);
    const first = results.find((r) => r.outcome === "granted")!;
    assert.equal(
      (await repo.getEntitlement(principal, input.itemId, null))?.source,
      "gift",
    );
    const never = async () => {
      throw new Error("gift reached a ledger hold or order");
    };
    const service = new AtumStoreService(
      {},
      {
        repo,
        ledger: { hold: never, settlePurchase: never, release: never },
        orders: { findByTransaction: never, create: never },
        offerable: async () => true,
      },
    );
    assert.equal(
      (
        await service.purchase(
          { principal, assistantId: null },
          {
            offerId: offers.get(input.itemId)!,
            offerVersion: 1,
            idempotencyKey: randomUUID(),
          },
        )
      ).outcome,
      "already_owned",
    );
    assert.equal(
      (await repo.petAssets(principal)).some((a) => a.itemId === input.itemId),
      true,
    );
    assert.equal((await counts()).operations, before.operations);
    assert.equal((await counts()).purchases, before.purchases);
    await assert.rejects(
      repo.grant({ ...input, note: "changed" }, true),
      /grant_replay_conflict/,
    );
    await assert.rejects(
      repo.grant(
        { ...input, itemId: "pet/hatch", idempotencyKey: "rollout-gift/hatch" },
        true,
      ),
      /grant_input_denied/,
    );
    await assert.rejects(
      repo.revokeGrant(other, first.grantId!, true),
      /grant_not_found/,
    );
    assert.equal(
      (await repo.revokeGrant(principal, first.grantId!)).outcome,
      "planned",
    );
    assert.equal(
      (await repo.getEntitlement(principal, input.itemId, null))?.state,
      "active",
    );
    assert.equal(
      (await repo.revokeGrant(principal, first.grantId!, true)).outcome,
      "revoked",
    );
    assert.equal(
      await repo.getEntitlement(principal, input.itemId, null),
      null,
    );
    assert.equal((await repo.grant(input, true)).outcome, "replay");
    assert.equal(
      await repo.getEntitlement(principal, input.itemId, null),
      null,
      "replay never resurrects a revoked grant",
    );
    // Revoked ownership can be purchased on the real ledger, using existing recovery.
    await assert.rejects(repo.revokeGrant("-".repeat(36), first.grantId!, true), /grant_input_denied/);
    await assert.rejects(repo.revokeGrant(principal, "-".repeat(36), true), /grant_input_denied/);
    await sql(
      "insert into atum.principals(id,kind,state) values($1,'human','active')",
      [principal],
    );
    await sql(
      "select ledger.topup($1,100000,'grant-proof','grant-proof:topup')",
      [principal],
    );
    await repo.bindCustomer(principal, "customer_grant_proof");
    const orderIds = new Map<string, string>();
    let orderCount = 0;
    const buyer = new AtumStoreService(
      {},
      {
        repo,
        ledger: {
          ...personalHireProof,
          hold: async (p: string, a: bigint, k: string) =>
            (
              await sql("select ledger.hold($1,$2,'purchase',$3) result", [
                p,
                String(a),
                k,
              ])
            ).rows[0].result,
          settlePurchase: async (h: string, p: string, o: string, k: string) =>
            (
              await sql("select ledger.settle_purchase($1,$2,$3,$4) result", [
                h,
                p,
                o,
                k,
              ])
            ).rows[0].result,
          release: async (h: string, k: string) =>
            (await sql("select ledger.release($1,$2) result", [h, k])).rows[0]
              .result,
        },
        orders: {
          findByTransaction: async (k: string) =>
            orderIds.has(k) ? { id: orderIds.get(k)! } : null,
          create: async (v: any) => {
            const id = `grant-proof-${++orderCount}`;
            orderIds.set(v.metadata.atum_store_transaction_id, id);
            return { id };
          },
        },
        offerable: async () => true,
      },
    );
    assert.equal(
      (
        await buyer.purchase(
          { principal, assistantId: null },
          {
            offerId: offers.get(input.itemId)!,
            offerVersion: 1,
            idempotencyKey: randomUUID(),
          },
        )
      ).outcome,
      "purchased",
    );
    assert.equal(orderCount, 1);
    assert.equal(
      (
        await repo.grant(
          { ...input, idempotencyKey: "rollout-gift/gigi" },
          true,
        )
      ).outcome,
      "replay",
    );
    assert.equal(
      (
        await repo.grant(
          { ...input, reason: "promo", idempotencyKey: "bought" },
          true,
        )
      ).outcome,
      "already_owned",
    );
    // Enforce the operator policy lifetime ceiling, including after revocation.
    await sql(
      "update atum_store.grant_policy set max_per_principal=1 where reason='promo'",
    );
    await repo.grant(
      {
        ...input,
        itemId: "pet/cookie",
        reason: "promo",
        idempotencyKey: "promo-cookie",
      },
      true,
    );
    await assert.rejects(
      repo.grant(
        {
          ...input,
          itemId: "pet/mochi",
          reason: "promo",
          idempotencyKey: "promo-mochi",
        },
        true,
      ),
      /grant_policy_limit/,
    );
    await sql(
      "update atum_store.grant_policy set kinds=ARRAY['pet'],max_per_principal=4 where reason='promo'",
    );
    await sql(
      "delete from atum_store.grant_policy where reason='compensation'",
    );
    await assert.rejects(
      repo.grant(
        {
          ...input,
          itemId: "pet/mochi",
          reason: "compensation",
          idempotencyKey: "comp",
        },
        true,
      ),
      /grant_policy_denied/,
    );
    // A pre-entitlement paid recovery must not be replaced with a grant.
    await repo.withPurchaseLock(other, "pet/bailey", null, async () =>
      repo.insertPurchase({
        principal: other,
        idempotencyKey: randomUUID(),
        offerId: offers.get("pet/bailey")!,
        offerVersion: 1,
        assistantId: null,
        source: await repo.getOffer(offers.get("pet/bailey")!, 1),
      }),
    );
    await assert.rejects(
      repo.grant(
        {
          ...input,
          principal: other,
          itemId: "pet/bailey",
          idempotencyKey: "rollout-gift/bailey",
        },
        true,
      ),
      /grant_purchase_pending/,
    );
    const exported = giftExport([
      { principal: other, slug: "gigi" },
      { principal: other, slug: "cookie" },
    ]);
    let changed = 0;
    for (const row of exported)
      changed += (await repo.grant(row, true)).outcome === "granted" ? 1 : 0;
    assert.equal(changed, 2);
    changed = 0;
    for (const row of exported)
      changed += (await repo.grant(row, true)).outcome === "granted" ? 1 : 0;
    assert.equal(changed, 0);
    assert.throws(
      () => giftExport([{ principal, slug: "hatch" }]),
      /grant_input_denied/,
    );
    assert.throws(
      () =>
        giftExport([
          { principal, slug: "gigi" },
          { principal, slug: "gigi" },
        ]),
      /gift_export_denied/,
    );
    await assert.rejects(
      sql(
        `insert into atum_store.entitlement(id,principal,item_id,kind,delivery,source) values($1,$2,'pet/gigi','pet','bundled','gift')`,
        [randomUUID(), other],
      ),
      /entitlement_origin/,
    );
    const publicPrivileges = (
      await sql(
        "select count(*)::int n from information_schema.table_privileges where table_schema='atum_store' and grantee='PUBLIC'",
      )
    ).rows[0].n;
    assert.equal(publicPrivileges, 0);
    console.log(
      "STORE_GRANTS_POSTGRES_OK replay=dry-run=policy=cross-principal=no-hatch=no-double-ownership=pet-assets=backfill-zero-diff=revocation=paid-recovery",
    );
  } finally {
    await repo.pool.end();
  }
}
main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
