import fs from "node:fs/promises";
import { Pool } from "pg";
import { MercurModules } from "@mercurjs/types";
import { ContainerRegistrationKeys } from "@medusajs/framework/utils";
import type { ExecArgs } from "@medusajs/framework/types";
import { catalogItemParameters } from "./atum-store-shelf-entry";
import {
  ASSISTANT_INSTALL_DELIVERY,
  deliveryRefusal,
} from "../modules/atum-store/delivery-readiness";

type Entry = {
  itemId: string;
  kind: "skill" | "agent" | "pet";
  title: Record<string, string>;
  summary: Record<string, string>;
  description: Record<string, string>;
  tryPrompt: Record<string, string>;
  needs: string[];
  glyph: string;
  accent: string;
  featured?: boolean;
  sortOrder?: number;
  requires?: string[];
  audiences?: ("personal" | "company")[];
  install?: { source: "hermes_hub"; id: string };
  review?: {
    model?: string;
    capabilities: string[];
    reviewedBy: string;
    reviewedAt: string;
    evidence: string;
    contextWindowTokens?: number;
  };
  runtime?: {
    delivery: string;
    protectedBodySha256: string;
    protectedBodyBytes: number;
    contentFiles: { path: string; sha256: string; bytes: number }[];
    pet?: {
      type: "house_asset" | "hatch_credit";
      petId?: string;
      sha256?: string;
    };
  };
  /** `null` is the explicit catalog representation of a free Hub install. */
  offer?: {
    id: string;
    version: number;
    medusaOfferId: string;
    sellerId: string;
    sellerPrincipal: string;
    priceMicroProtons: string;
    renewalPriceMicroProtons?: string;
    protectedRevision?: string;
    scope: "account" | "agent";
    billingInterval: "one_time" | "month";
    delivery: "cloud" | "bundled";
  } | null;
};
const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const PET_OFFERS = new Map([
  ["pet/gigi", { price: "90000000000", type: "house_asset", petId: "gigi" }],
  ["pet/cookie", { price: "90000000000", type: "house_asset", petId: "cookie" }],
  ["pet/mochi", { price: "90000000000", type: "house_asset", petId: "mochi" }],
  ["pet/bailey", { price: "90000000000", type: "house_asset", petId: "bailey" }],
  ["pet/hatch-first", { price: "65000000000", type: "hatch_credit" }],
  ["pet/hatch", { price: "180000000000", type: "hatch_credit" }],
]);
const SHA256 = /^[a-f0-9]{64}$/;
const requiredKey = () => {
  const key = process.env.ATUM_STORE_OPERATOR_KEY;
  if (!key || Buffer.byteLength(key) < 32)
    throw new Error(
      "ATUM_STORE_OPERATOR_KEY must be a separate 32-byte operator capability",
    );
};

/** A free Hub listing has a public install request and no purchasable offer. */
export function isFreeHubInstallListing(entry: Pick<Entry, "kind" | "requires" | "install" | "offer">): boolean {
  if (entry.install === undefined) return false;
  if (entry.offer !== undefined && entry.offer !== null)
    throw new Error("Hermes Hub install items must not carry an offer");
  if (entry.kind !== "skill")
    throw new Error("only skills can install from the Hermes Hub");
  if (!entry.requires?.includes("skills.hub.1"))
    throw new Error("Hermes Hub install requires skills.hub.1");
  if (entry.requires.length !== 1)
    throw new Error("Hermes Hub install may require only skills.hub.1");
  return true;
}

/** Publishes only real Mercur offers/sellers. It never invents a catalog fallback. */
export default async function publishAtumStoreShelf({ container }: ExecArgs) {
  requiredKey();
  const manifest = process.env.ATUM_STORE_SHELF_MANIFEST;
  const dsn = process.env.DATABASE_URL;
  if (!manifest || !dsn)
    throw new Error("ATUM_STORE_SHELF_MANIFEST and DATABASE_URL are required");
  const entries = JSON.parse(await fs.readFile(manifest, "utf8")) as Entry[];
  if (!Array.isArray(entries) || !entries.length)
    throw new Error("shelf manifest must contain at least one item");
  // Every listing is checked with the Shell's catalog rules before any write: one row the
  // Shell refuses would make the whole catalog unavailable to every user.
  const listings = new Map(
    entries.map((entry) => [entry, catalogItemParameters(entry)] as const),
  );
  if (new Set(entries.map((entry) => entry.itemId)).size !== entries.length)
    throw new Error("shelf manifest lists an item more than once");
  // A paid skill or agent is published only when it can be delivered: the released desktop
  // delivers that kind (code, per kind: delivery-readiness.ts) and host-operator.sh found the
  // production gateway in Store mode (runtime). Checked
  // for every entry before any write, so a refused manifest publishes nothing.
  const capabilities = {
    assistantInstall: ASSISTANT_INSTALL_DELIVERY,
    gatewayStore: process.env.ATUM_STORE_GATEWAY_DELIVERY === "ready",
  };
  for (const entry of entries) {
    if (isFreeHubInstallListing(entry)) continue;
    const refusal = deliveryRefusal(entry.kind, capabilities);
    if (refusal)
      throw new Error(`${entry.itemId} is not deliverable: ${refusal}`);
  }
  const query = container.resolve(ContainerRegistrationKeys.QUERY);
  const sellers = container.resolve(MercurModules.SELLER) as any;
  const pool = new Pool({ connectionString: dsn });
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    for (const entry of entries) {
      const isHubInstall = isFreeHubInstallListing(entry);
      if (!isHubInstall && !entry.offer) {
        throw new Error("catalog item requires an offer or Hermes Hub install");
      }
      if (isHubInstall) {
        await client.query(
          `insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent,featured,sort_order,requires,install,audiences,active) values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,true) on conflict (item_id) do update set kind=excluded.kind,title=excluded.title,summary=excluded.summary,description=excluded.description,try_prompt=excluded.try_prompt,needs=excluded.needs,glyph=excluded.glyph,accent=excluded.accent,featured=excluded.featured,sort_order=excluded.sort_order,requires=excluded.requires,install=excluded.install,audiences=excluded.audiences,active=true`,
          listings.get(entry)!,
        );
        // A free Hub listing must never retain an old paid offer that would make it purchasable.
        await client.query(
          "update atum_store.offer_version set active=false where item_id=$1 and active",
          [entry.itemId],
        );
        continue;
      }
      // The only non-offer catalog entry continued above, so paid publication has a binding.
      const o = entry.offer!;
      if (
        !UUID.test(o.id) ||
        !UUID.test(o.sellerPrincipal) ||
        !Number.isSafeInteger(o.version) ||
        o.version < 1 ||
        o.version > 1_000_000_000 ||
        !/^\d+$/.test(o.priceMicroProtons)
      )
        throw new Error(`invalid immutable binding for ${entry.itemId}`);
      if (
        BigInt(o.priceMicroProtons) > BigInt(Number.MAX_SAFE_INTEGER) ||
        (o.billingInterval === "month" &&
          (entry.kind !== "agent" ||
            o.scope !== "agent" ||
            !o.renewalPriceMicroProtons ||
            !/^\d+$/.test(o.renewalPriceMicroProtons) ||
            BigInt(o.renewalPriceMicroProtons) >
              BigInt(Number.MAX_SAFE_INTEGER)))
      )
        throw new Error("invalid recurring offer");
      const petOffer = entry.kind === "pet" ? PET_OFFERS.get(entry.itemId) : undefined;
      if (entry.kind === "pet" && !petOffer)
        throw new Error("pet catalog id is not allowlisted");
      if (entry.kind === "pet") {
        const verifiedPetOffer = petOffer!;
        if (
          o.scope !== "account" || o.billingInterval !== "one_time" ||
          o.delivery !== "bundled" || o.priceMicroProtons !== verifiedPetOffer.price ||
          !entry.review || !entry.review.reviewedBy ||
          !entry.review.reviewedAt || !entry.review.evidence ||
          !Array.isArray(entry.review.capabilities) || !entry.review.capabilities.length ||
          (verifiedPetOffer.type === "hatch_credit" && (!entry.review.model ||
            !Number.isSafeInteger(entry.review.contextWindowTokens) || (entry.review.contextWindowTokens ?? 0) < 1)) ||
          !entry.runtime || entry.runtime.pet?.type !== verifiedPetOffer.type
        ) throw new Error("pet offer requires fixed price, review, and runtime metadata");
        if (verifiedPetOffer.type === "house_asset") {
          const pet = entry.runtime.pet!;
          if (
            pet.petId !== verifiedPetOffer.petId || !pet.sha256 || !SHA256.test(pet.sha256) ||
            !entry.runtime.contentFiles.some((file) =>
              file.sha256 === pet.sha256 && file.bytes > 0 && typeof file.path === "string" && file.path.length > 0,
            )
          ) throw new Error("house pet runtime asset verification failed");
        }
      }
      if (o.delivery === "bundled" && entry.kind !== "pet")
        throw new Error(
          "bundled offer requires a verified artifact delivery provider",
        );
      if (["skill", "agent"].includes(entry.kind)) {
        if (
          o.scope !== "agent" ||
          !o.protectedRevision ||
          !/^[a-f0-9]{64}$/.test(o.protectedRevision)
        )
          throw new Error("protected revision and agent target required");
        const revision = await client.query(
          "select octet_length(body) bytes from atum_store.protected_revision where revision=$1 and item_id=$2 and retired_at is null",
          [o.protectedRevision, entry.itemId],
        );
        if (!revision.rows[0])
          throw new Error("reviewed protected revision not found");
      }
      const { data: offers } = await query.graph({
        entity: "offer",
        fields: ["id", "seller.id", "variant_id"],
        filters: { id: o.medusaOfferId },
      });
      const actual = offers[0] as any;
      const seller = (await sellers.listSellers({ id: o.sellerId }))[0];
      if (
        !actual ||
        actual.seller?.id !== o.sellerId ||
        !actual.variant_id ||
        !seller ||
        seller.external_id !== o.sellerPrincipal
      )
        throw new Error(
          `Mercur binding verification failed for ${entry.itemId}`,
        );
      const binding = await client.query(
        `insert into atum_store.seller_binding (seller_id,seller_principal) values ($1,$2) on conflict (seller_id) do update set seller_id=excluded.seller_id where atum_store.seller_binding.seller_principal=excluded.seller_principal returning seller_id`,
        [o.sellerId, o.sellerPrincipal],
      );
      if (!binding.rows.length)
        throw new Error("immutable seller binding collision");
      await client.query(
        // Publishing lists the item: a delisted item (operator.sh delist) is listed again here,
        // after every delivery and revision check above has passed for it.
        `insert into atum_store.catalog_item (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent,featured,sort_order,requires,install,audiences,active) values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,true) on conflict (item_id) do update set kind=excluded.kind,title=excluded.title,summary=excluded.summary,description=excluded.description,try_prompt=excluded.try_prompt,needs=excluded.needs,glyph=excluded.glyph,accent=excluded.accent,featured=excluded.featured,sort_order=excluded.sort_order,requires=excluded.requires,install=excluded.install,audiences=excluded.audiences,active=true`,
        listings.get(entry)!,
      );
      await client.query(
        `insert into atum_store.offer_version (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery,renewal_price_micro_protons,protected_revision,review_metadata,runtime_metadata) values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15) on conflict (offer_id,version) do nothing`,
        [
          o.id,
          o.version,
          entry.itemId,
          o.medusaOfferId,
          actual.variant_id,
          o.sellerId,
          o.sellerPrincipal,
          o.priceMicroProtons,
          o.scope,
          o.billingInterval,
          o.delivery,
          o.renewalPriceMicroProtons ?? null,
          o.protectedRevision ?? null,
          entry.review ?? {},
          entry.runtime ?? {},
        ],
      );
      const snapshot = await client.query(
        "select * from atum_store.offer_version where offer_id=$1 and version=$2",
        [o.id, o.version],
      );
      const actualSnapshot = snapshot.rows[0];
      if (
        actualSnapshot.item_id !== entry.itemId ||
        actualSnapshot.medusa_offer_id !== o.medusaOfferId ||
        actualSnapshot.medusa_variant_id !== actual.variant_id ||
        actualSnapshot.seller_id !== o.sellerId ||
        actualSnapshot.seller_principal !== o.sellerPrincipal ||
        String(actualSnapshot.price_micro_protons) !== o.priceMicroProtons ||
        (actualSnapshot.renewal_price_micro_protons === null
          ? null
          : String(actualSnapshot.renewal_price_micro_protons)) !==
          (o.renewalPriceMicroProtons ?? null) ||
        actualSnapshot.protected_revision !== (o.protectedRevision ?? null) ||
        actualSnapshot.scope !== o.scope ||
        actualSnapshot.billing_interval !== o.billingInterval ||
        actualSnapshot.delivery !== o.delivery
      )
        throw new Error("immutable offer version collision");
      // The published version is the item's one active offer (a delisted one becomes active
      // again; the immutability trigger allows only `active` to change).
      await client.query(
        "update atum_store.offer_version set active=true where offer_id=$1 and version=$2 and not active",
        [o.id, o.version],
      );
      await client.query(
        "update atum_store.offer_version set active=false where item_id=$1 and (offer_id<>$2 or version<>$3)",
        [entry.itemId, o.id, o.version],
      );
    }
    await client.query("COMMIT");
  } catch (error) {
    await client.query("ROLLBACK").catch(() => undefined);
    throw error;
  } finally {
    client.release();
    await pool.end();
  }
}
