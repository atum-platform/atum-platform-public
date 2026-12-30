import { readFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import path from "node:path";
import { Pool } from "pg";
import type { ExecArgs } from "@medusajs/framework/types";
import { ContainerRegistrationKeys } from "@medusajs/framework/utils";
import seed from "./seed-atum-staging";
import migrate from "./migrate-atum-store";
import {
  ATUM_STORE_MODULE,
  AtumStoreService,
} from "../modules/atum-store/service";
export default async function prove(args: ExecArgs) {
  const dsn = process.env.DATABASE_URL ?? "",
    url = new URL(dsn),
    port = Number(url.port);
  if (
    url.protocol !== "postgres:" ||
    url.hostname !== "127.0.0.1" ||
    !Number.isInteger(port) ||
    port < 1 ||
    port > 65_535
  )
    throw new Error("disposable loopback proof database required");
  const buyer = "16200000-0000-4000-8000-000000000001",
    seller = "16200000-0000-4000-8000-000000000002";
  process.env.ATUM_SEED_SELLER_PRINCIPAL = seller;
  process.env.ATUM_SEED_SELLER_EMAIL = "store-proof@atum.invalid";
  process.env.ATUM_SEED_SELLER_PASSWORD = "disposable-proof-password";
  process.env.ATUM_LEDGER_DSN = dsn + "?sslmode=disable";
  await seed(args);
  await migrate(args);
  const pool = new Pool({ connectionString: dsn });
  try {
    await pool.query(
      "create schema atum;create role service_role nologin;create role authenticated nologin;create table atum.principals(id uuid primary key,kind text,state text)",
    );
    await pool.query(
      "insert into atum.principals values ($1,'human','active'),($2,'human','active')",
      [buyer, seller],
    );
    const root = path.resolve(process.cwd(), "../../../..");
    for (const file of [
      "0142_proton_ledger_core.sql",
      "0143_proton_ledger.sql",
    ]) {
      const client = await pool.connect();
      try {
        await client.query("BEGIN");
        await client.query(
          await readFile(path.join(root, "supabase/migrations", file), "utf8"),
        );
        await client.query("COMMIT");
      } finally {
        client.release();
      }
    }
    await pool.query(
      "select ledger.topup($1,1000000000,'live-proof','live-proof:topup')",
      [buyer],
    );
    const query = args.container.resolve(ContainerRegistrationKeys.QUERY);
    const {
      data: [offer],
    } = await query.graph({
      entity: "offer",
      fields: ["id", "variant_id", "seller.id"],
      filters: { sku: "OFFER-ATUM-STAGING-PONG" },
    });
    const offerSellerId = offer?.seller?.id;
    if (!offerSellerId) throw new Error("seeded Store proof offer has no seller");
    const {
      data: [region],
    } = await query.graph({
      entity: "region",
      fields: ["id"],
      filters: { name: "Việt Nam (Protons)" },
    });
    const {
      data: [channel],
    } = await query.graph({
      entity: "sales_channel",
      fields: ["id"],
      filters: { name: "Atum" },
    });
    process.env.ATUM_STORE_REGION_ID = region.id;
    process.env.ATUM_STORE_SALES_CHANNEL_ID = channel.id;
    const id = randomUUID(),
      key = randomUUID();
    await pool.query(
      "insert into atum_store.catalog_item(item_id,kind,title,summary,description,try_prompt,glyph,accent) values ('pet/proof','pet','{\"vi\":\"Proof\"}','{\"vi\":\"Proof\"}','{\"vi\":\"Proof\"}','{\"vi\":\"Proof\"}','dot','blue')",
    );
    await pool.query(
      "insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'pet/proof',$2,$3,$4,$5,250000000,'account','one_time','cloud')",
      [id, offer.id, offer.variant_id, offerSellerId, seller],
    );
    const service = (
      args.container.resolve(ATUM_STORE_MODULE) as AtumStoreService
    ).forRequest(args.container);
    const result = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: id, offerVersion: 1, idempotencyKey: key },
    );
    if (result.outcome !== "purchased" || result.purchase.state !== "completed")
      throw new Error("live purchase incomplete");
    const replay = await service.purchase(
      { principal: buyer, assistantId: null },
      { offerId: id, offerVersion: 1, idempotencyKey: key },
    );
    if (
      replay.outcome !== "purchased" ||
      replay.purchase.id !== result.purchase.id
    )
      throw new Error("live replay diverged");
    console.log("ATUM_STORE_LIVE_MEDUSA_PROOF_OK");
  } finally {
    await pool.end();
  }
}
