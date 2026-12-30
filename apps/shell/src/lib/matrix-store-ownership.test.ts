import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixStore } from "./matrix-store.ts";

const principal = "10000000-0000-4000-8000-000000000006";
const firstAssistant = "10000000-0000-4000-8000-000000000005";
const secondAssistant = "20000000-0000-4000-8000-000000000005";
const firstAgent = "10000000-0000-4000-8000-000000000004";
const secondAgent = "20000000-0000-4000-8000-000000000004";
const giftId = "10000000-0000-4000-8000-000000000001";
const skillId = "10000000-0000-4000-8000-000000000002";
const owner = { principal, issuer: "https://mas.test", subject: "synthetic" };
const config = () => ({ origin: "https://market.test", key: "store-golden-test-key-000000000000" });
const cap = { "Atum-Store-Capabilities": "store.ownership.1" };
const request = (headers: HeadersInit = {}) => new Request("https://shell.test/api/matrix/v1/store/catalog", { headers });
const asset = {
  entitlementId: giftId, itemId: "pet/gigi", petId: "gigi",
  sha256: "a".repeat(64), requestId: null,
};

function item(itemId: string, kind = itemId.split("/")[0]) {
  return {
    itemId, kind, title: { vi: itemId }, summary: { vi: "x" }, description: { vi: "x" },
    tryPrompt: { vi: "x" }, needs: [], glyph: "x", accent: "#204060", featured: false,
    sortOrder: 0, offer: null, privateInstructions: "must never reach a client",
  };
}
const storeCatalog = {
  items: ["gigi", "cookie", "mochi", "bailey"].map(slug => item(`pet/${slug}`)).concat([
    item("skill/writer", "skill"), item("agent/research", "agent"),
  ]),
};
function entitlement(overrides: Record<string, unknown> = {}) {
  return {
    id: giftId, itemId: "pet/gigi", kind: "pet", state: "active", assistantId: null,
    delivery: "bundled", grantedAt: "2026-10-07T00:00:00.000Z", subscription: null,
    source: "gift", ...overrides,
  };
}

interface FixtureOptions {
  catalog?: unknown;
  entitlements?: unknown;
  assets?: unknown;
  roster?: unknown;
  petCatalog?: unknown;
  failRpc?: string;
  inventoryStatus?: number;
  assetsStatus?: number;
}
function fixture(options: FixtureOptions = {}) {
  const sent: string[] = [];
  const calls: Array<{ name: string; args: unknown }> = [];
  const transport = (async (url: string) => {
    const path = new URL(url).pathname;
    sent.push(path);
    if (path === "/atum-store/catalog") return Response.json(options.catalog ?? storeCatalog);
    if (path === "/atum-store/entitlements") {
      if (options.inventoryStatus) return new Response("unavailable", { status: options.inventoryStatus });
      return Response.json(options.entitlements ?? { entitlements: [
      entitlement(), entitlement({ id: skillId, itemId: "skill/writer", kind: "skill", assistantId: firstAssistant, source: undefined }),
      ] });
    }
    if (path === "/atum-store/pets/assets") {
      if (options.assetsStatus) return new Response("unavailable", { status: options.assetsStatus });
      return Response.json(options.assets ?? { assets: [asset] });
    }
    throw new Error(`unexpected Store path ${path}`);
  }) as typeof fetch;
  const rpc = async (name: string, args: any) => {
    calls.push({ name, args });
    if (name === options.failRpc) throw new Error("simulated RPC outage");
    if (name === "matrix_agents_projection") return options.roster ?? [
      { id: secondAssistant, principal: secondAgent, status: "active" },
      { id: firstAssistant, principal: firstAgent, status: "active" },
    ];
    if (name === "matrix_pet_catalog") return options.petCatalog ?? {
      owner: principal, agent: firstAgent,
      items: [
        { slug: "gigi", access: "visiting", visitEndsAt: "2026-10-10T00:00:00.000Z" },
        { slug: "cookie", access: "available", visitEndsAt: null },
        { slug: "mochi", access: "visiting", visitEndsAt: "2026-10-11T00:00:00.000Z" },
        { slug: "bailey", access: "owned", visitEndsAt: null },
      ],
    };
    throw new Error(`unexpected rpc ${name}`);
  };
  return { sent, calls, transport, rpc };
}
async function catalog(f: ReturnType<typeof fixture>, headers: HeadersInit = cap) {
  return matrixStore(f.rpc, config, f.transport)(owner, request(headers), { kind: "store", action: "catalog" }) as Promise<any>;
}
const ownership = (value: any, itemId: string) => value.items.find((entry: any) => entry.itemId === itemId).ownership;
async function unavailable(work: Promise<unknown>) {
  await assert.rejects(work, (error: any) => error instanceof MatrixAuthorityError && error.status === 503);
}

test("legacy catalog clients make only one Marketplace catalog request and receive no ownership projection", async () => {
  const f = fixture();
  const value = await catalog(f, {});
  assert.deepEqual(f.sent, ["/atum-store/catalog"]);
  assert.deepEqual(f.calls, []);
  assert.equal(value.items.every((entry: any) => entry.ownership === undefined), true);
  assert.equal(value.items.every((entry: any) => entry.privateInstructions === undefined), true);
});

test("Marketplace deliverability is projected only to ownership-capable catalog clients", async () => {
  const upstream = { items: [{ ...storeCatalog.items[0], deliverable: true }] };
  const legacy = fixture({ catalog: upstream });
  const legacyValue = await catalog(legacy, {});
  assert.equal(legacyValue.items[0].deliverable, undefined);
  assert.deepEqual(legacy.sent, ["/atum-store/catalog"]);

  const ownershipClient = fixture({ catalog: upstream });
  const ownershipValue = await catalog(ownershipClient);
  assert.equal(ownershipValue.items[0].deliverable, true);
});

test("ownership clients receive normalized grants, deterministic visit proofs, and no private catalog metadata", async () => {
  const f = fixture();
  const value = await catalog(f);
  assert.deepEqual(f.sent.sort(), ["/atum-store/catalog", "/atum-store/entitlements", "/atum-store/pets/assets"].sort());
  assert.deepEqual(f.calls, [
    { name: "matrix_agents_projection", args: { p_owner: principal } },
    { name: "matrix_pet_catalog", args: { p_owner: principal, p_assistant: firstAssistant, p_assets: [asset] } },
  ]);
  assert.deepEqual(ownership(value, "pet/gigi"), { state: "owned", source: "gift", assistantIds: [], until: null });
  assert.deepEqual(ownership(value, "pet/mochi"), { state: "visiting", source: "visit", assistantIds: [], until: "2026-10-11T00:00:00.000Z" });
  assert.deepEqual(ownership(value, "pet/bailey"), { state: "available", source: null, assistantIds: [], until: null });
  assert.deepEqual(ownership(value, "skill/writer"), { state: "owned", source: "purchase", assistantIds: [firstAssistant], until: null });
  assert.equal(value.items.every((entry: any) => entry.privateInstructions === undefined), true);
});

test("inventory is authoritative for ownership-capable catalog clients: malformed grants and unknown source fail closed", async () => {
  for (const entitlements of [
    { entitlements: null },
    { entitlements: [entitlement({ source: "unrecognized" })] },
  ]) await unavailable(catalog(fixture({ entitlements })));
  await unavailable(catalog(fixture({ inventoryStatus: 503 })));
});

test("pet visit failures are fail-open only after known entitlement inventory; they never fabricate owned access", async () => {
  for (const options of [
    { assets: { assets: [{}] } },
    { assetsStatus: 503 },
    { roster: [null] },
    { petCatalog: { owner: principal, agent: secondAgent, items: [] } },
    { petCatalog: { owner: principal, agent: firstAgent, items: [null] } },
    { petCatalog: {
      owner: principal, agent: firstAgent,
      items: ["gigi", "cookie", "mochi", "bailey"].map(slug => ({
        slug, access: slug === "mochi" ? "visiting" : "available",
        visitEndsAt: slug === "mochi" ? "not-a-timestamp" : null,
      })),
    } },
    { failRpc: "matrix_pet_catalog" },
  ]) {
    const value = await catalog(fixture(options));
    assert.deepEqual(ownership(value, "pet/gigi"), { state: "owned", source: "gift", assistantIds: [], until: null });
    assert.deepEqual(ownership(value, "pet/mochi"), { state: "available", source: null, assistantIds: [], until: null });
    assert.deepEqual(ownership(value, "pet/bailey"), { state: "available", source: null, assistantIds: [], until: null });
  }
});

test("SQL owned access alone is never durable ownership", async () => {
  const f = fixture({ entitlements: { entitlements: [] }, petCatalog: {
    owner: principal, agent: firstAgent,
    items: ["gigi", "cookie", "mochi", "bailey"].map(slug => ({ slug, access: slug === "gigi" ? "owned" : "available", visitEndsAt: null })),
  } });
  const value = await catalog(f);
  assert.deepEqual(ownership(value, "pet/gigi"), { state: "available", source: null, assistantIds: [], until: null });
});

test("no active assistant skips the catalog visit read while retaining entitlement-derived ownership", async () => {
  const f = fixture({ roster: [] });
  const value = await catalog(f);
  assert.deepEqual(ownership(value, "pet/gigi"), { state: "owned", source: "gift", assistantIds: [], until: null });
  assert.deepEqual(ownership(value, "pet/mochi"), { state: "available", source: null, assistantIds: [], until: null });
  assert.equal(f.calls.some(call => call.name === "matrix_pet_catalog"), false);
});
