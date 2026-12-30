import assert from "node:assert/strict";
import { test } from "node:test";
import {
  DESKTOP_VERSION_HEADER,
  deliversAssistants,
  matrixStore,
  storeAgentHiresEnabled,
} from "./matrix-store.ts";
import { storeResult } from "@atum/store-contract";

// A paid assistant is sold only to desktops that deliver it (0.18.3 and later, which send
// X-Atum-Desktop-Version). Anything else is refused before the Marketplace is asked to sell.

const principal = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  assistant = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
  agentOffer = "cccccccc-cccc-4ccc-8ccc-ccccccccccc1",
  skillOffer = "cccccccc-cccc-4ccc-8ccc-ccccccccccc2",
  petOffer = "cccccccc-cccc-4ccc-8ccc-ccccccccccc3";
const owner = { issuer: "https://mas.test/", subject: "human", principal };
const config = () => ({ origin: "https://market.test", key: "test-only-store-service-key-32-bytes" });

function catalogItem(itemId: string, offerId: string, scope: string) {
  return {
    itemId,
    kind: itemId.split("/")[0],
    title: { vi: "x" },
    summary: { vi: "x" },
    description: { vi: "x" },
    tryPrompt: { vi: "x" },
    needs: [],
    glyph: "x",
    accent: "#204060",
    featured: false,
    sortOrder: 0,
    offer: {
      id: offerId,
      version: 1,
      priceMicroProtons: 90_000_000_000,
      scope,
      billingInterval: "one_time",
      delivery: itemId.startsWith("pet/") ? "bundled" : "cloud",
    },
  };
}
const catalog = {
  items: [
    catalogItem("agent/researcher", agentOffer, "agent"),
    catalogItem("skill/writer", skillOffer, "agent"),
// Account-scoped hatch credits do not use the paid-assistant fence.
    catalogItem("pet/hatch", petOffer, "account"),
  ],
};

const ownedHire = {
  id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
  itemId: "agent/researcher",
  kind: "agent",
  state: "active",
  assistantId: assistant,
  delivery: "cloud",
  grantedAt: "2026-12-01T00:00:00.000Z",
  subscription: { state: "active", renewAt: "2027-01-01T00:00:00.000Z", priceMicroProtons: 90_000_000_000, offerVersion: 1 },
};
/** `hires` undefined uses the production default (process.env). */
function harness(hires?: boolean) {
  const sent: { method: string; path: string }[] = [];
  const transport = (async (url: string, options: RequestInit) => {
    const path = new URL(url).pathname;
    sent.push({ method: options.method!, path });
    if (path === "/atum-store/catalog") return Response.json(catalog);
    if (path === "/atum-store/entitlements") return Response.json({ entitlements: [ownedHire] });
    if (path === "/atum-store/purchases")
      return Response.json({ outcome: "refused", code: "insufficient_protons" });
    throw new Error(`unexpected ${path}`);
  }) as typeof fetch;
  const rpc = async (name: string, args: any) => {
    if (name === "matrix_read_agent_definition") return { assistant: { id: args.p_assistant } };
    throw new Error(`unexpected rpc ${name}`);
  };
  return {
    store: hires === undefined
      ? matrixStore(rpc, config, transport)
      : matrixStore(rpc, config, transport, () => hires),
    sent,
  };
}
function withoutHireFlag<T>(run: () => Promise<T>): Promise<T> {
  const prior = process.env.ATUM_STORE_AGENT_HIRES_ENABLED;
  delete process.env.ATUM_STORE_AGENT_HIRES_ENABLED;
  return run().finally(() => {
    if (prior !== undefined) process.env.ATUM_STORE_AGENT_HIRES_ENABLED = prior;
  });
}
const read = (action: "catalog" | "entitlements", caps?: string) =>
  new Request(`https://api.test/api/matrix/v1/store/${action}`, {
    headers: caps === undefined ? {} : { "Atum-Store-Capabilities": caps },
  });
function purchase(offerId: string, version?: string, assistantId: string | null = assistant) {
  const idempotencyKey = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  return new Request("https://api.test/api/matrix/v1/store/purchases", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Idempotency-Key": idempotencyKey,
      ...(version === undefined ? {} : { [DESKTOP_VERSION_HEADER]: version }),
    },
    body: JSON.stringify({ offerId, offerVersion: 1, idempotencyKey, ...(assistantId ? { assistantId } : {}) }),
  });
}
const posted = (sent: { method: string }[]) => sent.some((r) => r.method === "POST");

test("an assistant purchase without a 0.18.3+ desktop version is refused before any sale or hold", async () => {
  for (const version of [undefined, "0.18.2", "0.18.1", "0.17.9", "", "0.18", "v0.18.3", "0.18.3-beta.1", "0.18.3.1", "01.18.3", "zero"]) {
    const { store, sent } = harness();
    const result = await store(owner, purchase(agentOffer, version), { kind: "store", action: "purchases" });
    assert.deepEqual(result, { outcome: "refused", code: "offer_unavailable" }, String(version));
    // The installed 0.18.x validator (the same one) accepts this refusal.
    assert.deepEqual(storeResult(result), result);
    // Only the read-only catalog lookup was made: no purchase, so no hold, order or charge.
    assert.deepEqual(sent, [{ method: "GET", path: "/atum-store/catalog" }], String(version));
  }
});

test("with hires operator-enabled, an assistant purchase from 0.18.3 or later goes to the Marketplace", async () => {
  for (const version of ["0.18.3", "0.18.10", "0.19.0", "1.0.0"]) {
    const { store, sent } = harness(true);
    const result = await store(owner, purchase(agentOffer, version), { kind: "store", action: "purchases" });
    assert.deepEqual(result, { outcome: "refused", code: "insufficient_protons" }, version);
    assert.deepEqual(sent.at(-1), { method: "POST", path: "/atum-store/purchases" }, version);
  }
});

test("skill and pet purchases are unaffected by the desktop version", async () => {
  for (const [offer, assistantId] of [
    [skillOffer, assistant],
    [petOffer, null],
  ] as const) {
    for (const version of [undefined, "0.18.2", "garbage", "0.18.3"]) {
      const { store, sent } = harness();
      const result = await store(owner, purchase(offer, version, assistantId), { kind: "store", action: "purchases" });
      assert.deepEqual(result, { outcome: "refused", code: "insufficient_protons" });
      assert.equal(posted(sent), true, `${offer} ${version}`);
    }
  }
});

test("the version rule compares numerically and accepts only MAJOR.MINOR.PATCH", () => {
  assert.equal(deliversAssistants(null), false);
  assert.equal(deliversAssistants("0.18.2"), false);
  assert.equal(deliversAssistants("0.9.99"), false);
  assert.equal(deliversAssistants("0.18.3"), true);
  assert.equal(deliversAssistants("0.18.20"), true);
  assert.equal(deliversAssistants("0.100.0"), true);
  assert.equal(deliversAssistants("0.18.3 "), false);
  assert.equal(deliversAssistants("0.18.-3"), false);
});

// REQ-ASC-2519-REJECT-01 §3.2: hires stay off until the owner's legal P5 check.
test("the hire flag opens only on the exact operator value true", () => {
  assert.equal(storeAgentHiresEnabled({}), false);
  for (const value of ["", "false", "TRUE", "True", "1", "yes", " true", "true "])
    assert.equal(storeAgentHiresEnabled({ ATUM_STORE_AGENT_HIRES_ENABLED: value }), false, value);
  assert.equal(storeAgentHiresEnabled({ ATUM_STORE_AGENT_HIRES_ENABLED: "true" }), true);
});

test("by default the catalog lists no hire while skills and pets stay listed", async () => {
  await withoutHireFlag(async () => {
    for (const caps of [undefined, "store.ownership.1"]) {
      const { store } = harness();
      const result: any = await store(owner, read("catalog", caps), { kind: "store", action: "catalog" });
      assert.deepEqual(result.items.map((i: any) => i.itemId), ["skill/writer", "pet/hatch"], String(caps));
    }
  });
});

test("by default an owned hire stays in entitlements", async () => {
  await withoutHireFlag(async () => {
    const { store } = harness();
    const result: any = await store(owner, read("entitlements"), { kind: "store", action: "entitlements" });
    assert.deepEqual(result.entitlements.map((e: any) => e.itemId), ["agent/researcher"]);
  });
});

test("by default every hire purchase is refused before any sale or hold, whatever the desktop version", async () => {
  await withoutHireFlag(async () => {
    for (const version of [undefined, "0.18.2", "0.18.3", "0.19.0", "1.0.0"]) {
      const { store, sent } = harness();
      const result = await store(owner, purchase(agentOffer, version), { kind: "store", action: "purchases" });
      assert.deepEqual(result, { outcome: "refused", code: "offer_unavailable" }, String(version));
      assert.deepEqual(storeResult(result), result);
      assert.deepEqual(sent, [{ method: "GET", path: "/atum-store/catalog" }], String(version));
    }
  });
});

test("by default skill and pet purchases still reach the Marketplace", async () => {
  await withoutHireFlag(async () => {
    for (const [offer, assistantId] of [[skillOffer, assistant], [petOffer, null]] as const) {
      const { store, sent } = harness();
      const result = await store(owner, purchase(offer, "0.18.3", assistantId), { kind: "store", action: "purchases" });
      assert.deepEqual(result, { outcome: "refused", code: "insufficient_protons" });
      assert.equal(posted(sent), true, offer);
    }
  });
});

test("with hires operator-enabled the catalog lists the hire again", async () => {
  const { store } = harness(true);
  const result: any = await store(owner, read("catalog"), { kind: "store", action: "catalog" });
  assert.deepEqual(result.items.map((i: any) => i.itemId), ["agent/researcher", "skill/writer", "pet/hatch"]);
});

// Sol R1 P1: a company-only hire is dropped by the personal projection; the guard must
// still see it in the raw catalog and refuse before any Marketplace POST.
test("a company-only hire offer is refused before any sale, with the flag unset and a 0.18.3 desktop", async () => {
  const companyHireOffer = "cccccccc-cccc-4ccc-8ccc-ccccccccccc4";
  const companySkillOffer = "cccccccc-cccc-4ccc-8ccc-ccccccccccc5";
  const rows = [
    ...catalog.items,
    { ...catalogItem("agent/company-researcher", companyHireOffer, "agent"), audiences: ["company"] },
    { ...catalogItem("skill/company-writer", companySkillOffer, "agent"), audiences: ["company"] },
  ];
  for (const [offer, hires] of [
    [companyHireOffer, undefined], [companyHireOffer, true], [companySkillOffer, undefined],
  ] as const) {
    await withoutHireFlag(async () => {
      const sent: { method: string; path: string }[] = [];
      const transport = (async (url: string, options: RequestInit) => {
        const path = new URL(url).pathname;
        sent.push({ method: options.method!, path });
        if (path === "/atum-store/catalog") return Response.json({ items: rows });
        return Response.json({ outcome: "refused", code: "insufficient_protons" });
      }) as typeof fetch;
      const rpc = async (_name: string, args: any) => ({ assistant: { id: args.p_assistant } });
      const store = hires === undefined
        ? matrixStore(rpc, config, transport)
        : matrixStore(rpc, config, transport, () => hires);
      const result = await store(owner, purchase(offer, "0.18.3"), { kind: "store", action: "purchases" });
      assert.deepEqual(result, { outcome: "refused", code: "offer_unavailable" }, `${offer} ${hires}`);
      assert.deepEqual(sent, [{ method: "GET", path: "/atum-store/catalog" }], `${offer} ${hires}`);
    });
  }
});

test("an offer the catalog does not list is refused before any sale, whatever the hire flag", async () => {
  for (const hires of [undefined, true]) {
    await withoutHireFlag(async () => {
      const { store, sent } = harness(hires);
      const result = await store(owner, purchase("eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", "0.18.3"), { kind: "store", action: "purchases" });
      assert.deepEqual(result, { outcome: "refused", code: "offer_unavailable" }, String(hires));
      assert.equal(posted(sent), false, String(hires));
      assert.deepEqual(sent, [{ method: "GET", path: "/atum-store/catalog" }], String(hires));
    });
  }
});
