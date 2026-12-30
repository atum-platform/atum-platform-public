import assert from "node:assert/strict";
import { test } from "node:test";
import sharp from "sharp";
import { matrixPets, validPetSpritesheet } from "./matrix-pets.ts";
import { hashSkillBundleFiles } from "./assistant-content.ts";
import { validateAccountPetBundle } from "./account-pet-content.ts";
import { MatrixAuthorityError, matrixDomainHandler, matrixRpcError } from "./matrix-authority.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";

const owner = { issuer: "https://mas.example/", subject: "human", principal: "14100000-0000-4000-8000-000000000001" };
const assistantId = "14100000-0000-4000-8000-000000000002";
const requestId = "14100000-0000-4000-8000-000000000003";
const creditEntitlementId = "14100000-0000-4000-8000-000000000004";
const key = "private-test-only-signing-key-32-bytes";
const sha = "a".repeat(64);
function req(method = "GET", input?: unknown, suffix = "") {
  return new Request("https://domain.example/api/matrix/v1/pets" + suffix, { method,
    headers: { authorization: "Bearer human-token", ...(input === undefined ? {} : { "Content-Type": "application/json" }) },
    ...(input === undefined ? {} : { body: JSON.stringify(input) }) });
}
async function bundle(width = 192, height = 208) {
  const sprite = await sharp({ create: { width, height, channels: 4, background: "#164f62" } }).png().toBuffer();
  // Actual Python canonical metadata contains the floating lexical form 1.0.
  const metadata = Buffer.from('{"extraRows":["sleep","carried"],"size":1.0,"spritesheetPath":"spritesheet.png"}');
  const files = [{ path: "pet.json", raw: metadata }, { path: "spritesheet.png", raw: sprite }];
  return { schema_version: 1 as const, sha256: hashSkillBundleFiles(files), files: files.map(f => ({ path: f.path, content_base64: f.raw.toString("base64") })) };
}
function fixture(options: { downloadFails?: boolean; denyRead?: boolean; providerFails?: boolean;
  credit?: unknown; creditStatus?: number; rounds?: unknown; creditFormFails?: boolean } = {}) {
  const calls: string[] = [], blobs = new Map<string, Buffer>(), proofs: unknown[] = [];
  let reservation: Record<string, unknown> | undefined, completed = false;
  const storage = { storage: { from(bucket: string) {
    assert.equal(bucket, "account-pets");
    return { async upload(path: string, bytes: Buffer, config: unknown) {
      calls.push("upload"); assert.deepEqual(config, { contentType: "application/json", upsert: false });
      if (!options.downloadFails && !blobs.has(path)) blobs.set(path, bytes);
      return { error: new Error("ambiguous upload acknowledgement") };
    }, async download(path: string) { calls.push("download"); const data = blobs.get(path);
      return { data: data ? new Blob([new Uint8Array(data)]) : null, error: null }; } };
  } } };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push(name); assert.equal(args.p_owner, owner.principal);
    if (name === "matrix_pet_content") {
      if (options.denyRead && !args.p_confirm) throw new MatrixAuthorityError(404);
      return args.p_confirm ? { status: "available" } : { storage_path: `p/${owner.principal}/${args.p_sha256}.json` };
    }
    if (name === "matrix_pet_library") return { pets: completed ? [{ pet_id: requestId, content_sha256: reservation!.sha256 }] : [] };
    if (name === "matrix_pet_rounds_left" && !Object.hasOwn(args, "p_credit")) return 1;
    if (name === "matrix_pet_rounds_left") { proofs.push(args.p_credit);
      if (options.creditFormFails) throw new MatrixAuthorityError(503);
      return options.rounds ?? { free: 2, credit: 0, creditEntitlementId: null }; }
    if (name === "matrix_pet_catalog") return { owner: owner.principal, agent: assistantId, serverTime: new Date().toISOString(),
      items: ["gigi", "cookie", "mochi", "bailey"].map(slug => ({ slug, name: slug, ref: { kind: "bundled", slug }, access: "available", visitEndsAt: null })),
      personal: [], visit: { state: "none", startedAt: null, endsAt: null } };
    return {};
  };
  const transport: typeof fetch = async (url, init) => {
    const path = new URL(String(url)).pathname, body = String(init?.body ?? ""); calls.push(path);
    assert.equal(init?.redirect, "error");
    const headers = new Headers(init?.headers);
    assert.equal(headers.get("authorization"), null);
    assert.deepEqual(verifyStoreAssertion(headers.get("x-atum-store-assertion")!, { method: init!.method!, path, body }, key),
      { principal: owner.principal, assistantId: null });
    if (options.providerFails) return Response.json({ private: "credential-canary" }, { status: 500 });
    if (path.endsWith("/assets")) return Response.json({ assets: completed ? [{ entitlementId: creditEntitlementId,
      itemId: "pet/hatch-first", petId: requestId, requestId, sha256: reservation!.sha256 }] : [{ entitlementId: creditEntitlementId,
      itemId: "pet/gigi", petId: "gigi", requestId: null, sha256: sha, private: "never projected" }] });
    if (path.endsWith("/begin")) { const input = JSON.parse(body);
      if (reservation) assert.deepEqual(input, reservation); else reservation = input;
      return Response.json({ ...reservation, state: completed ? "completed" : "reserved" }); }
    if (path.endsWith("/finish")) { assert.deepEqual(JSON.parse(body), { requestId }); completed = true;
      return Response.json({ ...reservation, state: "completed" }); }
    if (path.endsWith("/pets/credit")) return Response.json(options.credit ?? { credit: null }, { status: options.creditStatus ?? 200 });
    if (path.endsWith("/catalog")) return Response.json({ items: [] });
    if (path.endsWith("/entitlements")) return Response.json({ entitlements: [] });
    throw new Error("unexpected private request");
  };
  return { calls, blobs, options, proofs, rpc, handler: matrixPets(rpc, () => storage as any, () => ({ origin: "https://store.example", key }), transport) };
}
test("decode accepts real exported geometry and rejects small, malformed and truncated sprites before a credit reservation", async () => {
  const valid = validateAccountPetBundle(await bundle())!;
  assert.ok(valid); assert.equal(await validPetSpritesheet(valid), true);
  const small = validateAccountPetBundle(await bundle(1,1))!;
  assert.equal(await validPetSpritesheet(small), false);
  const f = fixture();
  for (const b of [small, { ...valid, sha256: sha }, { ...valid, files: valid.files.map(file => file.path === "spritesheet.png" ? { ...file, content_base64: "bm90IGFuIGltYWdl" } : file) }]) {
    await assert.rejects(f.handler(owner, req("POST", { requestId, creditEntitlementId, display_name: "Pet", description: "", bundle: b }), { kind: "pets", action: "personal" }),
      (e: any) => e.status === 400);
  }
  assert.deepEqual(f.calls, []);
});
test("publication orders paid-credit reservation, quota, verified immutable bytes and credit consumption; exact retry recovers", async () => {
  const f = fixture(); const b = await bundle();
  const input = { requestId, creditEntitlementId, display_name: "Pet", description: "A small pet", bundle: b };
  const expected = { pet: { pet_id: requestId, content_sha256: b.sha256 } };
  assert.deepEqual(await f.handler(owner, req("POST", input), { kind: "pets", action: "personal" }), expected);
  assert.deepEqual(f.calls, ["/atum-store/pets/publications/begin", "matrix_pet_stage", "upload", "download", "matrix_pet_content",
    "/atum-store/pets/publications/finish", "/atum-store/pets/assets", "matrix_pet_library"]);
  assert.equal(f.blobs.size, 1);
  assert.deepEqual(await f.handler(owner, req("POST", input), { kind: "pets", action: "personal" }), expected);
  assert.equal(f.blobs.size, 1);
});
test("metadata matches native UTF-16 and UTF-8 bounds before reserving a credit", async () => {
  const b = await bundle();
  for (const [display_name, description] of [
    ["😀".repeat(51), ""], ["Pet\tname", ""], ["x".repeat(101), ""],
    ["Pet", "😀".repeat(1001)], ["Pet", "x".repeat(2001)], ["Pet", "\0"],
    ["\ud800", ""], ["Pet", "\ud800"],
  ]) {
    const f = fixture();
    await assert.rejects(f.handler(owner, req("POST", { requestId, creditEntitlementId, display_name, description, bundle: b }),
      { kind: "pets", action: "personal" }), (e: any) => e.status === 400);
    assert.deepEqual(f.calls, []);
  }
  for (const [display_name, description] of [
    ["😀".repeat(50), "😀".repeat(1000)], ["x".repeat(100), "x".repeat(2000)], ["Pet", "line\tbreak\n"],
  ]) {
    const f = fixture();
    await f.handler(owner, req("POST", { requestId, creditEntitlementId, display_name, description, bundle: b }),
      { kind: "pets", action: "personal" });
    assert.ok(f.calls.includes("/atum-store/pets/publications/finish"));
  }
});
test("permanent pet quota errors are terminal while database outages remain retryable", () => {
  assert.equal(matrixRpcError({ code: "54000", message: "payload_too_large" }).status, 400);
  assert.equal(matrixRpcError({ code: "54000", message: "other_provider_error" }).status, 503);
  assert.equal(matrixRpcError({ code: "08006", message: "connection failed" }).status, 503);
});
test("failed upload keeps credit reserved and retries the same artwork before consuming it", async () => {
  const f = fixture({ downloadFails: true }); const b = await bundle();
  const input = { requestId, creditEntitlementId, display_name: "Pet", description: "", bundle: b };
  await assert.rejects(f.handler(owner, req("POST", input), { kind: "pets", action: "personal" }), (e: any) => e.status === 503);
  assert.equal(f.calls.includes("/atum-store/pets/publications/finish"), false);
  assert.equal(f.calls.includes("matrix_pet_content"), false);
  f.options.downloadFails = false;
  assert.deepEqual(await f.handler(owner, req("POST", input), { kind: "pets", action: "personal" }), { pet: { pet_id: requestId, content_sha256: b.sha256 } });
});
test("private reads authorize fresh owner proofs before Storage and outages never become empty success", async () => {
  const f = fixture({ denyRead: true });
  await assert.rejects(f.handler(owner, req(), { kind: "pets", action: "content", sha256: sha }), (e: any) => e.status === 404);
  assert.deepEqual(f.calls, ["/atum-store/pets/assets", "matrix_pet_content"]);
  const outage = fixture({ providerFails: true });
  await assert.rejects(outage.handler(owner, req(), { kind: "pets", action: "library" }), (e: any) => e.status === 503 && !e.message.includes("canary"));
  assert.deepEqual(outage.calls, ["/atum-store/pets/assets"]);
});
test("catalog returns strict current offers and suppresses null visit timestamps for desktop parsing", async () => {
  const f = fixture(); const result: any = await f.handler(owner, req(), { kind: "pets", action: "catalog", assistantId });
  assert.equal(result.items.length, 4);
  assert.deepEqual(result.hatch, { offer: null, creditEntitlementId: null, roundsLeft: 2, freeRoundsLeft: 2, creditRoundsLeft: 0 });
  assert.ok(result.items.every((item: any) => !Object.hasOwn(item, "visitEndsAt") && item.offer === null));
  assert.deepEqual(f.proofs, [{ credit: null }]);
});
test("catalog proves a paid hatch credit to SQL and reports its rounds within the desktop's 0..3 contract", async () => {
  const credit = { entitlementId: creditEntitlementId, itemId: "pet/hatch" };
  const f = fixture({ credit: { credit }, rounds: { free: 0, credit: 10, creditEntitlementId } });
  const result: any = await f.handler(owner, req(), { kind: "pets", action: "catalog", assistantId });
  assert.deepEqual(f.proofs, [{ credit }]);
  assert.equal(result.hatch.roundsLeft, 3); assert.equal(result.hatch.freeRoundsLeft, 0); assert.equal(result.hatch.creditRoundsLeft, 10);
  const spent = fixture({ credit: { credit }, rounds: { free: 0, credit: 0, creditEntitlementId } });
  assert.equal((await spent.handler(owner, req(), { kind: "pets", action: "catalog", assistantId }) as any).hatch.roundsLeft, 0);
});
test("catalog falls back to the one-argument free-rounds form when the credit form fails (0193 not live or rolled back)", async () => {
  const credit = { entitlementId: creditEntitlementId, itemId: "pet/hatch" };
  const f = fixture({ credit: { credit }, creditFormFails: true });
  const result: any = await f.handler(owner, req(), { kind: "pets", action: "catalog", assistantId });
  assert.equal(result.items.length, 4); assert.deepEqual(f.proofs, [{ credit }]);
  assert.deepEqual(result.hatch, { offer: null, creditEntitlementId: null, roundsLeft: 1, freeRoundsLeft: 1, creditRoundsLeft: 0 });
  assert.equal(f.calls.filter(c => c === "matrix_pet_rounds_left").length, 2);
});
test("catalog treats a missing or malformed Store credit answer as unknown, not as no credit", async () => {
  for (const options of [{ creditStatus: 404 }, { credit: { credit: { entitlementId: "nope", itemId: "pet/hatch" } } },
    { credit: { credit: null, extra: true } }, { credit: { credit: { entitlementId: creditEntitlementId, itemId: "pet/gigi" } } }]) {
    const f = fixture(options);
    const result: any = await f.handler(owner, req(), { kind: "pets", action: "catalog", assistantId });
    assert.deepEqual(f.proofs, [null]); assert.equal(result.hatch.roundsLeft, 2);
  }
  for (const rounds of [2, { free: 4, credit: 0 }, { free: 0, credit: -1 }, { free: 0 }]) {
    await assert.rejects(fixture({ rounds }).handler(owner, req(), { kind: "pets", action: "catalog", assistantId }),
      (e: any) => e.status === 503);
  }
});
test("native pet route intercepts the old selection adapter and rejects browser Origin before identity or provider access", async () => {
  let visits = 0;
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native" }, {
    async introspect() { visits++; return { active: true, sub: owner.subject, client_id: "native", token_type: "access_token", scope: "openid", nbf: Date.now()/1000-5, exp: Date.now()/1000+60 }; },
  } as any, async () => owner, undefined, undefined, undefined, async () => { throw new Error("unsafe old pet adapter"); },
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    async (_owner, _request, resource) => ({ action: resource.action }));
  assert.deepEqual(await (await handle(req(), { kind: "agent", id: assistantId, action: "pet" })).json(), { action: "selection" });
  const blocked = new Request(req(), { headers: { authorization: "Bearer human-token", Origin: "https://browser.example" } });
  assert.equal((await handle(blocked, { kind: "pets", action: "library" })).status, 403);
  assert.equal(visits, 1);
});

test("work pet route enforces read-through, revision CAS, unowned 409, body cap, auth/origin guards, 503 fidelity, and leaves /agents/{id}/pet unchanged", async () => {
  const nowIso = "2026-12-07T00:00:00.000Z";
  const visitEnd = "2026-12-14T00:00:00.000Z";
  const assistantFixture = {
    owner: owner.principal,
    agent: "14100000-0000-4000-8000-000000000099",
    revision: 1,
    pet: { ref: { kind: "bundled", slug: "cookie" }, enabled: true, scale: 1.2 },
    provenance: "explicit",
    access: "owned",
    visitEndsAt: null,
    serverTime: nowIso,
  };
  let revision = 1;
  let workPet: unknown = null;
  let visitStarted = false;
  let storeFails = false;
  let sqlMalformed = false;
  let ownedSlugs = new Set<string>(["cookie", "mochi"]);
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    rpcCalls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_pet_read") return structuredClone(assistantFixture);
    if (name === "matrix_work_pet_read") {
      if (sqlMalformed) return null;
      return {
        owner: owner.principal,
        revision,
        pet: workPet ?? structuredClone(assistantFixture.pet),
        provenance: workPet ? "explicit" : "inherited",
        access: workPet && (workPet as any).ref === null ? null : "owned",
        visitEndsAt: null,
        serverTime: nowIso,
      };
    }
    if (name === "matrix_work_pet_write") {
      const pet = args.new_pet as { ref: { kind: string; slug?: string } | null; enabled: boolean; scale: number };
      if (pet.ref !== null && (pet.ref.kind !== "bundled" || !ownedSlugs.has(pet.ref.slug ?? ""))) {
        throw matrixRpcError({ code: "PT409", message: "pet_not_owned" });
      }
      if (args.expected_revision !== revision) {
        throw matrixRpcError({ code: "PT409", message: "revision_conflict" });
      }
      revision += 1;
      workPet = structuredClone(pet);
      return {
        owner: owner.principal,
        revision,
        pet: workPet,
        provenance: "explicit",
        access: pet.ref === null ? null : "owned",
        visitEndsAt: null,
        serverTime: nowIso,
      };
    }
    if (name === "matrix_work_pet_visit_start") {
      visitStarted = true;
      return { startedAt: nowIso, endsAt: visitEnd, serverTime: nowIso };
    }
    if (name === "matrix_pet_rounds_left") return { free: 2, credit: 0, creditEntitlementId: null };
    if (name === "matrix_work_pet_catalog") {
      return {
        owner: owner.principal,
        serverTime: nowIso,
        items: ["gigi", "cookie", "mochi", "bailey"].map(slug => ({
          slug, name: slug, ref: { kind: "bundled", slug },
          access: ownedSlugs.has(slug) ? "owned" : slug === "gigi" && visitStarted ? "visiting" : "available",
          visitEndsAt: slug === "gigi" && visitStarted ? visitEnd : null,
        })),
        personal: [],
        visit: { state: visitStarted ? "visiting" : "none", startedAt: visitStarted ? nowIso : null, endsAt: visitStarted ? visitEnd : null },
      };
    }
    throw new Error(`unexpected rpc ${name}`);
  };
  const transport: typeof fetch = async (url) => {
    const path = new URL(String(url)).pathname;
    if (storeFails) return Response.json({ private: "secret-leak" }, { status: 500 });
    if (path.endsWith("/assets")) {
      return Response.json({
        assets: [...ownedSlugs].map(slug => ({
          entitlementId: creditEntitlementId, itemId: `pet/${slug}`, petId: slug, requestId: null, sha256: sha,
        })),
      });
    }
    if (path.endsWith("/pets/credit")) return Response.json({ credit: null });
    if (path.endsWith("/catalog")) return Response.json({ items: [] });
    if (path.endsWith("/entitlements")) return Response.json({ entitlements: [] });
    throw new Error(`unexpected store path ${path}`);
  };
  let introspectCalls = 0;
  const mas = {
    async introspect() {
      introspectCalls += 1;
      return {
        active: true, sub: owner.subject, client_id: "native", token_type: "access_token",
        scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300,
      };
    },
  } as any;
  const petsDomain = matrixPets(rpc, () => null as any, () => ({ origin: "https://store.example", key }), transport);
  const handle = matrixDomainHandler(
    { issuer: owner.issuer, nativeClientId: "native" }, mas, rpc,
    undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, petsDomain,
  );
  const workReq = (path: string, method = "GET", body?: unknown, extraHeaders: Record<string, string> = {}) =>
    new Request(`https://domain.example/api/matrix/v1${path}`, {
      method,
      headers: {
        authorization: "Bearer human-token",
        ...(body === undefined ? {} : { "content-type": "application/json" }),
        ...extraHeaders,
      },
      ...(body === undefined ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }),
    });

  // 1. Missing token -> 401 before MAS; Browser Origin -> 403 before MAS
  const noToken = await handle(new Request("https://domain.example/api/matrix/v1/work/pet", { method: "GET" }), { kind: "work", action: "pet" });
  assert.equal(noToken.status, 401);
  assert.equal(noToken.headers.get("cache-control"), "no-store");
  const browserOrigin = await handle(workReq("/work/pet", "GET", undefined, { origin: "https://evil.example" }), { kind: "work", action: "pet" });
  assert.equal(browserOrigin.status, 403);
  assert.equal(introspectCalls, 0);

  // 2. Read-through returns primary assistant's pet with provenance=inherited and performs zero write
  const inheritedRes = await handle(workReq("/work/pet", "GET"), { kind: "work", action: "pet" });
  assert.equal(inheritedRes.status, 200);
  assert.equal(inheritedRes.headers.get("cache-control"), "no-store");
  assert.deepEqual(await inheritedRes.json(), {
    owner: owner.principal,
    revision: 1,
    pet: assistantFixture.pet,
    provenance: "inherited",
    access: "owned",
    visitEndsAt: null,
    serverTime: nowIso,
  });
  assert.equal(rpcCalls.some(c => c.name === "matrix_work_pet_write"), false);

  // 3. Explicit PUT stores work.pet and leaves /agents/{id}/pet fixture byte-identical
  const beforeAgent = await (await handle(workReq(`/agents/${assistantId}/pet`, "GET"), { kind: "agent", id: assistantId, action: "pet" })).text();
  const putRes = await handle(workReq("/work/pet", "PUT", {
    expected_revision: 1,
    pet: { ref: { kind: "bundled", slug: "mochi" }, enabled: true, scale: 1.5 },
  }), { kind: "work", action: "pet" });
  assert.equal(putRes.status, 200);
  assert.equal(putRes.headers.get("cache-control"), "no-store");
  assert.deepEqual(await putRes.json(), {
    owner: owner.principal,
    revision: 2,
    pet: { ref: { kind: "bundled", slug: "mochi" }, enabled: true, scale: 1.5 },
    provenance: "explicit",
    access: "owned",
    visitEndsAt: null,
    serverTime: nowIso,
  });
  const afterAgent = await (await handle(workReq(`/agents/${assistantId}/pet`, "GET"), { kind: "agent", id: assistantId, action: "pet" })).text();
  assert.equal(afterAgent, beforeAgent);

  // 4. Stale revision -> 409; Unowned personal or catalog pet -> 409
  const staleRes = await handle(workReq("/work/pet", "PUT", {
    expected_revision: 1,
    pet: { ref: { kind: "bundled", slug: "cookie" }, enabled: true, scale: 1 },
  }), { kind: "work", action: "pet" });
  assert.equal(staleRes.status, 409);
  for (const unownedRef of [
    { kind: "personal", pet_id: "14100000-0000-4000-8000-000000000088" },
    { kind: "catalog", item_id: "paid-pet" },
    { kind: "bundled", slug: "bailey" },
  ]) {
    const res = await handle(workReq("/work/pet", "PUT", {
      expected_revision: 2,
      pet: { ref: unownedRef, enabled: true, scale: 1 },
    }), { kind: "work", action: "pet" });
    assert.equal(res.status, 409, JSON.stringify(unownedRef));
  }

  // 5. Forged owner/provenance/query/header and >4096B body -> 400
  const forgedHeader = await handle(workReq("/work/pet", "GET", undefined, { "x-atum-principal": "14100000-0000-4000-8000-000000000077" }), { kind: "work", action: "pet" });
  assert.equal(forgedHeader.status, 400);
  const forgedQuery = await handle(workReq("/work/pet?owner=14100000-0000-4000-8000-000000000077", "GET"), { kind: "work", action: "pet" });
  assert.equal(forgedQuery.status, 400);
  const forgedBody = await handle(workReq("/work/pet", "PUT", {
    expected_revision: 2,
    pet: { ref: null, enabled: false, scale: 1 },
    provenance: "explicit",
  }), { kind: "work", action: "pet" });
  assert.equal(forgedBody.status, 400);
  const oversized = await handle(workReq("/work/pet", "PUT", " ".repeat(4097)), { kind: "work", action: "pet" });
  assert.equal(oversized.status, 400);

  // 6. Owner-level visit and catalog work without any assistantId
  const visitRes = await handle(workReq("/work/pets/visit", "POST", {}), { kind: "work", action: "pets-visit" });
  assert.equal(visitRes.status, 200);
  assert.deepEqual(await visitRes.json(), { startedAt: nowIso, endsAt: visitEnd, serverTime: nowIso });
  const catalogRes = await handle(workReq("/work/pets", "GET"), { kind: "work", action: "pets" });
  assert.equal(catalogRes.status, 200);
  const catalogJson: any = await catalogRes.json();
  assert.equal(catalogJson.owner, owner.principal);
  assert.equal("agent" in catalogJson, false);
  assert.equal(catalogJson.items.length, 4);
  assert.equal(catalogJson.items.find((i: any) => i.slug === "gigi").access, "visiting");
  assert.equal(catalogJson.items.find((i: any) => i.slug === "gigi").visitEndsAt, visitEnd);
  assert.equal(catalogJson.visit.state, "visiting");
  assert.equal(catalogJson.hatch.roundsLeft, 2);

  // 7. Provider failure -> 503, never collapsed to empty/default
  storeFails = true;
  const storeDown = await handle(workReq("/work/pet", "GET"), { kind: "work", action: "pet" });
  assert.equal(storeDown.status, 503);
  const storeDownBody = await storeDown.text();
  assert.equal(storeDownBody.includes("secret-leak"), false);
  assert.equal(storeDownBody.includes("gigi"), false);
  storeFails = false;
  sqlMalformed = true;
  const badSql = await handle(workReq("/work/pet", "GET"), { kind: "work", action: "pet" });
  assert.equal(badSql.status, 503);
  sqlMalformed = false;
});

test("work catalog propagates genuine 503 from paid-rounds RPC and falls back only on confirmed missing-RPC codes (PGRST202 / 42883)", async () => {
  const credit = { entitlementId: creditEntitlementId, itemId: "pet/hatch" };
  const makeWorkCatalogHandler = (twoArgError: unknown) => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const rpc = async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name === "matrix_resolve_principal") return owner;
      if (name === "matrix_pet_rounds_left" && Object.hasOwn(args, "p_credit")) throw twoArgError;
      if (name === "matrix_pet_rounds_left") return 1;
      if (name === "matrix_work_pet_catalog") {
        return {
          owner: owner.principal,
          serverTime: "2026-12-07T00:00:00.000Z",
          items: ["gigi", "cookie", "mochi", "bailey"].map(slug => ({
            slug, name: slug, ref: { kind: "bundled", slug }, access: "available", visitEndsAt: null,
          })),
          personal: [],
          visit: { state: "none", startedAt: null, endsAt: null },
        };
      }
      throw new Error(`unexpected rpc ${name}`);
    };
    const transport: typeof fetch = async (url) => {
      const path = new URL(String(url)).pathname;
      if (path.endsWith("/assets")) return Response.json({ assets: [] });
      if (path.endsWith("/pets/credit")) return Response.json({ credit });
      if (path.endsWith("/catalog")) return Response.json({ items: [] });
      if (path.endsWith("/entitlements")) return Response.json({ entitlements: [] });
      throw new Error(`unexpected store path ${path}`);
    };
    const mas = {
      async introspect() {
        return {
          active: true, sub: owner.subject, client_id: "native", token_type: "access_token",
          scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300,
        };
      },
    } as any;
    const petsDomain = matrixPets(rpc, () => null as any, () => ({ origin: "https://store.example", key }), transport);
    const handle = matrixDomainHandler(
      { issuer: owner.issuer, nativeClientId: "native" }, mas, rpc,
      undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined,
      undefined, undefined, undefined, undefined, petsDomain,
    );
    return { handle, calls };
  };

  // Genuine 503 from paid-rounds RPC -> HTTP 503 (never 200 with creditRoundsLeft: 0)
  const outage = makeWorkCatalogHandler(new MatrixAuthorityError(503));
  const outageRes = await outage.handle(
    new Request("https://domain.example/api/matrix/v1/work/pets", { headers: { authorization: "Bearer human-token" } }),
    { kind: "work", action: "pets" },
  );
  assert.equal(outageRes.status, 503);
  assert.equal(outage.calls.filter(c => c.name === "matrix_pet_rounds_left").length, 1);

  // Confirmed missing RPC (PGRST202 and 42883) -> clean fallback to 1-arg free-rounds form
  for (const code of ["PGRST202", "42883"] as const) {
    const missing = makeWorkCatalogHandler(Object.assign(new Error("function not found"), { code }));
    const res = await missing.handle(
      new Request("https://domain.example/api/matrix/v1/work/pets", { headers: { authorization: "Bearer human-token" } }),
      { kind: "work", action: "pets" },
    );
    assert.equal(res.status, 200, code);
    const body: any = await res.json();
    assert.equal(body.items.length, 4);
    assert.deepEqual(body.hatch, { offer: null, creditEntitlementId: null, roundsLeft: 1, freeRoundsLeft: 1, creditRoundsLeft: 0 });
    assert.equal(missing.calls.filter(c => c.name === "matrix_pet_rounds_left").length, 2, code);
  }
});
