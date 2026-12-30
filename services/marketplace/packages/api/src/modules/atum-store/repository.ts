import { Pool, type PoolClient } from "pg";
import { AsyncLocalStorage } from "node:async_hooks";
import { randomUUID } from "node:crypto";
import { createHash } from "node:crypto";
import type {
  StoreEntitlement,
  StoreItem,
  StoreOffer,
  StorePurchase,
  StoreRefusal,
} from "./types";

import { validateGrant, type GrantInput } from "./grants";

type Row = Record<string, any>;
/** Readiness callback shared by the catalog and purchase paths. */
export type OfferableCheck = (offer: Row) => Promise<boolean>;

function personalized(row: Row): Row {
  if (row.billing_interval !== "month") return row;
  // The quoted version includes the account's once-only introductory eligibility.
  // Concurrent hires cannot silently turn a first-month quote into a renewal price.
  return {
    ...row,
    source_version: row.version,
    version: Number(row.version) * 2 - (row.intro_used ? 0 : 1),
    price_micro_protons: row.intro_used
      ? row.renewal_price_micro_protons
      : row.price_micro_protons,
  };
}

const date = (value: unknown) => new Date(String(value)).toISOString();
const offer = (row: Row): StoreOffer => ({
  id: row.offer_id,
  version: Number(row.version),
  priceMicroProtons: BigInt(row.price_micro_protons),
  scope: row.scope,
  billingInterval: row.billing_interval,
  delivery: row.delivery,
  ...(row.billing_interval === "month"
    ? { renewalPriceMicroProtons: BigInt(row.renewal_price_micro_protons) }
    : {}),
});
const purchase = (row: Row): StorePurchase => ({
  id: row.id,
  state: row.state,
  itemId: row.item_id,
  offerId: row.offer_id,
  offerVersion: Number(row.offer_version),
  idempotencyKey: row.idempotency_key,
  assistantId: row.assistant_id,
  amountMicroProtons: BigInt(row.amount_micro_protons),
  createdAt: date(row.created_at),
});
const entitlement = (row: Row): StoreEntitlement => ({
  source: row.source ?? "purchase",
  id: row.id,
  itemId: row.item_id,
  kind: row.kind,
  state: row.state,
  assistantId: row.assistant_id,
  delivery: row.delivery,
  grantedAt: date(row.granted_at),
  subscription: row.subscription_state
    ? {
        state: row.subscription_state,
        renewAt: date(row.renew_at),
        priceMicroProtons: BigInt(row.renewal_price_micro_protons),
        offerVersion: Number(row.renewal_offer_version),
      }
    : null,
});

// A hatch credit a person can still use: paid and settled, not reversed, its entitlement
// active and unconsumed, and no pet published with it.  A reservation that never finished
// does not count as a publication: the credit can still draft and can be re-published.
const USABLE_HATCH_CREDIT = `e.item_id in ('pet/hatch-first','pet/hatch')
  and e.state='active' and e.consumed_at is null
  and p.ledger_settled and p.state='completed' and p.reversal_reason is null
  and not exists(select 1 from atum_store.pet_publication done
    where done.credit_entitlement_id=e.id and done.state='completed')`;

export class AtumStoreRepository {
  readonly pool: Pool;
  constructor(dsn = process.env.DATABASE_URL) {
    if (!dsn) throw new Error("DATABASE_URL is required for atum-store");
    this.pool = new Pool({
      connectionString: dsn,
      max: 16,
      keepAlive: true,
      connectionTimeoutMillis: 5_000,
      idleTimeoutMillis: 30_000,
      statement_timeout: 10_000,
    });
    this.pool.on("error", (error) => {
      // Driver messages and attached clients can contain connection details.
      console.error("atum_store_pool_error", (error as NodeJS.ErrnoException).code ?? "unknown");
    });
  }
  private readonly context = new AsyncLocalStorage<PoolClient>();
  private get db() {
    return this.context.getStore() ?? this.pool;
  }
  // pg-pool removes its idle error listener during checkout. A disconnect
  // between queries (e.g. during a ledger call) must fail the operation.
  private async withClient<T>(fn: (client: PoolClient) => Promise<T>): Promise<T> {
    const held = this.context.getStore();
    if (held) return fn(held);
    const client = await this.pool.connect();
    let disconnected: Error | undefined;
    const onError = (error: Error) => { disconnected ??= error; };
    client.on("error", onError);
    let completed = false;
    try {
      const result = await this.context.run(client, () => fn(client));
      if (disconnected) throw disconnected;
      completed = true;
      return result;
    } catch (error) {
      throw disconnected ?? error;
    } finally {
      client.removeListener("error", onError);
      // Never reuse a session whose rollback or advisory unlock may have failed.
      client.release(!completed);
    }
  }
  private async withLock<T>(key: string, fn: () => Promise<T>): Promise<T> {
    return this.withClient(async (client) => {
      await client.query("select pg_advisory_lock(hashtextextended($1, 0))", [key]);
      try {
        return await fn();
      } finally {
        await client.query("select pg_advisory_unlock(hashtextextended($1, 0))", [key]);
      }
    });
  }
  /** One transaction on the client the caller's lock already holds (or a fresh one). */
  private async transaction<T>(fn: () => Promise<T>): Promise<T> {
    return this.withClient(async (client) => {
      await client.query("BEGIN");
      try {
        const result = await fn();
        await client.query("COMMIT");
        return result;
      } catch (error) {
        await client.query("ROLLBACK");
        throw error;
      }
    });
  }
  async withPurchaseLock<T>(
    principal: string,
    _itemId: string,
    _assistantId: string | null,
    fn: () => Promise<T>,
  ): Promise<T> {
    // The ownership and pending-purchase reads must serialize with grants and
    // recovery in other processes, including across the external payment step.
    return this.withLock(`atum-store-payer:${principal}`, fn);
  }
  /** Uses the same payer lock as purchase/recovery: grants cannot race a paid checkout. */
  async grant(input: GrantInput, apply = false) {
    validateGrant(input);
    if (typeof apply!=="boolean") throw new Error("grant_input_denied");
    return this.withPurchaseLock(input.principal, input.itemId, null, () => this.transaction(async () => {
      if (!apply) await this.db.query("set transaction read only");
      const replay = (await this.db.query(`select g.*,e.id entitlement_id from atum_store."grant" g
        left join atum_store.entitlement e on e.grant_id=g.id where g.principal=$1 and g.idempotency_key=$2`,
        [input.principal,input.idempotencyKey])).rows[0];
      if (replay) {
        if (replay.item_id!==input.itemId || replay.reason!==input.reason || replay.granted_by!==input.grantedBy || replay.note!==input.note)
          throw new Error("grant_replay_conflict");
        return {outcome:"replay",grantId:replay.id,entitlementId:replay.entitlement_id,state:replay.state};
      }
      const policy = (await this.db.query("select * from atum_store.grant_policy where reason=$1" + (apply ? " for share" : ""),[input.reason])).rows[0];
      const item = (await this.db.query("select kind from atum_store.catalog_item where item_id=$1",[input.itemId])).rows[0];
      if (!policy || !item || !policy.kinds.includes(item.kind) || item.kind!=="pet") throw new Error("grant_policy_denied");
      const owned = (await this.db.query("select id from atum_store.entitlement where principal=$1 and item_id=$2 and assistant_id is null and state='active' and consumed_at is null",[input.principal,input.itemId])).rows[0];
      if (owned) return {outcome:"already_owned",entitlementId:owned.id};
      // Recovery may hold money before creating its entitlement; never interpose a free grant.
      if (await this.pendingPurchase(input.principal,input.itemId,null)) throw new Error("grant_purchase_pending");
      const count = (await this.db.query('select count(*)::integer n from atum_store."grant" where principal=$1 and reason=$2',[input.principal,input.reason])).rows[0].n;
      if (count>=policy.max_per_principal) throw new Error("grant_policy_limit");
      if (!apply) return {outcome:"planned"};
      const id = randomUUID(), entitlementId = randomUUID();
      await this.db.query(`insert into atum_store."grant"(id,principal,item_id,reason,idempotency_key,granted_by,note)
        values($1,$2,$3,$4,$5,$6,$7)`,[id,input.principal,input.itemId,input.reason,input.idempotencyKey,input.grantedBy,input.note]);
      const source = input.reason==="rollout_gift" ? "gift" : input.reason;
      await this.db.query(`insert into atum_store.entitlement(id,grant_id,source,principal,item_id,kind,assistant_id,delivery)
        values($1,$2,$3,$4,$5,'pet',null,'bundled')`,[entitlementId,id,source,input.principal,input.itemId]);
      return {outcome:"granted",grantId:id,entitlementId};
    }));
  }
  async revokeGrant(principal: string, grantId: string, apply = false) {
    if (typeof apply!=="boolean") throw new Error("grant_input_denied");
    const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
    if (!uuid.test(principal) || !uuid.test(grantId)) throw new Error("grant_input_denied");
    return this.withPurchaseLock(principal,"",null,async () => {
      const grant = (await this.db.query('select g.state,e.id entitlement_id from atum_store."grant" g join atum_store.entitlement e on e.grant_id=g.id where g.id=$1 and g.principal=$2',[grantId,principal])).rows[0];
      if (!grant) throw new Error("grant_not_found");
      return this.withEntitlementLock(grant.entitlement_id,() => this.transaction(async () => {
        if (!apply) await this.db.query("set transaction read only");
        if (grant.state==="revoked") return {outcome:"replay"};
        if (!apply) return {outcome:"planned"};
        await this.db.query(`update atum_store."grant" set state='revoked',revoked_at=now() where id=$1 and principal=$2`,[grantId,principal]);
        await this.db.query("update atum_store.entitlement set state='revoked' where grant_id=$1 and principal=$2",[grantId,principal]);
        return {outcome:"revoked"};
      }));
    });
  }
  async listItems(principal: string, offerable?: OfferableCheck): Promise<StoreItem[]> {
    // Both hatch offers stay hidden while an unfinished publication holds an unconsumed
    // credit, exactly when purchase() refuses a second one (pet_credit_reserved).  That is
    // never permanent: the credit itself stays listed (listEntitlements) and a new request
    // replaces the reservation (beginPetPublication); publishing consumes it and brings
    // pet/hatch back, and a refund revokes it.
    const { rows } = await this.db.query(
      `select i.*, o.offer_id, o.version, o.price_micro_protons, o.scope,
      o.billing_interval, o.delivery, o.renewal_price_micro_protons, o.protected_revision,
      (o.protected_revision is not null and o.protected_revision ~ '^[a-f0-9]{64}$' and exists(
        select 1 from atum_store.protected_revision pr
        where pr.revision=o.protected_revision and pr.item_id=i.item_id and pr.retired_at is null and octet_length(pr.body) > 0
      )) protected_revision_live,
      exists(select 1 from atum_store.purchase p where p.principal=$1 and p.item_id=i.item_id and p.billing_interval='month' and (p.ledger_settled or exists(select 1 from atum_store.entitlement e where e.purchase_id=p.id))) intro_used
      from atum_store.catalog_item i left join lateral (select * from atum_store.offer_version where item_id=i.item_id and active order by version desc limit 1) o on true
      where i.active and (
        i.item_id <> 'pet/hatch-first' or not exists(
          select 1 from atum_store.purchase p
          where p.principal=$1 and p.item_id='pet/hatch-first'
            and (p.ledger_settled or exists(select 1 from atum_store.entitlement e where e.purchase_id=p.id))
        )
      ) and (i.item_id not in ('pet/hatch-first','pet/hatch') or not exists (
        select 1 from atum_store.pet_publication pp
        join atum_store.entitlement e on e.id=pp.credit_entitlement_id
        where pp.principal=$1 and pp.state='reserved' and e.state='active' and e.consumed_at is null
      )) order by i.sort_order, i.item_id`,
      [principal],
    );
    return Promise.all(rows.map(async (row: Row) => ({
      itemId: row.item_id,
      audiences: row.audiences ?? ["personal"],
      requires: row.requires,
      install: row.install,
      kind: row.kind,
      title: row.title,
      summary: row.summary,
      description: row.description,
      tryPrompt: row.try_prompt,
      needs: row.needs,
      glyph: row.glyph,
      accent: row.accent,
      featured: row.featured,
      sortOrder: row.sort_order,
      offer: row.offer_id ? offer(personalized(row)) : null,
      ...(offerable ? { deliverable: !!row.offer_id && await offerable(row) } : {}),
    })));
  }
  async listEntitlements(principal: string): Promise<StoreEntitlement[]> {
    const { rows } = await this.db.query(
      // A hatch credit whose publication was reserved but never finished stays listed:
      // a reinstall, a second device or a lost local copy publishes it again with a new
      // request (beginPetPublication replaces the reservation).
      `select e.* from atum_store.entitlement e where e.principal=$1 and
       (e.item_id not in ('pet/hatch-first','pet/hatch') or
        (e.consumed_at is null and not exists (
          select 1 from atum_store.pet_publication pp where pp.credit_entitlement_id=e.id and pp.state='completed'
        ))) order by e.granted_at desc`,
      [principal],
    );
    return rows.map(entitlement);
  }
  async listPurchases(principal: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.purchase where principal=$1 and refusal_code is null order by created_at desc",
      [principal],
    );
    return rows.map(purchase);
  }
  async customerForPrincipal(principal: string) {
    const { rows } = await this.db.query(
      "select customer_id from atum_store.principal_customer where principal=$1",
      [principal],
    );
    return rows[0]?.customer_id as string | undefined;
  }
  async bindCustomer(principal: string, customerId: string) {
    const { rows } = await this.db.query(
      "insert into atum_store.principal_customer (principal,customer_id) values ($1,$2) on conflict (principal) do update set principal=excluded.principal returning customer_id",
      [principal, customerId],
    );
    return rows[0].customer_id as string;
  }
  async getEntitlement(
    principal: string,
    itemId: string,
    assistantId: string | null,
  ) {
    await this.db.query(
      "update atum_store.entitlement set state='revoked' where principal=$1 and item_id=$2 and assistant_id is not distinct from $3 and state='active' and subscription_state in ('cancelled','lapsed') and renew_at<=now()",
      [principal, itemId, assistantId]);
    const { rows } = await this.db.query(
      "select * from atum_store.entitlement where principal=$1 and item_id=$2 and assistant_id is not distinct from $3 and state='active' and (item_id not in ('pet/hatch-first','pet/hatch') or consumed_at is null) limit 1",
      [principal, itemId, assistantId],
    );
    return rows[0] ? entitlement(rows[0]) : null;
  }
  async renewalContentAvailable(purchaseId: string) {
    const { rows } = await this.db.query(
      "select not exists(select 1 from atum_store.purchase_protected_revision p join atum_store.protected_revision r on r.revision=p.revision where p.purchase_id=$1 and r.retired_at is not null) available", [purchaseId]);
    return rows[0]?.available === true;
  }
  async pendingPurchase(principal: string, itemId: string, assistantId: string | null) {
    const { rows } = await this.db.query(
      "select * from atum_store.purchase where principal=$1 and item_id=$2 and assistant_id is not distinct from $3 and refusal_code is null and reversal_reason is null and state in ('delivery_pending','granted') order by created_at limit 1",
      [principal, itemId, assistantId],
    );
    return rows[0] ?? null;
  }
  async pendingHatchPurchase(principal: string) {
    const { rows } = await this.db.query(
      `select * from atum_store.purchase
       where principal=$1 and item_id in ('pet/hatch-first','pet/hatch')
         and refusal_code is null and reversal_reason is null
         and state in ('delivery_pending','granted')
       order by created_at limit 1`,
      [principal],
    );
    return rows[0] ?? null;
  }
  async getPurchase(principal: string, key: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.purchase where principal=$1 and idempotency_key=$2",
      [principal, key],
    );
    return rows[0] ?? null;
  }
  async getPurchaseById(principal: string, id: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.purchase where principal=$1 and id=$2",
      [principal, id],
    );
    return rows[0] ?? null;
  }
  async getOffer(id: string, version?: number) {
    const { rows } = await this.db.query(
      `select o.*, i.kind, i.requires from atum_store.offer_version o join atum_store.catalog_item i on i.item_id=o.item_id where o.offer_id=$1 ${version ? "and o.version=$2" : "and o.active and i.active"} order by o.version desc limit 1`,
      version ? [id, version] : [id],
    );
    return rows[0] ?? null;
  }
  async purchaseOffer(principal: string, id: string) {
    const current = await this.getOffer(id);
    if (!current) return null;
    const used = await this.db.query(
      "select 1 from atum_store.purchase p where p.principal=$1 and p.item_id=$2 and p.billing_interval='month' and (p.ledger_settled or exists(select 1 from atum_store.entitlement e where e.purchase_id=p.id)) limit 1",
      [principal, current.item_id],
    );
    return personalized({ ...current, intro_used: Boolean(used.rows.length) });
  }
  async activeHatchCredit(principal: string) {
    const { rows } = await this.db.query(
      `select e.* from atum_store.entitlement e
       where e.principal=$1 and e.item_id in ('pet/hatch-first','pet/hatch')
         and e.state='active' and e.consumed_at is null
         and not exists(select 1 from atum_store.pet_publication pp where pp.credit_entitlement_id=e.id)
       order by e.granted_at limit 1`,
      [principal],
    );
    return rows[0] ? entitlement(rows[0]) : null;
  }
  async hasReservedHatchCredit(principal: string): Promise<boolean> {
    const { rows } = await this.db.query(
      `select 1 from atum_store.pet_publication pp
       join atum_store.entitlement e on e.id=pp.credit_entitlement_id
       where pp.principal=$1 and pp.state='reserved'
         and e.state='active' and e.consumed_at is null limit 1`,
      [principal],
    );
    return rows.length > 0;
  }
  /** The Store projection that proves a hatch credit for drafting (Shell -> SQL 0193). */
  async usableHatchCredit(principal: string): Promise<{ entitlementId: string; itemId: string } | null> {
    const { rows } = await this.db.query(
      `select e.id,e.item_id from atum_store.entitlement e
       left join atum_store.purchase p on p.id=e.purchase_id
       where e.principal=$1 and ${USABLE_HATCH_CREDIT}
       order by e.granted_at, e.id limit 1`,
      [principal],
    );
    return rows[0] ? { entitlementId: rows[0].id, itemId: rows[0].item_id } : null;
  }
  async insertPurchase(input: {
    principal: string;
    idempotencyKey: string;
    offerId: string;
    offerVersion: number;
    assistantId: string | null;
    source?: Row;
    refusal?: StoreRefusal | "offer_changed";
    refusalOffer?: StoreOffer;
  }) {
    const source = input.source;
    const id = randomUUID(),
      transactionId = `atum-store:${id}`;
    return this.transaction(async () => {
      const { rows } = await this.db.query(
        `insert into atum_store.purchase (id,principal,idempotency_key,offer_id,offer_version,assistant_id,item_id,kind,delivery,billing_interval,amount_micro_protons,seller_id,seller_principal,medusa_offer_id,medusa_variant_id,transaction_id,refusal_code,refusal_offer,renewal_consent,renewal_price_micro_protons,renewal_offer_version)
      values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21) on conflict (principal,idempotency_key) do nothing returning *`,
        [
          id,
          input.principal,
          input.idempotencyKey,
          input.offerId,
          input.offerVersion,
          input.assistantId,
          source?.item_id ?? input.offerId,
          source?.kind ?? null,
          source?.delivery ?? null,
          source?.billing_interval ?? null,
          source?.price_micro_protons ?? 0,
          source?.seller_id ?? null,
          source?.seller_principal ?? null,
          source?.medusa_offer_id ?? null,
          source?.medusa_variant_id ?? null,
          transactionId,
          input.refusal ?? null,
          input.refusalOffer
            ? JSON.stringify(input.refusalOffer, (_key, value) =>
                typeof value === "bigint" ? value.toString() : value,
              )
            : null,
          source?.renewal_consent ?? false,
          source?.renewal_price_micro_protons ?? null,
          source?.renewal_offer_version ?? null,
        ],
      );
      const row =
        rows[0] ??
        (await this.getPurchase(input.principal, input.idempotencyKey));
      if (rows[0] && source?.protected_revision)
        await this.db.query(
          "insert into atum_store.purchase_protected_revision(purchase_id,revision) values ($1,$2) on conflict do nothing",
          [row.id, source.protected_revision],
        );
      return row;
    });
  }
  async updatePurchase(id: string, patch: Record<string, unknown>) {
    const entries = Object.entries(patch);
    const names = entries.map(([key], i) => `${key}=$${i + 2}`).join(", ");
    await this.db.query(
      `update atum_store.purchase set ${names ? names + ", " : ""}updated_at=now() where id=$1`,
      [id, ...entries.map(([, value]) => value)],
    );
  }
  async createEntitlement(row: Row) {
    const { rows } = await this.db.query(
      `insert into atum_store.entitlement (id,purchase_id,principal,item_id,kind,assistant_id,delivery,subscription_state,renew_at,renewal_price_micro_protons,renewal_offer_version,renewal_anchor_day)
      values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12) on conflict (purchase_id) do update set purchase_id=excluded.purchase_id returning *`,
      [
        row.id ?? randomUUID(),
        row.purchase_id,
        row.principal,
        row.item_id,
        row.kind,
        row.assistant_id,
        row.delivery,
        row.subscription_state,
        row.renew_at,
        row.renewal_price_micro_protons,
        row.renewal_offer_version,
        row.renewal_anchor_day,
      ],
    );
    return entitlement(rows[0]);
  }
  async getEntitlementForPurchase(purchaseId: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.entitlement where purchase_id=$1",
      [purchaseId],
    );
    return rows[0] ? entitlement(rows[0]) : null;
  }
  async petAssets(principal: string) {
    const { rows } = await this.db.query(
      `select e.id entitlement_id,e.item_id,o.runtime_metadata,
              pub.request_id,pub.sha256,pub.state publication_state
       from atum_store.entitlement e
       left join atum_store.purchase p on p.id=e.purchase_id
       left join lateral (select v.runtime_metadata from atum_store.offer_version v
         where (p.id is not null and v.offer_id=p.offer_id and v.version=p.offer_version)
            or (p.id is null and e.grant_id is not null and v.item_id=e.item_id and v.delivery='bundled')
         order by v.version desc,v.created_at desc,v.offer_id limit 1) o on true
       left join atum_store.pet_publication pub on pub.credit_entitlement_id=e.id and pub.principal=e.principal
       where e.principal=$1 and e.state='active' and p.reversal_reason is null
         and ((e.item_id in ('pet/gigi','pet/cookie','pet/mochi','pet/bailey'))
              or (e.item_id in ('pet/hatch-first','pet/hatch') and p.ledger_settled and pub.state='completed'))
       order by e.granted_at`,
      [principal],
    );
    return rows.flatMap((row: Row) => {
      const pet = row.runtime_metadata?.pet;
      if (row.item_id.startsWith("pet/hatch"))
        return row.publication_state === "completed"
          ? [{
              entitlementId: row.entitlement_id,
              itemId: row.item_id,
              petId: row.request_id,
              sha256: row.sha256,
              requestId: row.request_id,
            }]
          : [];
      if (
        pet?.type !== "house_asset" ||
        pet.petId !== row.item_id.slice("pet/".length) ||
        typeof pet.sha256 !== "string" ||
        !/^[a-f0-9]{64}$/.test(pet.sha256)
      )
        return [];
      return [{
        entitlementId: row.entitlement_id,
        itemId: row.item_id,
        petId: pet.petId,
        sha256: pet.sha256,
        requestId: null,
      }];
    });
  }
  /** The offer's reviewed protected revision exists for this item and is not retired. */
  async protectedRevisionLive(itemId: string, revision: string | null | undefined) {
    if (typeof revision !== "string" || !/^[a-f0-9]{64}$/.test(revision)) return false;
    const { rows } = await this.db.query(
      "select 1 from atum_store.protected_revision where revision=$1 and item_id=$2 and retired_at is null and octet_length(body) > 0",
      [revision, itemId],
    );
    return rows.length > 0;
  }
  async petDeliveryReady(purchaseId: string) {
    const { rows } = await this.db.query(
      `select p.item_id,p.delivery,o.runtime_metadata
       from atum_store.purchase p
       join atum_store.offer_version o on o.offer_id=p.offer_id and o.version=p.offer_version
       where p.id=$1`,
      [purchaseId],
    );
    const row = rows[0];
    if (!row) return false;
    if (row.delivery === "cloud") return true;
    const pet = row.runtime_metadata?.pet;
    if (row.item_id.startsWith("pet/hatch")) return pet?.type === "hatch_credit";
    return (
      ["pet/gigi", "pet/cookie", "pet/mochi", "pet/bailey"].includes(row.item_id) &&
      pet?.type === "house_asset" &&
      pet.petId === row.item_id.slice("pet/".length) &&
      typeof pet.sha256 === "string" && /^[a-f0-9]{64}$/.test(pet.sha256)
    );
  }
  async beginPetPublication(input: {
    principal: string;
    requestId: string;
    creditEntitlementId: string;
    sha256: string;
    displayName: string;
    description: string;
  }) {
    const existing = await this.db.query(
      "select * from atum_store.pet_publication where request_id=$1",
      [input.requestId],
    );
    if (existing.rows[0]) {
      const row = existing.rows[0];
      if (row.principal !== input.principal) return null;
      if (
        row.credit_entitlement_id !== input.creditEntitlementId ||
        row.sha256 !== input.sha256 ||
        row.display_name !== input.displayName ||
        row.description !== input.description
      )
        throw new Error("pet_publication_replay_conflict");
      return row;
    }
    const credit = await this.db.query(
      `select e.* from atum_store.entitlement e
       left join atum_store.purchase p on p.id=e.purchase_id
       where e.id=$1 and e.principal=$2 and ${USABLE_HATCH_CREDIT}`,
      [input.creditEntitlementId, input.principal],
    );
    if (!credit.rows[0]) return null;
    // An unfinished reservation must not hold a paid credit forever: its request lives
    // only in one desktop's local copy, which a reinstall, a second device or quarantine
    // loses.  The person's new request replaces it.  The credit is consumed only by
    // finishPetPublication, so it is still consumed once, and the replaced request's
    // finish no longer finds a publication (404).  The caller holds the payer and
    // entitlement locks, the same ones finish takes.
    const replaced = await this.db.query(
      `update atum_store.pet_publication
         set request_id=$1,sha256=$4,display_name=$5,description=$6
       where credit_entitlement_id=$2 and principal=$3 and state='reserved'
       returning *`,
      [
        input.requestId,
        input.creditEntitlementId,
        input.principal,
        input.sha256,
        input.displayName,
        input.description,
      ],
    );
    if (replaced.rows[0]) return replaced.rows[0];
    try {
      const { rows } = await this.db.query(
        `insert into atum_store.pet_publication
           (request_id,credit_entitlement_id,principal,sha256,display_name,description,state)
         values ($1,$2,$3,$4,$5,$6,'reserved') returning *`,
        [
          input.requestId,
          input.creditEntitlementId,
          input.principal,
          input.sha256,
          input.displayName,
          input.description,
        ],
      );
      return rows[0];
    } catch (error: any) {
      if (error?.code === "23505") throw new Error("pet_credit_reserved");
      throw error;
    }
  }
  async petPublicationForRequest(principal: string, requestId: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.pet_publication where request_id=$1 and principal=$2",
      [requestId, principal],
    );
    return rows[0] ?? null;
  }
  async finishPetPublication(principal: string, requestId: string) {
    const found = await this.db.query(
      "select * from atum_store.pet_publication where request_id=$1 and principal=$2",
      [requestId, principal],
    );
    if (!found.rows[0]) return null;
    const publication = found.rows[0];
    if (publication.state === "completed") return publication;
    // Consume the credit and complete the publication in one transaction.  A credit that
    // is already consumed while its only publication (credit_entitlement_id is unique) is
    // still reserved can only be this request's own finish, interrupted between the two
    // writes by an older build: complete it instead of leaving it paid and undelivered.
    // A replacement never follows a consumption (begin requires consumed_at null).
    return this.transaction(async () => {
      const consumed = await this.db.query(
        `update atum_store.entitlement set consumed_at=coalesce(consumed_at,now())
         where id=$1 and principal=$2 and state='active'
         returning id`,
        [publication.credit_entitlement_id, principal],
      );
      if (!consumed.rows.length) return null;
      const { rows } = await this.db.query(
        "update atum_store.pet_publication set state='completed',completed_at=coalesce(completed_at,now()) where request_id=$1 and principal=$2 returning *",
        [requestId, principal],
      );
      return rows[0] ?? null;
    });
  }
  async cancelEntitlement(principal: string, id: string) {
    const { rows } = await this.db.query(
      "update atum_store.entitlement set subscription_state='cancelled', cancelled_at=coalesce(cancelled_at,now()) where id=$1 and principal=$2 and subscription_state in ('active','cancelled') returning *",
      [id, principal],
    );
    return rows[0] ? entitlement(rows[0]) : null;
  }
  async listDueRenewals() {
    const { rows } = await this.db.query(
      `select e.*, p.offer_id,p.offer_version,p.medusa_variant_id,p.seller_id,p.seller_principal,p.medusa_customer_id,p.item_id,p.kind,p.delivery,p.transaction_id,p.amount_micro_protons,p.renewal_price_micro_protons,p.renewal_offer_version from atum_store.entitlement e left join atum_store.purchase p on p.id=e.purchase_id where (e.state='active' and p.reversal_reason is null and e.subscription_state='active' and e.renew_at <= now()) or exists(select 1 from atum_store.renewal_receipt r where r.entitlement_id=e.id and not r.settled and r.refusal_code is null and p.reversal_reason is null)`,
    );
    return rows;
  }
  async dueRenewal(id: string) {
    const { rows } = await this.db.query(
      `select e.*, coalesce((select min(r.period_start) from atum_store.renewal_receipt r where r.entitlement_id=e.id and not r.settled and r.refusal_code is null and p.reversal_reason is null),e.renew_at) renew_at, p.offer_id,p.medusa_variant_id,p.seller_id,p.seller_principal,p.medusa_customer_id,p.item_id,p.delivery,p.renewal_price_micro_protons,p.renewal_offer_version from atum_store.entitlement e left join atum_store.purchase p on p.id=e.purchase_id where e.id=$1 and ((e.state='active' and p.reversal_reason is null and e.subscription_state='active' and e.renew_at <= now()) or exists(select 1 from atum_store.renewal_receipt r where r.entitlement_id=e.id and not r.settled and r.refusal_code is null and p.reversal_reason is null))`,
      [id],
    );
    return rows[0] ?? null;
  }
  async withEntitlementLock<T>(id: string, fn: () => Promise<T>) {
    return this.withLock(`atum-store-renewal:${id}`, fn);
  }
  async renewalReceipt(entitlementId: string, periodStart: string) {
    const { rows } = await this.db.query(
      "select * from atum_store.renewal_receipt where entitlement_id=$1 and period_start=$2",
      [entitlementId, periodStart],
    );
    return rows[0] ?? null;
  }
  async createRenewalReceipt(row: Row) {
    const { rows } = await this.db.query(
      "insert into atum_store.renewal_receipt (id,entitlement_id,period_start,purchase_id) values ($1,$2,$3,$4) on conflict (entitlement_id,period_start) do update set entitlement_id=excluded.entitlement_id returning *",
      [randomUUID(), row.entitlement_id, row.period_start, row.purchase_id],
    );
    return rows[0];
  }
  async updateRenewalReceipt(id: string, patch: Row) {
    const e = Object.entries(patch),
      set = e.map(([k], i) => `${k}=$${i + 2}`).join(", ");
    await this.db.query(
      `update atum_store.renewal_receipt set ${set} where id=$1`,
      [id, ...e.map(([, v]) => v)],
    );
  }
  async lapseEntitlement(id: string) {
    await this.db.query(
      "update atum_store.entitlement set subscription_state='lapsed' where id=$1 and subscription_state='active'",
      [id],
    );
  }
  async advanceRenewal(id: string, renewAt: string) {
    await this.db.query(
      "update atum_store.entitlement set renew_at=$2 where id=$1 and subscription_state in ('active','cancelled')",
      [id, renewAt],
    );
  }
  async listAgentEntitlements() {
    const { rows } = await this.db.query(`select e.*, p.reversal_reason from atum_store.entitlement e
      join atum_store.purchase p on p.id=e.purchase_id
      join atum.principals principal on principal.id=e.principal and principal.kind='organization'
      where e.kind='agent' and e.assistant_id is not null and e.renew_at is not null`);
    return rows;
  }
  async listRecoverable() {
    const { rows } = await this.db.query(
      "select * from atum_store.purchase where refusal_code is null and state in ('delivery_pending','granted') order by updated_at asc, created_at asc, id asc limit 100",
    );
    return rows;
  }
  async createTask(
    principal: string,
    assistantId: string,
    conversationId: string,
  ) {
    const active = await this.db.query(
      `select e.id,p.revision from atum_store.entitlement e
       join atum_store.purchase_protected_revision p on p.purchase_id=e.purchase_id
       join atum_store.protected_revision r on r.revision=p.revision
       where e.principal=$1 and (e.assistant_id is null or e.assistant_id=$2)
       and e.state='active' and e.kind in ('skill','agent') and r.retired_at is null
       and (e.subscription_state is null or (e.subscription_state in ('active','cancelled') and e.renew_at>now()))
       order by e.id,p.revision`, [principal, assistantId]);
    const context = createHash("sha256").update(JSON.stringify(active.rows)).digest("hex");
    const { rows } = await this.db.query(
      `insert into atum_store.conversation_pin (principal,assistant_id,conversation_id,context_key) values ($1,$2,$3,$4)
       on conflict (principal,assistant_id,conversation_id,context_key) do update set principal=excluded.principal returning task_id`,
      [principal, assistantId, conversationId, context]);
    return { taskId: rows[0].task_id as string };
  }

  async resolveProtected(
    principal: string,
    assistantId: string,
    conversationId: string,
    taskId: string,
  ) {
    return this.withLock(`atum-store-task:${taskId}`, () =>
      this.resolveProtectedLocked(
        principal,
        assistantId,
        conversationId,
        taskId,
      ),
    );
  }
  private async resolveProtectedLocked(
    principal: string,
    assistantId: string,
    conversationId: string,
    taskId: string,
  ): Promise<{ taskId: string; prefix: string; revision: string }> {
    // Runtime access checks never mutate subscription state.
    const pin = await this.db.query(
      "select task_id,prefix,revision,context_key from atum_store.conversation_pin where principal=$1 and assistant_id=$2 and conversation_id=$3 and task_id=$4",
      [principal, assistantId, conversationId, taskId],
    );
    if (!pin.rows[0]) throw new Error("protected_task_denied");
    const attached = await this.db.query(
      "select entitlement_id from atum_store.conversation_pin_entitlement where task_id=$1",
      [taskId],
    );
    const authorized = await this.db.query(
      `select e.id,e.purchase_id from atum_store.entitlement e
      where e.principal=$1 and e.state='active' and (e.assistant_id is null or e.assistant_id=$2)
      and e.kind in ('skill','agent')
      and (e.subscription_state is null or (e.subscription_state in ('active','cancelled') and e.renew_at > now()))`,
      [principal, assistantId],
    );
    if (!authorized.rows.length && attached.rows.length)
      throw new Error("protected_access_denied");
    const active = new Set(authorized.rows.map((row: Row) => row.id));
    if (
      attached.rows.length &&
      attached.rows.some((row: Row) => !active.has(row.entitlement_id))
    )
      throw new Error("protected_access_denied");
    const retired = await this.db.query(
      "select 1 from atum_store.conversation_pin_entitlement c join atum_store.purchase_protected_revision p on p.purchase_id=(select purchase_id from atum_store.entitlement where id=c.entitlement_id) join atum_store.protected_revision r on r.revision=p.revision where c.task_id=$1 and r.retired_at is not null limit 1",
      [taskId],
    );
    if (retired.rows.length) throw new Error("protected_access_denied");
    if (pin.rows[0].prefix !== null)
      return {
        taskId,
        prefix: pin.rows[0].prefix,
        revision: pin.rows[0].revision,
      };
    const { rows } = await this.db.query(
      `select r.revision, r.body from atum_store.entitlement e join atum_store.purchase_protected_revision p on p.purchase_id=e.purchase_id join atum_store.protected_revision r on r.revision=p.revision
      where e.principal=$1 and e.state='active' and r.retired_at is null and (e.assistant_id is null or e.assistant_id=$2)
      and e.kind in ('skill','agent')
      and (e.subscription_state is null or (e.subscription_state in ('active','cancelled') and e.renew_at > now())) order by r.created_at, r.revision`,
      [principal, assistantId],
    );
    const currentContext = await this.db.query(
      `select e.id,p.revision from atum_store.entitlement e
       join atum_store.purchase_protected_revision p on p.purchase_id=e.purchase_id
       join atum_store.protected_revision r on r.revision=p.revision
       where e.principal=$1 and (e.assistant_id is null or e.assistant_id=$2)
       and e.state='active' and e.kind in ('skill','agent') and r.retired_at is null
       and (e.subscription_state is null or (e.subscription_state in ('active','cancelled') and e.renew_at>now()))
       order by e.id,p.revision`, [principal, assistantId]);
    if (createHash("sha256").update(JSON.stringify(currentContext.rows)).digest("hex") !== pin.rows[0].context_key)
      throw new Error("protected_context_changed");
    const prefix = rows.map((row: Row) => row.body).join("\n");
    if (Buffer.byteLength(prefix) > 1048576)
      throw new Error("protected_prefix_too_large");
    const revision = createHash("sha256")
      .update(rows.map((row: Row) => row.revision).join("\n"))
      .digest("hex");
    // Empty access is never frozen; a purchase in this room can mint a new context.
    if (!rows.length) return { taskId, prefix, revision };
    await this.db.query(
      "insert into atum_store.conversation_pin_entitlement (task_id,entitlement_id) select $1, unnest($2::uuid[]) on conflict do nothing",
      [taskId, [...new Set(currentContext.rows.map((row: Row) => row.id))]],
    );
    await this.db.query(
      "update atum_store.conversation_pin set revision=$5,prefix=$6 where principal=$1 and assistant_id=$2 and conversation_id=$3 and task_id=$4",
      [principal, assistantId, conversationId, taskId, revision, prefix],
    );
    return { taskId, prefix, revision };
  }
  async pinProtectedRevisions(_purchaseId: string, _itemId: string) {
    /* Snapshot is persisted by insertPurchase, before any external effect. */
  }
  async revokePurchase(id: string) {
    await this.db.query(
      "update atum_store.entitlement set state='revoked', subscription_state=case when subscription_state is null then null else 'cancelled' end where purchase_id=$1",
      [id],
    );
  }
  async tracePurchase(id: string) {
    const { rows } = await this.db.query(
      "select p.*, (select jsonb_agg(to_jsonb(e)) from atum_store.entitlement e where e.purchase_id=p.id) entitlements,(select jsonb_agg(to_jsonb(r)) from atum_store.renewal_receipt r where r.purchase_id=p.id) renewals from atum_store.purchase p where p.id=$1",
      [id],
    );
    return rows[0] ?? null;
  }

  async close() {
    await this.pool.end();
  }
}

export { offer, purchase, entitlement };
