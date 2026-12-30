// @vitest-environment node
// Opt-in proof only. Real pinned MAS, real introspection/session/status endpoints,
// production domain handler, and real service-role SQL; no account/status mocks.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { resolve, join } from "node:path";
import { test, vi } from "vitest";
import { masAuthority, matrixDomainHandler, matrixRpcError, type Rpc, type MatrixResource } from "../matrix-authority";

vi.mock("openid-client", async importOriginal => {
  const actual = await importOriginal<typeof import("openid-client")>();
  return { ...actual, discovery: (issuer: URL, client: string, secret: string, auth: any, options: any) => {
    // The disposable Compose harness is loopback HTTP. Only relax transport in
    // this test module, for this exact issuer. Production discovery is unchanged.
    if (process.env.ATUM_LIVE_MAS_LOCK_PROOF === "1" && issuer.href === "http://127.0.0.1:38080/")
      return actual.discovery(issuer, client, secret, auth,
        { ...options, execute: [...(options?.execute ?? []), actual.allowInsecureRequests] });
    return actual.discovery(issuer, client, secret, auth, options);
  } };
});

test.skipIf(process.env.ATUM_LIVE_MAS_LOCK_PROOF !== "1")("live MAS lock withdraws real domain execution without sibling or unlock revival", async () => {
  const runtime = resolve(process.env.ATUM_LIVE_MAS_LOCK_RUNTIME ?? "");
  assert.ok(process.env.ATUM_LIVE_MAS_LOCK_RUNTIME, "the disposable runtime must be supplied explicitly");
  const proof = JSON.parse(readFileSync(join(runtime, "proof.json"), "utf8"));
  const input = JSON.parse(readFileSync(join(runtime, "domain-lock-input.json"), "utf8"));
  assert.equal(proof.mas, "http://127.0.0.1:38080/");
  assert.equal(proof.admin, "http://127.0.0.1:38081/");
  assert.equal(proof.project, "atum-signup-proof");
  assert.equal(resolve(proof.runtime), runtime, "the harness must name its own runtime");
  const { Client } = createRequire(import.meta.url)("pg");
  const db = new Client({ connectionString: "postgresql://postgres:postgres@127.0.0.1:57422/postgres" });
  await db.connect();
  const config = { issuer: proof.mas, nativeClientId: proof.domainNativeClientId,
    introspectionClientId: proof.introspection.clientId, introspectionClientSecret: proof.introspection.secret,
    operatorClientId: proof.operator.clientId, operatorClientSecret: proof.operator.secret, adminBaseUrl: proof.admin };
  const mas = masAuthority(config);
  const rpc: Rpc = async (name, args) => {
    assert.match(name, /^matrix_[a-z_]+$/);
    for (const key of Object.keys(args)) assert.match(key, /^p_[a-z_]+$/);
    await db.query("begin");
    try {
      await db.query("set local role service_role");
      const fields = Object.keys(args).map((key, index) => `"${key}" => $${index + 1}`).join(", ");
      const result = await db.query(`select atum."${name}"(${fields}) as value`, Object.values(args));
      await db.query("commit");
      return result.rows[0].value;
    } catch (error: any) {
      await db.query("rollback");
      throw matrixRpcError({ code: error.code, message: error.message, details: error.detail });
    }
  };
  const handle = matrixDomainHandler(config, mas, rpc, undefined, undefined, undefined, undefined, () => {});
  const request = (body?: unknown, method = "POST") => new Request("http://127.0.0.1/proof", {
    method, headers: { authorization: `Bearer ${input.accessToken}`, ...(body === undefined ? {} : { "content-type": "application/json" }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  const invoke = async (resource: MatrixResource, body?: unknown, method = "POST", status = 200) => {
    const response = await handle(request(body, method), resource);
    assert.equal(response.status, status, `${typeof resource === "string" ? resource : resource.kind} expected ${status}`);
    return response.status === 204 ? null : response.json();
  };
  const operator = await fetch(new URL("oauth2/token", proof.mas), { method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded",
      authorization: `Basic ${Buffer.from(`${proof.operator.clientId}:${proof.operator.secret}`).toString("base64")}` },
    body: new URLSearchParams({ grant_type: "client_credentials", scope: "urn:mas:admin" }) });
  assert.equal(operator.status, 200);
  const operatorToken = (await operator.json()).access_token;
  const change = async (masUser: string, action: string) => {
    assert.match(masUser, /^[0-9A-Za-z]+$/);
    assert.ok(["lock", "unlock", "deactivate", "reactivate"].includes(action));
    const response = await fetch(new URL(`api/admin/v1/users/${masUser}/${action}`, proof.admin), {
      method: "POST", redirect: "error", headers: { authorization: `Bearer ${operatorToken}`, "content-type": "application/json" }, body: "{}" });
    assert.equal(response.status, 200, `disposable MAS ${action}`);
  };
  const state = async (principal: string) => (await db.query("select state from atum.principals where id=$1", [principal])).rows[0].state;
  try {
    const matrixTokenResponse = await handle(new Request("http://127.0.0.1/proof", {
      headers: { authorization: `Bearer ${input.matrixAccessToken}` },
    }), "me");
    assert.equal(matrixTokenResponse.status, 401, "Matrix SDK credentials cannot grant domain authority");
    const owner = await invoke("me", undefined, "GET");
    assert.equal(owner.subject, input.masUser, "real OAuth introspection selects the signed-in human");
    const assistant = await invoke("assistant", {});
    const sibling = await invoke("agents", { requestId: randomUUID(), displayName: "Live lock sibling" });
    console.log(`LIVE_MAS_LOCK_USERS ${JSON.stringify([assistant.matrixUser, sibling.matrixUser].map(user => user.slice(1).split(":")[0]))}`);
    const executor = randomUUID(), siblingExecutor = randomUUID();
    await invoke("executor", { executorId: executor });
    await invoke("executor", { executorId: siblingExecutor, agentPrincipal: sibling.principal });
    const first = await invoke("lease", { operation: "acquire", executorId: executor, protocol: 2 });
    assert.equal(first.held, true);
    const row = (await db.query("select mas_user from atum.matrix_agents where owner=$1 and principal=$2", [owner.principal, assistant.agentPrincipal])).rows[0];
    assert.equal(await mas.userStatus({ issuer: proof.mas, masUser: row.mas_user }), "active");

    // The next real status read observes MAS's committed lock, then the actual
    // service-only suspension RPC commits 0153's withdrawal and lease release.
    await change(row.mas_user, "lock");
    await invoke("lease", { operation: "acquire", executorId: executor, protocol: 2 }, "POST", 403);
    assert.equal(await state(assistant.agentPrincipal), "suspended");
    assert.equal(await state(owner.principal), "active");
    assert.equal(await state(sibling.principal), "active");
    assert.equal((await db.query("select state from atum.matrix_executors where id=$1", [executor])).rows[0].state, "revoking");
    assert.equal((await db.query("select count(*)::int as n from atum_private.matrix_executor_leases where agent=$1", [assistant.agentPrincipal])).rows[0].n, 0);
    const siblingLease = await invoke("lease", { operation: "acquire", executorId: siblingExecutor, protocol: 2 });
    assert.equal(siblingLease.held, true);

    await change(row.mas_user, "unlock");
    assert.equal(await mas.userStatus({ issuer: proof.mas, masUser: row.mas_user }), "active");
    await invoke("executor", { executorId: executor }, "POST", 403);
    assert.equal(await state(assistant.agentPrincipal), "suspended", "MAS unlock does not restore domain authority");
    await db.query("update atum.principals set state='active' where id=$1", [assistant.agentPrincipal]);
    await invoke("lease", { operation: "acquire", executorId: executor, protocol: 2 }, "POST", 403);

    // A deliberate fresh enrollment after explicit domain restore is different
    // from reviving an already withdrawn executor.
    const replacement = randomUUID();
    await invoke("executor", { executorId: replacement });
    assert.equal((await invoke("lease", { operation: "acquire", executorId: replacement, protocol: 2 })).held, true);
    await change(row.mas_user, "deactivate");
    await invoke("agent-identity", { executorId: replacement }, "POST", 403);
    assert.equal(await state(assistant.agentPrincipal), "suspended");
    assert.equal(await state(sibling.principal), "active");

    // Operator status transport is unavailable, but ordinary human introspection
    // still works. Cleanup must never depend on that additional status endpoint.
    const brokenStatus = masAuthority({ ...config, adminBaseUrl: "http://127.0.0.1:1/" });
    const cleanup = matrixDomainHandler(config, brokenStatus, rpc, undefined, undefined, undefined, undefined, () => {});
    const withdrawnRelease = await cleanup(request({ operation: "release", executorId: replacement }), "lease");
    assert.equal(withdrawnRelease.status, 403, "withdrawn executors remain denied; their lease is already gone");
    const released = await cleanup(request({ operation: "release", executorId: siblingExecutor,
      protocol: 2, leaseToken: siblingLease.leaseToken }), "lease");
    assert.equal(released.status, 200);
    assert.equal((await db.query("select count(*)::int as n from atum_private.matrix_executor_leases where executor=$1", [siblingExecutor])).rows[0].n, 0);
    await invoke("executor", { executorId: replacement }, "DELETE", 204);
    console.log("LIVE_MAS_LOCK_PROOF_OK realOAuth=true realStatus=true serviceRole=true committedWithdrawal=true siblingIsolation=true unlockNonRevival=true deactivation=true cleanup=true");
  } finally { await db.end(); }
}, 60_000);
