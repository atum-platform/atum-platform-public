import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { GET } from "../../../api/atum-store/catalog/route";
import { AtumStoreRepository } from "../repository";
import { ATUM_STORE_MODULE, AtumStoreService, deliverableOffer } from "../service";
import { signStoreAssertion } from "../service-assertion";

const principal = "42000000-0000-4000-8000-000000000010";
const key = "catalog-test-key-at-least-32-bytes";
const revision = "a".repeat(64);
const row = {
  item_id: "agent/researcher",
  kind: "agent",
  audiences: ["company"],
  offer_id: "42000000-0000-4000-8000-000000000011",
  version: 2,
  price_micro_protons: "250",
  renewal_price_micro_protons: "300",
  billing_interval: "month",
  scope: "agent",
  delivery: "cloud",
  protected_revision: revision,
};

async function catalog({
  caps = ["store.ownership.1"],
  activeOffer = true,
  installed = true,
  cloud = true,
  revisionLive = true,
  gatewayReady = true,
}: {
  caps?: string[];
  activeOffer?: boolean;
  installed?: boolean;
  cloud?: boolean;
  revisionLive?: boolean;
  gatewayReady?: boolean;
} = {}) {
  const repo = new AtumStoreRepository("postgresql://localhost/catalog_unit_test");
  const query = jest.fn(async (sql: string, args: unknown[]) => {
    expect(sql).toContain("from atum_store.catalog_item");
    expect(sql).toContain("from atum_store.protected_revision");
    expect(sql).toContain("protected_revision_live");
    expect(args).toEqual([principal]);
    return { rows: [{
      ...row,
      offer_id: activeOffer ? row.offer_id : null,
      delivery: cloud ? "cloud" : "bundled",
      protected_revision: sql.includes("o.protected_revision") ? revision : null,
      protected_revision_live: activeOffer ? revisionLive : false,
    }] };
  });
  jest.spyOn(repo.pool, "query").mockImplementation(query as unknown as typeof repo.pool.query);
  const protectedRevisionLiveSpy = jest.spyOn(repo, "protectedRevisionLive");
  const ready = jest.fn(async () => gatewayReady);
  const service = new AtumStoreService({}, {
    repo,
    gatewayReadiness: { ready },
    ...(installed ? {} : { offerable: deliverableOffer(repo, { skill: true, agent: false }, { ready }) }),
  });
  const binding = { method: "GET", path: "/atum-store/catalog", body: "" };
  const req = {
    ...binding,
    headers: {
      "x-atum-store-assertion": signStoreAssertion({
        ...binding, principal, assistantId: null, ...(caps.length ? { caps } : {}),
      }, key),
    },
    scope: { resolve: (module: string) => {
      expect(module).toBe(ATUM_STORE_MODULE);
      return service;
    } },
  } as unknown as MedusaRequest;
  const json = jest.fn();
  const status = jest.fn(() => ({ json }));
  const previousKey = process.env.ATUM_STORE_SERVICE_KEY;
  process.env.ATUM_STORE_SERVICE_KEY = key;
  try {
    await GET(req, { json, status } as unknown as MedusaResponse);
    expect(status).not.toHaveBeenCalled();
    expect(json).toHaveBeenCalledTimes(1);
    return { result: json.mock.calls[0][0], query, protectedRevisionLiveSpy, ready };
  } finally {
    if (previousKey === undefined) delete process.env.ATUM_STORE_SERVICE_KEY;
    else process.env.ATUM_STORE_SERVICE_KEY = previousKey;
    await repo.close();
  }
}

describe("catalog delivery readiness", () => {
  it("returns true for a deliverable active offer in a single SQL query and keeps its protected revision private", async () => {
    const { result, query, protectedRevisionLiveSpy, ready } = await catalog();
    expect(result.items[0]).toMatchObject({
      itemId: row.item_id,
      deliverable: true,
      offer: { id: row.offer_id, version: 3, priceMicroProtons: 250 },
    });
    expect(JSON.stringify(result)).not.toContain(revision);
    expect(JSON.stringify(result)).not.toContain("protected_revision");
    expect(query).toHaveBeenCalledTimes(1);
    expect(protectedRevisionLiveSpy).not.toHaveBeenCalled();
    expect(ready).toHaveBeenCalledTimes(1);
  });

  it("evaluates multiple catalog items (pets + live/unlive cloud items) in 1 SQL query with zero N+1 protectedRevisionLive calls", async () => {
    const repo = new AtumStoreRepository("postgresql://localhost/catalog_n_plus_1_test");
    const query = jest.fn(async (sql: string) => {
      expect(sql).toContain("from atum_store.catalog_item");
      expect(sql).toContain("protected_revision_live");
      return {
        rows: [
          { ...row, item_id: "pet/gigi", kind: "pet", delivery: "bundled", protected_revision: null, protected_revision_live: false },
          { ...row, item_id: "skill/live", kind: "skill", protected_revision: revision, protected_revision_live: true },
          { ...row, item_id: "agent/retired", kind: "agent", protected_revision: revision, protected_revision_live: false },
          { ...row, item_id: "agent/no-offer", kind: "agent", offer_id: null, protected_revision: null, protected_revision_live: false },
        ],
      };
    });
    jest.spyOn(repo.pool, "query").mockImplementation(query as unknown as typeof repo.pool.query);
    const liveSpy = jest.spyOn(repo, "protectedRevisionLive");
    const ready = jest.fn(async () => true);
    try {
      const items = await repo.listItems(principal, deliverableOffer(repo, undefined, { ready }));
      expect(items.map((item) => ({ itemId: item.itemId, deliverable: item.deliverable }))).toEqual([
        { itemId: "pet/gigi", deliverable: true },
        { itemId: "skill/live", deliverable: true },
        { itemId: "agent/retired", deliverable: false },
        { itemId: "agent/no-offer", deliverable: false },
      ]);
      expect(query).toHaveBeenCalledTimes(1);
      expect(liveSpy).not.toHaveBeenCalled();
      expect(ready).toHaveBeenCalledTimes(1);
      expect(JSON.stringify(items, (_k, v) => typeof v === "bigint" ? v.toString() : v)).not.toContain("protected_revision");
    } finally {
      await repo.close();
    }
  });

  it("rejects a disconnect between locked queries and discards the checked-out client", async () => {
    const repo = new AtumStoreRepository("postgresql://localhost/disconnect_test");
    const { EventEmitter } = await import("node:events");
    const client = Object.assign(new EventEmitter(), { query: jest.fn(), release: jest.fn() });
    jest.spyOn(repo.pool, "connect").mockImplementation(async () => client as any);
    const lost = new Error("connection lost");
    try {
      await expect(repo.withPurchaseLock(principal, row.item_id, null, async () => {
        await repo.withEntitlementLock("nested", async () => {
          client.emit("error", lost);
        });
      })).rejects.toBe(lost);
      expect(repo.pool.connect).toHaveBeenCalledTimes(1);
      expect(client.release).toHaveBeenCalledWith(true);
      expect(client.listenerCount("error")).toBe(0);
    } finally {
      await repo.close();
    }
  });

  it("hardens the repository pg.Pool against idle disconnect crashes and bounds timeouts", async () => {
    const repo = new AtumStoreRepository("postgresql://localhost/pool_hardening_test");
    const errorSpy = jest.spyOn(console, "error").mockImplementation(() => undefined);
    try {
      expect(repo.pool.options).toMatchObject({
        max: 16,
        keepAlive: true,
        connectionTimeoutMillis: 5_000,
        idleTimeoutMillis: 30_000,
        statement_timeout: 10_000,
      });
      expect(repo.pool.listenerCount("error")).toBeGreaterThanOrEqual(1);
      expect(() => repo.pool.emit("error", Object.assign(new Error("postgres://private:secret@db"), { code: "57P01" }))).not.toThrow();
      expect(errorSpy).toHaveBeenCalledWith("atum_store_pool_error", "57P01");
    } finally {
      errorSpy.mockRestore();
      await repo.close();
    }
  });

  it("holds the database payer lock across checkout and reuses its session for nested work", async () => {
    const repo = new AtumStoreRepository("postgresql://localhost/purchase_lock_pool_test");
    const { EventEmitter } = await import("node:events");
    const client = Object.assign(new EventEmitter(), { query: jest.fn(), release: jest.fn() });
    jest.spyOn(repo.pool, "connect").mockImplementation(async () => client as any);
    const payer = [`atum-store-payer:${principal}`];
    try {
      await repo.withPurchaseLock(principal, "pet/gigi", null, async () => {
        expect(client.query).toHaveBeenCalledWith("select pg_advisory_lock(hashtextextended($1, 0))", payer);
        await repo.withEntitlementLock("nested", async () => {});
        expect(client.query).not.toHaveBeenCalledWith("select pg_advisory_unlock(hashtextextended($1, 0))", payer);
        expect(client.release).not.toHaveBeenCalled();
      });
      expect(client.query).toHaveBeenLastCalledWith("select pg_advisory_unlock(hashtextextended($1, 0))", payer);
      expect(repo.pool.connect).toHaveBeenCalledTimes(1);
      expect(client.release).toHaveBeenCalledWith(false);
    } finally {
      await repo.close();
    }
  });

  it.each([
    ["the installer is unavailable", { installed: false }],
    ["the offer is not cloud-delivered", { cloud: false }],
    ["the revision is not live", { revisionLive: false }],
    ["the gateway is not ready", { gatewayReady: false }],
    ["the item has no active offer", { activeOffer: false }],
  ] as const)("returns false when %s", async (_condition, options) => {
    const { result } = await catalog(options);
    expect(result.items[0].deliverable).toBe(false);
  });

  it("omits readiness and skips its checks without the signed ownership capability", async () => {
    for (const caps of [[], ["agents.schedules.1"]]) {
      const { result, query, ready } = await catalog({ caps });
      expect(result.items[0]).not.toHaveProperty("deliverable");
      expect(JSON.stringify(result)).not.toContain(revision);
      expect(query).toHaveBeenCalledTimes(1);
      expect(ready).not.toHaveBeenCalled();
    }
  });
});
