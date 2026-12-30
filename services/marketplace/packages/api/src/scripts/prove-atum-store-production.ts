import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import os from "node:os";
import path from "node:path";
import { Pool } from "pg";
import type { ExecArgs } from "@medusajs/framework/types";
import { ContainerRegistrationKeys, Modules } from "@medusajs/framework/utils";
import { createCustomerAccountWorkflow } from "@medusajs/medusa/core-flows";
import provision from "./provision-atum-store-production";
import migrate from "./migrate-atum-store";
import { PRODUCTION_COMPANY, type ProvisioningReceipt } from "./atum-production-provisioning";
import { ATUM_STORE_MODULE, AtumStoreService } from "../modules/atum-store/service";

/** Exercises compiled production operations only against a throwaway database. */
export default async function prove(args: ExecArgs) {
  const dsn = process.env.DATABASE_URL ?? "";
  const url = new URL(dsn);
  if (url.hostname !== "127.0.0.1" || url.port !== "55465" || process.env.NODE_ENV !== "test")
    throw new Error("disposable loopback proof database required");
  const root = process.env.ATUM_PROOF_REPOSITORY_ROOT;
  if (!root) throw new Error("proof repository root required");
  const buyer = "16200000-0000-4000-8000-000000000011";
  const seller = "16200000-0000-4000-8000-000000000012";
  const email = "production-proof@atum.invalid";
  const password = "disposable-production-proof-password";
  const directory = await mkdtemp(path.join(os.tmpdir(), "atum-production-proof-"));
  const inputPath = path.join(directory, "input.json");
  const receiptPath = path.join(directory, "receipt.json");
  const pool = new Pool({ connectionString: dsn });
  process.env.ATUM_STORE_PROVISIONING_INPUT = inputPath;
  process.env.ATUM_STORE_PROVISIONING_RECEIPT = receiptPath;
  process.env.ATUM_STORE_SELLER_PASSWORD = password;
  process.env.ATUM_LEDGER_DSN = dsn + "?sslmode=disable";
  try {
    await writeFile(inputPath, JSON.stringify({
      schemaVersion: 1,
      operatorAuthorization: {
        confirmedBy: "Disposable CI operator", confirmedAt: new Date().toISOString(),
        evidence: "Synthetic fixture confined to a disposable loopback database.",
      },
      seller: { companyName: PRODUCTION_COMPANY, principal: seller, email, firstName: "Anka", lastName: "Proof" },
      region: { name: "Production proof (Protons)", salesChannelName: "Production proof Store" },
      fulfillment: {
        locationName: "Production proof digital", fulfillmentSetName: "Production proof fulfillment",
        serviceZoneName: "Production proof Vietnam", shippingOptionName: "Production proof delivery",
      },
      items: [
        ["pet/gigi", 90000], ["pet/cookie", 90000], ["pet/mochi", 90000],
        ["pet/bailey", 90000], ["pet/hatch-first", 65000], ["pet/hatch", 180000],
      ].map(([itemId, priceProtons]) => ({
        itemId, priceProtons, titleVi: `Sản phẩm ${itemId}`, descriptionVi: `Mô tả ${itemId}.`,
        handle: `proof-${String(itemId).replace("/", "-")}`, sku: `PROOF-${String(itemId).replace("/", "-").toUpperCase()}`,
      })),
    }), { mode: 0o600 });
    const auth = args.container.resolve(Modules.AUTH);
    // Reproduce registration surviving a compensated seller-account workflow.
    const orphan = await auth.register("emailpass", { body: { email, password } });
    if (!orphan.success || !orphan.authIdentity?.id) throw new Error("orphan registration fixture failed");
    await provision(args);
    const first = JSON.parse(await readFile(receiptPath, "utf8")) as ProvisioningReceipt;
    const stableIds = ({ createdAt: _createdAt, ...ids }: ProvisioningReceipt) => JSON.stringify(ids);
    await provision(args);
    const second = JSON.parse(await readFile(receiptPath, "utf8")) as ProvisioningReceipt;
    if (stableIds(first) !== stableIds(second)) throw new Error("production provision rerun changed IDs");
    const identity = await auth.retrieveAuthIdentity(orphan.authIdentity.id);
    if (identity.app_metadata?.member_id !== first.memberId)
      throw new Error("orphan identity was not recovered into its seller membership");
    const link = args.container.resolve(ContainerRegistrationKeys.LINK);
    await link.dismiss({
      [Modules.STOCK_LOCATION]: { stock_location_id: first.stockLocationId },
      [Modules.FULFILLMENT]: { fulfillment_provider_id: "manual_manual" },
    });
    await provision(args);
    const repaired = JSON.parse(await readFile(receiptPath, "utf8")) as ProvisioningReceipt;
    if (stableIds(first) !== stableIds(repaired)) throw new Error("partial-setup recovery changed IDs");
    const query = args.container.resolve(ContainerRegistrationKeys.QUERY);
    const { data: locations } = await query.graph({
      entity: "stock_location", fields: ["fulfillment_providers.id"], filters: { id: first.stockLocationId },
    });
    if (!locations[0]?.fulfillment_providers?.some((entry) => entry?.id === "manual_manual"))
      throw new Error("missing provider link was not repaired");
    const { data: stores } = await query.graph({
      entity: "store", fields: ["default_sales_channel_id", "supported_currencies.currency_code", "supported_currencies.is_default"],
    });
    if (stores[0]?.default_sales_channel_id !== first.salesChannelId ||
      !stores[0]?.supported_currencies?.some((entry) => entry?.currency_code === "vnd" && entry.is_default))
      throw new Error("production Store currency/channel configuration missing");

    await migrate(args);
    await pool.query("create schema atum; create role service_role nologin; create role authenticated nologin; create table atum.principals(id uuid primary key,kind text,state text)");
    await pool.query("insert into atum.principals values ($1,'human','active'),($2,'human','active')", [buyer, seller]);
    for (const file of ["0142_proton_ledger_core.sql", "0143_proton_ledger.sql"]) {
      const client = await pool.connect();
      try {
        await client.query("BEGIN");
        await client.query(await readFile(path.join(root, "supabase/migrations", file), "utf8"));
        await client.query("COMMIT");
      } finally { client.release(); }
    }
    await pool.query("select ledger.topup($1,100000000000,'production-proof','production-proof:topup')", [buyer]);
    process.env.ATUM_STORE_REGION_ID = first.regionId;
    process.env.ATUM_STORE_SALES_CHANNEL_ID = first.salesChannelId;
    const item = first.items.find((entry) => entry.itemId === "pet/gigi");
    if (!item) throw new Error("production Gigi offer missing");
    const id = randomUUID();
    const key = randomUUID();
    await pool.query("insert into atum_store.catalog_item(item_id,kind,title,summary,description,try_prompt,glyph,accent) values ('pet/gigi','pet','{\"vi\":\"Gigi\"}','{\"vi\":\"Gigi\"}','{\"vi\":\"Gigi\"}','{\"vi\":\"Gigi\"}','dot','blue')");
    await pool.query("insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery) values ($1,1,'pet/gigi',$2,$3,$4,$5,90000000000,'account','one_time','cloud')", [id, item.offerId, item.variantId, first.sellerId, seller]);
    const service = (args.container.resolve(ATUM_STORE_MODULE) as AtumStoreService).forRequest(args.container);
    const result = await service.purchase({ principal: buyer, assistantId: null }, { offerId: id, offerVersion: 1, idempotencyKey: key });
    if (result.outcome !== "purchased" || result.purchase.state !== "completed") throw new Error("production provisioned purchase incomplete");
    const replay = await service.purchase({ principal: buyer, assistantId: null }, { offerId: id, offerVersion: 1, idempotencyKey: key });
    if (replay.outcome !== "purchased" || replay.purchase.id !== result.purchase.id) throw new Error("production purchase replay diverged");
    // Public Mercur registration must not adopt the server-linked customer by
    // guessing its deterministic email. Exercise the actual pinned workflow.
    const linked = await pool.query("select customer_id from atum_store.principal_customer where principal=$1", [buyer]);
    const guessedEmail = `store+${buyer}@atum.invalid`;
    const attacker = await auth.register("emailpass", { body: { email: guessedEmail, password } });
    if (!attacker.authIdentity?.id) throw new Error("registration isolation fixture failed");
    const registeredCustomer = (await createCustomerAccountWorkflow(args.container).run({
      input: { authIdentityId: attacker.authIdentity.id, customerData: { email: guessedEmail } },
    })).result;
    if (registeredCustomer.id === linked.rows[0]?.customer_id || registeredCustomer.metadata?.atum_principal)
      throw new Error("public registration adopted the native Store customer");
    const attackerIdentity = await auth.retrieveAuthIdentity(attacker.authIdentity.id);
    if (attackerIdentity.app_metadata?.customer_id !== registeredCustomer.id)
      throw new Error("registration identity isolation failed");
    console.log("ATUM_STORE_PRODUCTION_PROVISION_AND_PURCHASE_PROOF_OK");
  } finally {
    await pool.end();
    await rm(directory, { recursive: true, force: true });
  }
}
