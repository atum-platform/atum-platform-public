/**
 * Disposable PostgreSQL proof for the free official Hermes Hub shelf path.
 * Run through services/marketplace/scripts/prove-atum-store-hub-publisher.sh.
 *
 * The Publisher and Store repository use a real pg pool. The only stub is the
 * unused Mercur/Medusa container boundary: a free Hub listing must never call it.
 */
import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parse } from "yaml";
import { Pool } from "pg";
import publishAtumStoreShelf from "../publish-atum-store-shelf";
import { STORE_MIGRATIONS } from "../migrate-atum-store";
import { AtumStoreRepository } from "../../modules/atum-store/repository";
import { AtumStoreService } from "../../modules/atum-store/service";

const root = process.cwd();
const buyer = "6ea7a6e0-0000-4000-8000-000000000001";
const staleOfferId = "6ea7a6e0-0000-4000-8000-000000000002";
const seller = "6ea7a6e0-0000-4000-8000-000000000003";

type HubManifestEntry = {
  itemId: string;
  kind: "skill";
  title: Record<string, string>;
  summary: Record<string, string>;
  description: Record<string, string>;
  tryPrompt: Record<string, string>;
  needs: string[];
  glyph: string;
  accent: string;
  featured: boolean;
  sortOrder: number;
  requires: string[];
  install: { source: "hermes_hub"; id: string };
  offer: null;
};

async function yamlManifest(): Promise<HubManifestEntry[]> {
  const hubListings = (await readdir(join(root, "catalog", "store")))
    .filter((name) => name.startsWith("hub-") && name.endsWith(".yaml"))
    .sort();
  assert.ok(hubListings.length > 0, "the free Hub catalog must not be empty");
  const entries = await Promise.all(
    hubListings.map(async (name) => {
      const source = parse(
        await readFile(join(root, "catalog", "store", name), "utf8"),
      ) as Record<string, unknown>;
      // Keep offer:null instead of omitting it: it is the public free-item tuple.
      return {
        itemId: source.item_id,
        kind: source.kind,
        title: source.title,
        summary: source.summary,
        description: source.description,
        tryPrompt: source.try_prompt,
        needs: source.needs,
        glyph: source.glyph,
        accent: source.accent,
        featured: source.featured,
        sortOrder: source.sort_order,
        requires: source.requires,
        install: source.install,
        offer: source.offer,
      } as HubManifestEntry;
    }),
  );
  for (const entry of entries) {
    assert.equal(entry.offer, null);
    assert.deepEqual(entry.requires, ["skills.hub.1"]);
    assert.equal(entry.itemId, `skill/${entry.install.id}`);
  }
  return entries;
}

async function applyMigrations(pool: Pool) {
  await pool.query("create extension if not exists pgcrypto");
  for (const name of STORE_MIGRATIONS)
    await pool.query(
      await readFile(
        join(root, "services/marketplace/packages/api/src/modules/atum-store/migrations", name),
        "utf8",
      ),
    );
}

async function grants(pool: Pool) {
  const table = (await pool.query("select to_regclass('atum_store.grant') table")).rows[0]
    .table as string | null;
  return table ? Number((await pool.query(`select count(*)::int count from ${table}`)).rows[0].count) : 0;
}

async function assertInvalidInstallShapes(pool: Pool) {
  for (const install of [
    { source: null, id: "official/proof/null-source" },
    { source: "hermes_hub", id: null },
  ])
    await assert.rejects(
      pool.query(
        `insert into atum_store.catalog_item
          (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent,requires,install)
         values ($1,'skill','{"vi":"invalid"}','{"vi":"invalid"}','{"vi":"invalid"}','{"vi":"invalid"}','[]','x','#123456','["skills.hub.1"]',$2)`,
        [
          install.id
            ? `skill/${install.id}`
            : "skill/official/proof/null-id",
          JSON.stringify(install),
        ],
      ),
      /catalog_item_install_check/,
    );
}

async function main() {
  const dsn = process.env.ATUM_STORE_HUB_TEST_DSN;
  if (!dsn) throw new Error("ATUM_STORE_HUB_TEST_DSN is required");
  const pool = new Pool({ connectionString: dsn });
  const manifestDirectory = await mkdtemp(join(tmpdir(), "atum-store-hub-manifest-"));
  const manifest = join(manifestDirectory, "hub.json");
  const oldEnvironment = {
    manifest: process.env.ATUM_STORE_SHELF_MANIFEST,
    database: process.env.DATABASE_URL,
    key: process.env.ATUM_STORE_OPERATOR_KEY,
    gateway: process.env.ATUM_STORE_GATEWAY_DELIVERY,
  };
  let repository: AtumStoreRepository | undefined;
  try {
    const entries = await yamlManifest();
    await writeFile(manifest, JSON.stringify(entries));
    await applyMigrations(pool);
    await assertInvalidInstallShapes(pool);

    for (const requires of [[], ["agents.schedules.1"], ["skills.hub.1", "agents.schedules.1"]]) {
      await assert.rejects(pool.query(
        `insert into atum_store.catalog_item
          (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent,requires,install)
         values ('skill/official/proof/capability','skill','{"vi":"invalid"}','{"vi":"invalid"}','{"vi":"invalid"}','{"vi":"invalid"}','[]','x','#123456',$1,'{"source":"hermes_hub","id":"official/proof/capability"}')`,
        [JSON.stringify(requires)],
      ));
    }

    // This is the only pre-existing offer. Publication must make it inactive,
    // then leave no active paid offer for any Hub item.
    await pool.query(
      `insert into atum_store.catalog_item
        (item_id,kind,title,summary,description,try_prompt,needs,glyph,accent)
       values ($1,'skill','{"vi":"stale"}','{"vi":"stale"}','{"vi":"stale"}','{"vi":"stale"}','[]','x','#123456')`,
      [entries[0]!.itemId],
    );
    await pool.query(
      `insert into atum_store.offer_version
        (offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,scope,billing_interval,delivery)
       values ($1,1,$2,'stale_offer','stale_variant','stale_seller',$3,1,'account','one_time','cloud')`,
      [staleOfferId, entries[0]!.itemId, seller],
    );

    process.env.ATUM_STORE_SHELF_MANIFEST = manifest;
    process.env.DATABASE_URL = dsn;
    process.env.ATUM_STORE_OPERATOR_KEY = "hub-publisher-proof-key-000000000000";
    delete process.env.ATUM_STORE_GATEWAY_DELIVERY;

    let medusaCalls = 0;
    const forbiddenMedusaCall = async () => {
      medusaCalls++;
      throw new Error("a free Hub listing reached Mercur/Medusa");
    };
    const container = {
      // The default publisher resolves these ports before its loop. Their methods
      // must remain unused for a no-offer Hub manifest.
      resolve: () => ({ graph: forbiddenMedusaCall, listSellers: forbiddenMedusaCall }),
    };
    await publishAtumStoreShelf({ container } as any);
    await publishAtumStoreShelf({ container } as any);
    assert.equal(medusaCalls, 0);

    const catalog = await pool.query(
      "select item_id,title,requires,install from atum_store.catalog_item order by sort_order,item_id",
    );
    assert.equal(catalog.rows.length, entries.length);
    for (const entry of entries) {
      const row = catalog.rows.find((candidate) => candidate.item_id === entry.itemId);
      assert.ok(row, `missing ${entry.itemId}`);
      assert.deepEqual(row.title, entry.title);
      assert.deepEqual(row.requires, entry.requires);
      assert.deepEqual(row.install, entry.install);
    }
    const offers = await pool.query(
      "select item_id,active from atum_store.offer_version order by item_id,version",
    );
    assert.deepEqual(offers.rows, [{ item_id: entries[0]!.itemId, active: false }]);
    assert.equal(Number((await pool.query("select count(*)::int count from atum_store.purchase")).rows[0].count), 0);
    assert.equal(Number((await pool.query("select count(*)::int count from atum_store.entitlement")).rows[0].count), 0);
    assert.equal(await grants(pool), 0);

    repository = new AtumStoreRepository(dsn);
    const stored = await repository.listItems(buyer);
    assert.equal(stored.length, entries.length);
    for (const entry of entries) {
      const item = stored.find((candidate) => candidate.itemId === entry.itemId);
      assert.ok(item, `repository omitted ${entry.itemId}`);
      assert.deepEqual(item.requires, entry.requires);
      assert.deepEqual(item.install, entry.install);
      assert.equal(item.offer, null);
      assert.deepEqual(item.title, entry.title);
    }

    // Keep the Shell's ESM source outside the Marketplace TypeScript project. Bun
    // resolves this real runtime import while the package compiler remains scoped
    // to its own rootDir.
    const { matrixStore } = await import(
      join(root, "apps/shell/src/lib/matrix-store.ts"),
    );
    const handler = matrixStore(
      async () => [],
      () => ({ origin: "https://market.invalid", key: "hub-shell-proof-key-000000000000000" }),
      async () => Response.json({ items: stored }),
    );
    const owner = { principal: buyer, issuer: "https://mas.invalid", subject: "proof" };
    const hidden = await handler(
      owner,
      new Request("https://shell.invalid/api/matrix/v1/store/catalog"),
      { kind: "store", action: "catalog" },
    );
    assert.deepEqual(hidden, { items: [] });
    const visible = await handler(
      owner,
      new Request("https://shell.invalid/api/matrix/v1/store/catalog", {
        headers: { "Atum-Store-Capabilities": "skills.hub.1" },
      }),
      { kind: "store", action: "catalog" },
    ) as { items: Array<Record<string, unknown>> };
    assert.equal(visible.items.length, entries.length);
    for (const entry of entries) {
      const item = visible.items.find((candidate) => candidate.itemId === entry.itemId);
      assert.ok(item, `Shell omitted ${entry.itemId}`);
      assert.deepEqual(item.install, entry.install);
      assert.equal(item.offer, null);
      assert.equal("requires" in item, false);
      assert.deepEqual(item.title, entry.title);
    }

    // A stale offer ID is refused through the real Store service. It creates only
    // a durable zero-value refusal: no ledger hold, order, entitlement, or grant.
    let paidBoundaryCalls = 0;
    const forbiddenPaidBoundary = async () => {
      paidBoundaryCalls++;
      throw new Error("a refused free Hub purchase reached a paid boundary");
    };
    const store = new AtumStoreService({} as any, {
      repo: repository,
      ledger: { hold: forbiddenPaidBoundary, settlePurchase: forbiddenPaidBoundary, release: forbiddenPaidBoundary },
      orders: { create: forbiddenPaidBoundary, findByTransaction: forbiddenPaidBoundary },
      delivery: { complete: forbiddenPaidBoundary },
    });
    const refusal = await store.purchase(
      { principal: buyer, assistantId: null, caps: ["skills.hub.1"] },
      { offerId: staleOfferId, offerVersion: 1, idempotencyKey: "6ea7a6e0-0000-4000-8000-000000000004" },
    );
    assert.deepEqual(refusal, { outcome: "refused", code: "offer_unavailable" });
    assert.equal(paidBoundaryCalls, 0);
    const refusalRecord = await pool.query(
      "select refusal_code,amount_micro_protons,ledger_hold_id,medusa_order_id from atum_store.purchase where principal=$1",
      [buyer],
    );
    assert.deepEqual(refusalRecord.rows, [{
      refusal_code: "offer_unavailable",
      amount_micro_protons: "0",
      ledger_hold_id: null,
      medusa_order_id: null,
    }]);
    assert.equal(Number((await pool.query("select count(*)::int count from atum_store.entitlement")).rows[0].count), 0);
    assert.equal(await grants(pool), 0);
    console.log("free Hub publisher PostgreSQL proof passed");
  } finally {
    await repository?.pool.end();
    await pool.end();
    await rm(manifestDirectory, { recursive: true, force: true });
    for (const [name, value] of Object.entries(oldEnvironment)) {
      const key = name === "manifest" ? "ATUM_STORE_SHELF_MANIFEST" : name === "database" ? "DATABASE_URL" : name === "key" ? "ATUM_STORE_OPERATOR_KEY" : "ATUM_STORE_GATEWAY_DELIVERY";
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
