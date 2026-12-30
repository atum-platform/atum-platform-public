import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";

import { ManagedRecallResponseSchema, type ManagedRecallRequest } from "@atum/protocol";

// @ts-expect-error test-only in-memory brain harness backed by local-brain BrainState.
import { TestBrain, ProviderError } from "./__tests__/brain-test-harness.mjs";
// @ts-expect-error shared local-brain test corpus fixture.
import { AGENTS, corpus, withdrawal } from "../../../../packages/local-brain/test/fixtures/corpus.mjs";
import { managedRecall } from "./managed-recall.ts";
import { matrixDomainHandler, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const ISSUER = "https://mas.test/";
const ACCOUNT_A = "72000000-0000-4000-8000-000000000001";
const ACCOUNT_B = "72000000-0000-4000-8000-000000000002";
const ASSISTANT_A = "72000000-0000-4000-8000-000000000011";
const ASSISTANT_B = "72000000-0000-4000-8000-000000000012";

class MemoryJournal {
  data: unknown[] = [];
  async open() { return structuredClone(this.data); }
  assertAvailable() {}
  async records() { return structuredClone(this.data); }
  async append(records: unknown[]) { this.data.push(...structuredClone(records)); }
  async compactReceipts(slugs: string[]) { return { compacted: slugs.length, remaining: 0 }; }
  async close() {}
}

class FixtureEngine {
  pages = new Map<string, string>();
  async start() {}
  async stop() {}
  async call(method: string, args: Record<string, any>) {
    if (method === "get_page") {
      if (!this.pages.has(args.slug)) throw new ProviderError("not_found");
      return { compiled_truth: this.pages.get(args.slug) };
    }
    if (method === "put_page") { this.pages.set(args.slug, args.content); return {}; }
    if (method === "delete_page") { this.pages.delete(args.slug); return {}; }
    if (method === "purge_deleted_pages") return {};
    if (method === "search") return [...this.pages].map(([slug, chunk_text]) => ({ slug, chunk_text }));
    throw new Error(`unexpected engine method ${method}`);
  }
}

async function brain(principal: string, envelope: any) {
  const instance = new TestBrain({ principal, journal: new MemoryJournal(), engine: new FixtureEngine() });
  await instance.start();
  await instance.handle({ principal, kind: "reader", sources: [envelope.source] }, "ingest", envelope);
  return instance;
}

function body(agentPrincipal: string, audience: "private_owner" | "background_private" = "private_owner"): ManagedRecallRequest {
  return {
    requestId: randomUUID(),
    audience: { class: audience },
    agentPrincipal,
    query: "What is the current launch decision?",
    limits: { maxItems: 5, maxContentBytes: 1_536 },
  };
}

function request(token: string, value: unknown, url = "https://api.test/api/matrix/v1/recall") {
  return new Request(url, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify(value),
  });
}

function nativeHandler(options: {
  brains: Map<string, any>;
  allowed?: Map<string, boolean>;
  resolveCount?: { value: number };
}) {
  const identities: Record<string, { subject: string; principal: string; assistant: string }> = {
    "token-a": { subject: "OWNER_A", principal: ACCOUNT_A, assistant: ASSISTANT_A },
    "token-b": { subject: "OWNER_B", principal: ACCOUNT_B, assistant: ASSISTANT_B },
  };
  const mas: MasAuthority = {
    introspect: async (token) => {
      const identity = identities[token];
      return { active: Boolean(identity), client_id: "native", sub: identity?.subject, token_type: "access_token", scope: "openid",
        iss: ISSUER, nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 };
    },
    session: async () => { throw new Error("not used"); },
    userStatus: async () => "active",
    agentUser: async () => { throw new Error("not used"); },
  };
  const rpc: Rpc = async (name, args) => {
    if (name === "matrix_resolve_principal") {
      const identity = Object.values(identities).find((value) => value.subject === args.p_subject);
      if (!identity) throw new Error("unknown subject");
      return { issuer: ISSUER, subject: identity.subject, principal: identity.principal };
    }
    if (name === "matrix_agents_projection") {
      const identity = Object.values(identities).find((value) => value.principal === args.p_owner);
      return identity ? [{ id: identity.assistant, agentPrincipal: AGENTS.a, principal: AGENTS.a, status: "active", roomId: null }] : [];
    }
    throw new Error(`unexpected RPC ${name}`);
  };
  const recall = managedRecall({
    resolveAccount: async (principal) => {
      if (options.resolveCount) options.resolveCount.value += 1;
      const selected = options.brains.get(principal);
      if (!selected) return null;
      return {
        principal,
        recallAllowed: options.allowed?.get(principal) ?? true,
        retrieve: async (context: unknown, input: unknown) => selected.handle(context, "retrieve", input),
      };
    },
  });
  return matrixDomainHandler(
    { issuer: ISSUER, nativeClientId: "native" },
    mas,
    rpc,
    undefined, // appLinks
    undefined, // appWorkspace
    undefined, // appProxies
    undefined, // agentDefinitions
    undefined, // report
    undefined, // wallet
    undefined, // browser
    undefined, // cloud
    undefined, // store
    undefined, // protonCheckout
    undefined, // company
    undefined, // aliases
    undefined, // pets
    undefined, // appBots
    undefined, // s1
    undefined, // officialAccounts
    undefined, // agentLifecycle
    undefined, // cloudSignup
    undefined, // cloudAgents
    undefined, // chats
    recall,
  );
}

test("native owner-token route reaches the real ManagedBrain and keeps accounts A/B isolated", async (t) => {
  const data = corpus();
  const a = await brain(ACCOUNT_A, data.launchMessage);
  const b = await brain(ACCOUNT_B, data.financeCanary);
  t.after(async () => { await a.stop(); await b.stop(); });
  const handle = nativeHandler({ brains: new Map([[ACCOUNT_A, a], [ACCOUNT_B, b]]) });

  const aRequest = body(AGENTS.a);
  const aResponse = await handle(request("token-a", aRequest), "recall");
  assert.equal(aResponse.status, 200);
  const aAnswer = ManagedRecallResponseSchema.parse(await aResponse.json());
  assert.equal(aAnswer.requestId, aRequest.requestId);
  assert.equal(aAnswer.items.length, 1);
  assert.deepEqual(aAnswer.items[0]?.citation, {
    kind: "matrix_event",
    roomId: data.launchMessage.source.id,
    eventId: data.launchMessage.object.id,
  });
  assert.ok(aAnswer.items[0]?.content.includes("October"));
  assert.ok(aAnswer.items.every((item: { untrustedInput: boolean }) => item.untrustedInput));
  assert.ok(aAnswer.items.length <= 5 && aAnswer.contentBytes <= 1_536);

  const bRequest = body(AGENTS.a, "background_private");
  const bResponse = await handle(request("token-b", bRequest), "recall");
  assert.equal(bResponse.status, 200);
  const bAnswer = ManagedRecallResponseSchema.parse(await bResponse.json());
  assert.equal(bAnswer.audience.class, "background_private");
  assert.ok(bAnswer.items[0]?.content.includes("CANARY-SALARY-7731"));
  assert.ok(!JSON.stringify(bAnswer).includes("October"));
});

test("forged account/agent selectors and unknown audiences fail before the brain resolver", async () => {
  const count = { value: 0 };
  const handle = nativeHandler({ brains: new Map(), resolveCount: count });
  const base = body(AGENTS.a);
  for (const forged of [
    { ...base, accountId: ACCOUNT_B },
    { ...base, ownerPrincipal: ACCOUNT_B },
    { ...base, audience: { class: "shared_room", roomId: "!forged:atumplatform.com" } },
    { ...base, audience: { class: "unknown" } },
  ]) {
    const response = await handle(request("token-a", forged), "recall");
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid" });
  }
  const foreignAgent = await handle(request("token-a", { ...base, agentPrincipal: "72000000-0000-4000-8000-000000000099" }), "recall");
  assert.equal(foreignAgent.status, 403);
  assert.equal(count.value, 0);
});

test("the trusted privacy seam blocks deliberate and automatic recall, without fabricating a control store", async (t) => {
  const instance = await brain(ACCOUNT_A, corpus().launchMessage);
  t.after(() => instance.stop());
  let called = false;
  const domain = managedRecall({ resolveAccount: async (principal) => ({
    principal,
    recallAllowed: false,
    retrieve: async () => { called = true; throw new Error("must not run"); },
  }) });
  const answer = await domain({ issuer: ISSUER, principal: ACCOUNT_A }, AGENTS.a, body(AGENTS.a), { route: "native" });
  assert.deepEqual(answer, { status: 503, body: { error: "unavailable" } });
  assert.equal(called, false);
});

test("account deletion remains terminal in the real journal and route recall returns no retained item", async (t) => {
  const data = corpus();
  const instance = await brain(ACCOUNT_A, data.launchMessage);
  t.after(() => instance.stop());
  await instance.handle(
    { principal: ACCOUNT_A, kind: "owner", agentPrincipal: AGENTS.a, audience: { class: "private_owner" } },
    "withdraw",
    withdrawal({ kind: "account" }, "account_deleted"),
  );
  const handle = nativeHandler({ brains: new Map([[ACCOUNT_A, instance]]) });
  const response = await handle(request("token-a", body(AGENTS.a)), "recall");
  assert.equal(response.status, 200);
  const answer = ManagedRecallResponseSchema.parse(await response.json());
  assert.deepEqual(answer.items, []);
});

test("one deadline covers account resolution and retrieval, aborts the port, and fails closed", async () => {
  let aborted = false;
  const domain = managedRecall({
    budgetMs: 20,
    resolveAccount: async (principal) => ({
      principal,
      recallAllowed: true,
      retrieve: async (_context, _request, signal) => new Promise((_, reject) => {
        signal.addEventListener("abort", () => { aborted = true; reject(new Error("cancelled")); }, { once: true });
      }),
    }),
  });
  const started = performance.now();
  const answer = await domain({ issuer: ISSUER, principal: ACCOUNT_A }, AGENTS.a, body(AGENTS.a), { route: "native" });
  assert.deepEqual(answer, { status: 503, body: { error: "unavailable" } });
  assert.equal(aborted, true);
  assert.ok(performance.now() - started >= 15, "the injected deadline, not an eager failure, closed the call");
});

test("each call forwards its own current-turn query and never reuses the previous turn", async () => {
  const queries: string[] = [];
  const domain = managedRecall({ resolveAccount: async (principal) => ({
    principal,
    recallAllowed: true,
    retrieve: async (_context, input) => {
      queries.push(input.query);
      return { requestId: input.requestId, audience: input.audience, status: "ok", items: [], coverage: [], contentBytes: 0 };
    },
  }) });
  const first = { ...body(AGENTS.a), query: "turn N query" };
  const second = { ...body(AGENTS.a), query: "turn N+1 current query" };
  assert.equal((await domain({ issuer: ISSUER, principal: ACCOUNT_A }, AGENTS.a, first, { route: "native" })).status, 200);
  assert.equal((await domain({ issuer: ISSUER, principal: ACCOUNT_A }, AGENTS.a, second, { route: "native" })).status, 200);
  assert.deepEqual(queries, ["turn N query", "turn N+1 current query"]);
});

test("a resolver cannot substitute another account's brain binding", async () => {
  const domain = managedRecall({ resolveAccount: async () => ({
    principal: ACCOUNT_B,
    recallAllowed: true,
    retrieve: async () => { throw new Error("must not run"); },
  }) });
  assert.deepEqual(
    await domain({ issuer: ISSUER, principal: ACCOUNT_A }, AGENTS.a, body(AGENTS.a), { route: "native" }),
    { status: 503, body: { error: "unavailable" } },
  );
});
