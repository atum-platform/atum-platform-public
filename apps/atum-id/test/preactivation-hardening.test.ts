import assert from "node:assert/strict";
import { execFile, execFileSync, spawnSync } from "node:child_process";
import { promisify } from "node:util";
import { generateKeyPairSync, randomBytes, randomUUID } from "node:crypto";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, request as httpsRequest } from "node:https";
import type { IncomingMessage } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { describe, it } from "node:test";
import type { JWK } from "jose";
import {
  FixtureAuthority,
  ISSUER,
  MAS_ISSUER,
  MemoryVault,
  PostgresAuthority,
  createAtumIdApp,
  metadataDigest,
  now,
  random,
  resolveAtumIdEnabled,
  resolveClientIp,
  startVaultPurgeLoop,
  verifyStartupClientParity,
  type StaticClient,
  type TrustedProxyConfig,
} from "../dist/index.js";
import { resolveServerConfig, startAtumIdServer } from "../dist/server.js";
import { localTls } from "../dist/harness/tls.js";

const REPO_ROOT = resolve(import.meta.dirname, "../../..");
const GENERATE_KEYS_SCRIPT = join(REPO_ROOT, "deploy/atum-id/generate-keys.mjs");
const PURGE_SCRIPT = join(REPO_ROOT, "apps/atum-id/dist/purge.js");
const HEALTHCHECK_SCRIPT = join(REPO_ROOT, "apps/atum-id/dist/healthcheck.js");
const VECTORS_PATH = join(REPO_ROOT, "spec/atum-id/v1/vectors.json");

function makeEs256Key(kid: string) {
  const pair = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const pub = { ...pair.publicKey.export({ format: "jwk" }), kid, use: "sig", alg: "ES256" } as JWK;
  const priv = { ...pub, ...pair.privateKey.export({ format: "jwk" }) } as JWK;
  return { pub, priv };
}

function makeClient(name: string, status: StaticClient["status"] = "live"): StaticClient {
  const key = makeEs256Key(`${name}-2027-01`);
  const reg = {
    client_id: `${name}-web`,
    app_id: randomUUID(),
    version: randomUUID(),
    redirect_uri: `https://${name}.example/auth/atum/callback`,
    jwks: { keys: [key.pub] },
  };
  return { ...reg, status, metadata_sha256: metadataDigest(reg) };
}

function makeLocalMas(issuer = "https://127.0.0.1:9443/") {
  return {
    issuer,
    clientId: "test-mas-client",
    secret: random(),
    alg: "ES256" as const,
    authorization_endpoint: `${issuer}authorize`,
    token_endpoint: `${issuer}oauth2/token`,
    jwks_uri: `${issuer}oauth2/keys.json`,
    revocation_endpoint: `${issuer}oauth2/revoke`,
  };
}

function httpsSend(
  origin: string,
  ca: Buffer,
  path: string,
  options: { method?: string; headers?: Record<string, string | string[]>; body?: string } = {},
): Promise<{ status: number; headers: Record<string, string | string[] | undefined>; body: string }> {
  const url = new URL(path, origin);
  return new Promise((resolvePromise, rejectPromise) => {
    const req = httpsRequest(
      url,
      {
        ca,
        method: options.method ?? "GET",
        headers: options.headers,
      },
      (res) => {
        let body = "";
        res.setEncoding("utf8");
        res.on("data", (chunk) => {
          body += chunk;
        });
        res.on("end", () => {
          resolvePromise({ status: res.statusCode ?? 0, headers: res.headers, body });
        });
      },
    );
    req.on("error", rejectPromise);
    req.end(options.body);
  });
}

function writePrivateJson(dir: string, name: string, value: unknown): string {
  const filePath = join(dir, name);
  writeFileSync(filePath, JSON.stringify(value, null, 2) + "\n", { mode: 0o600 });
  chmodSync(filePath, 0o600);
  return filePath;
}

function writePrivateText(dir: string, name: string, value: string | Buffer): string {
  const filePath = join(dir, name);
  writeFileSync(filePath, value, { mode: 0o600 });
  chmodSync(filePath, 0o600);
  return filePath;
}

describe("PA-1 RES-01 — ATUM_ID_ENABLED kill switch, startup parity & production issuer guards", () => {
  it("resolveAtumIdEnabled fails closed and ATUM_ID_ENABLED=false always overrides config.enabled=true", () => {
    assert.equal(resolveAtumIdEnabled(undefined, undefined), false);
    assert.equal(resolveAtumIdEnabled(false, undefined), false);
    assert.equal(resolveAtumIdEnabled(true, undefined), true);
    assert.equal(resolveAtumIdEnabled(true, "false"), false);
    assert.equal(resolveAtumIdEnabled(false, "false"), false);
    assert.equal(resolveAtumIdEnabled(undefined, "false"), false);
    assert.equal(resolveAtumIdEnabled(undefined, "true"), true);
    assert.equal(resolveAtumIdEnabled(true, "true"), true);
    assert.equal(resolveAtumIdEnabled(false, "true"), false);
    assert.equal(resolveAtumIdEnabled(true, "yes"), false);
    assert.equal(resolveAtumIdEnabled(true, "1"), false);
    assert.equal(resolveAtumIdEnabled(true, ""), false);
  });

  it("applies the kill switch and real authority requirement to the exported request handler", async (t) => {
    const tls = localTls();
    const server = createServer(tls);
    await new Promise<void>((res) => server.listen(0, "127.0.0.1", res));
    t.after(() => new Promise<void>((res) => server.close(() => res())));
    const issuer = `https://127.0.0.1:${(server.address() as AddressInfo).port}/`;
    const client = makeClient("moon");
    const options = {
      issuer, clients: [client], mas: makeLocalMas(), signingKeys: [makeEs256Key("op-direct").priv],
      cookieKeys: [random()], vault: new MemoryVault(randomBytes(32)), authority: new FixtureAuthority([client]),
    };
    for (const handler of [
      createAtumIdApp(options, {}),
      createAtumIdApp({ ...options, enabled: true }, { ATUM_ID_ENABLED: "false" }),
    ]) {
      server.on("request", handler);
      assert.equal((await httpsSend(issuer, tls.cert, "/token", { method: "POST" })).status, 503);
      server.off("request", handler);
    }

    const prod = { ...options, issuer: ISSUER, mas: makeLocalMas(MAS_ISSUER), enabled: true };
    const optIn = { ATUM_ID_ALLOW_PRODUCTION_ISSUER: "true" };
    assert.throws(() => createAtumIdApp(prod, optIn), /invalid_request/);
    const authority = new PostgresAuthority("postgres://atum_id_login@localhost/postgres");
    t.after(() => authority.close());
    assert.throws(() => createAtumIdApp({ ...prod, authority }, {}), /invalid_request/);
    assert.doesNotThrow(() => createAtumIdApp({ ...prod, authority }, optIn));
  });

  it("ATUM_ID_ENABLED=false returns 200 { ok: true, enabled: false } on /healthz, passes healthcheck.js, and fails closed (503, no-store, zero writes) on all active endpoints", async (t) => {
    const tmp = mkdtempSync(join(tmpdir(), "atum-id-res01-"));
    t.after(() => rmSync(tmp, { recursive: true, force: true }));

    const tls = localTls();
    const keyPath = writePrivateText(tmp, "server.key", tls.key);
    const certPath = writePrivateText(tmp, "server.crt", tls.cert);
    const opKey = makeEs256Key("op-killswitch-1");
    const client = makeClient("moon", "live");
    const storageKey = randomBytes(32).toString("base64url");
    const cookieKeys = [random()];
    const mas = makeLocalMas();

    // Reserve an ephemeral port so issuer and listen port match cleanly.
    const probe = createServer(tls);
    await new Promise<void>((res) => probe.listen(0, "127.0.0.1", res));
    const port = (probe.address() as AddressInfo).port;
    await new Promise<void>((res) => probe.close(() => res()));

    const issuer = `https://127.0.0.1:${port}/`;
    const configPath = writePrivateJson(tmp, "atum-id.json", {
      issuer,
      enabled: true, // Intentionally true in file; ATUM_ID_ENABLED=false MUST override!
      clients: [client],
      mas: { ...mas, secret: undefined },
    });
    const jwksPath = writePrivateJson(tmp, "jwks.private.json", { keys: [opKey.priv] });
    const cookiePath = writePrivateJson(tmp, "cookie-keys.json", cookieKeys);
    const masSecretPath = writePrivateText(tmp, "mas-client-secret", mas.secret);
    const encKeyPath = writePrivateText(tmp, "adapter-encryption-key", storageKey);

    const authority = new FixtureAuthority(structuredClone([client]));
    const vault = new MemoryVault(Buffer.from(storageKey, "base64url"));
    let masCalls = 0;
    const countingMas = {
      ...mas,
      async fetch() {
        masCalls++;
        throw new Error("MAS must never be called while disabled");
      },
    };
    writePrivateJson(tmp, "atum-id.json", {
      issuer,
      enabled: true,
      clients: [client],
      mas: { ...countingMas, fetch: undefined, secret: undefined },
    });

    const env: NodeJS.ProcessEnv = {
      ATUM_ID_CONFIG_FILE: configPath,
      ATUM_ID_TLS_KEY_FILE: keyPath,
      ATUM_ID_TLS_CERT_FILE: certPath,
      ATUM_ID_JWKS_PRIVATE_FILE: jwksPath,
      ATUM_ID_COOKIE_KEYS_FILE: cookiePath,
      ATUM_ID_MAS_CLIENT_SECRET_FILE: masSecretPath,
      ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE: encKeyPath,
      ATUM_ID_PORT: String(port),
      ATUM_ID_BIND_HOST: "127.0.0.1",
      ATUM_ID_ENABLED: "false",
    };

    const running = await startAtumIdServer(env, { authority, vault });
    t.after(() => running.close());
    assert.equal(running.enabled, false);

    // 1. /healthz returns 200 { ok: true, enabled: false } with Cache-Control: no-store
    const health = await httpsSend(issuer, tls.cert, "/healthz");
    assert.equal(health.status, 200);
    assert.equal(health.headers["cache-control"], "no-store");
    assert.deepEqual(JSON.parse(health.body), { ok: true, enabled: false });

    // 2. dist/healthcheck.js exits 0 against the disabled HTTPS server (async so server event loop stays live)
    await promisify(execFile)(process.execPath, [HEALTHCHECK_SCRIPT], {
      env: { ...process.env, ...env },
      encoding: "utf8",
    });

    // 3. Discovery and JWKS remain read-only accessible for R1 dark verification
    const disc = await httpsSend(issuer, tls.cert, "/.well-known/openid-configuration");
    assert.equal(disc.status, 200);
    assert.equal(JSON.parse(disc.body).issuer, issuer);
    const jwksRes = await httpsSend(issuer, tls.cert, "/jwks");
    assert.equal(jwksRes.status, 200);
    assert.equal(JSON.parse(jwksRes.body).keys[0].kid, opKey.pub.kid);

    // 4. All active protocol endpoints fail closed with 503 + Cache-Control: no-store + Retry-After
    const uid = random();
    const disabledEndpoints: Array<{ method: string; path: string; body?: string }> = [
      { method: "GET", path: `/authorize?client_id=${client.client_id}&redirect_uri=${encodeURIComponent(client.redirect_uri)}&response_type=code&scope=openid&state=${random()}&nonce=${random()}&code_challenge=${random()}&code_challenge_method=S256` },
      { method: "GET", path: `/authorize/${uid}` },
      { method: "GET", path: "/authorize/expired" },
      { method: "POST", path: "/token", body: "grant_type=authorization_code&code=abc" },
      { method: "GET", path: `/interaction/${uid}` },
      { method: "GET", path: `/interaction/${uid}/consent` },
      { method: "POST", path: `/interaction/${uid}/decision`, body: "decision=approve" },
      { method: "GET", path: `/upstream/callback?code=abc&state=${random()}` },
      { method: "POST", path: "/link/complete", body: "claim_id=00000000-0000-4000-8000-000000000001" },
      { method: "POST", path: "/link/status", body: "claim_id=00000000-0000-4000-8000-000000000001" },
    ];
    for (const ep of disabledEndpoints) {
      const res = await httpsSend(issuer, tls.cert, ep.path, {
        method: ep.method,
        headers: ep.body ? { "content-type": "application/x-www-form-urlencoded" } : undefined,
        body: ep.body,
      });
      assert.equal(res.status, 503, `${ep.method} ${ep.path} expected 503, got ${res.status}`);
      assert.equal(res.headers["cache-control"], "no-store", `${ep.path} missing no-store`);
      assert.equal(res.headers["retry-after"], "5", `${ep.path} missing retry-after`);
      assert.equal(res.headers["set-cookie"], undefined, `${ep.path} must not set cookies`);
    }

    // 5. Forbidden endpoints still return 404
    for (const forbidden of ["/userinfo", "/register", "/logout"]) {
      const res = await httpsSend(issuer, tls.cert, forbidden);
      assert.equal(res.status, 404, `${forbidden} expected 404`);
      assert.equal(res.headers["cache-control"], "no-store");
    }

    // 6. Zero authority/MAS mutations
    assert.equal(authority.grants.size, 0);
    assert.equal(authority.decisions.length, 0);
    assert.equal(authority.outbox.size, 0);
    assert.equal(masCalls, 0);
  });

  it("refuses startup when client state or metadata_sha256 drifts from authority.clientStates()", async (t) => {
    const tmp = mkdtempSync(join(tmpdir(), "atum-id-parity-"));
    t.after(() => rmSync(tmp, { recursive: true, force: true }));

    const tls = localTls();
    const keyPath = writePrivateText(tmp, "server.key", tls.key);
    const certPath = writePrivateText(tmp, "server.crt", tls.cert);
    const opKey = makeEs256Key("op-parity-1");
    const client = makeClient("moon", "live");
    const extraClient = makeClient("orbit", "live");
    const storageKey = randomBytes(32).toString("base64url");
    const mas = makeLocalMas();

    const issuer = "https://127.0.0.1:0/";
    const configPath = writePrivateJson(tmp, "atum-id.json", {
      issuer,
      enabled: true,
      clients: [client],
      signingKeys: [opKey.priv],
      cookieKeys: [random()],
      storageKey,
      mas,
    });
    const env: NodeJS.ProcessEnv = {
      ATUM_ID_CONFIG_FILE: configPath,
      ATUM_ID_TLS_KEY_FILE: keyPath,
      ATUM_ID_TLS_CERT_FILE: certPath,
      ATUM_ID_PORT: "0",
      ATUM_ID_BIND_HOST: "127.0.0.1",
      ATUM_ID_ENABLED: "true",
    };

    // Status drift (config live vs authority dark)
    const statusDriftAuthority = new FixtureAuthority([{ ...client, status: "dark" }]);
    await assert.rejects(
      startAtumIdServer(env, { authority: statusDriftAuthority, verifyParity: true }),
      /invalid_request/,
    );

    await assert.rejects(
      startAtumIdServer({ ...env, ATUM_ID_ENABLED: "false" }, {
        authority: new FixtureAuthority([{ ...client, app_id: randomUUID() }]), verifyParity: true,
      }),
      /invalid_request/,
    );

    // Metadata digest drift
    const digestDriftAuthority = new FixtureAuthority([
      { ...client, metadata_sha256: "0".repeat(64) },
    ]);
    await assert.rejects(
      startAtumIdServer(env, { authority: digestDriftAuthority, verifyParity: true }),
      /invalid_request/,
    );

    // Missing client in authority
    const missingClientAuthority = new FixtureAuthority([]);
    await assert.rejects(
      startAtumIdServer(env, { authority: missingClientAuthority, verifyParity: true }),
      /invalid_request/,
    );

    // Unexpected active client in authority not listed in config
    const extraActiveAuthority = new FixtureAuthority([client, extraClient]);
    await assert.rejects(
      startAtumIdServer(env, { authority: extraActiveAuthority, verifyParity: true }),
      /invalid_request/,
    );

    // Exact parity succeeds cleanly
    const matchingAuthority = new FixtureAuthority([client]);
    const running = await startAtumIdServer(env, { authority: matchingAuthority, verifyParity: true });
    await running.close();

    // Direct helper check: dark DB row not in config is allowed while active DB row is refused
    verifyStartupClientParity([], [{ ...client, status: "dark" }]);
    assert.throws(() => verifyStartupClientParity([], [{ ...client, status: "cohort" }]));
  });

  it("retains production issuer active-client guard unless ATUM_ID_ALLOW_PRODUCTION_ISSUER=true AND Postgres authority URL are both set", (t) => {
    const tmp = mkdtempSync(join(tmpdir(), "atum-id-prodguard-"));
    t.after(() => rmSync(tmp, { recursive: true, force: true }));

    const opKey = makeEs256Key("op-prod-1");
    const activeClient = makeClient("moon", "cohort");
    const darkClient = makeClient("moon", "dark");
    const storageKey = randomBytes(32).toString("base64url");
    const prodMas = makeLocalMas(MAS_ISSUER);

    const activeConfigPath = writePrivateJson(tmp, "active.json", {
      issuer: ISSUER,
      clients: [activeClient],
      signingKeys: [opKey.priv],
      cookieKeys: [random()],
      storageKey,
      mas: prodMas,
    });
    const darkConfigPath = writePrivateJson(tmp, "dark.json", {
      issuer: ISSUER,
      clients: [darkClient],
      signingKeys: [opKey.priv],
      cookieKeys: [random()],
      storageKey,
      mas: prodMas,
    });

    // 1. Active client on production issuer WITHOUT opt-in -> refused
    assert.throws(() =>
      resolveServerConfig({
        ATUM_ID_CONFIG_FILE: activeConfigPath,
        ATUM_ID_DATABASE_URL: "postgresql://atum_id_login:pw@db.example:5432/postgres",
      }),
    );

    // 2. Active client on production issuer WITH opt-in but WITHOUT Postgres URL -> refused
    assert.throws(() =>
      resolveServerConfig({
        ATUM_ID_CONFIG_FILE: activeConfigPath,
        ATUM_ID_ALLOW_PRODUCTION_ISSUER: "true",
      }),
    );

    // 3. Active client on production issuer WITH BOTH opt-in AND Postgres URL -> accepted
    const allowed = resolveServerConfig({
      ATUM_ID_CONFIG_FILE: activeConfigPath,
      ATUM_ID_ALLOW_PRODUCTION_ISSUER: "true",
      ATUM_ID_DATABASE_URL: "postgresql://atum_id_login:pw@db.example:5432/postgres",
      ATUM_ID_ENABLED: "false",
    });
    assert.equal(allowed.issuer, ISSUER);
    assert.equal(allowed.enabled, false);

    // 4. Dark client on production issuer without opt-in -> accepted (dark deployment)
    const dark = resolveServerConfig({
      ATUM_ID_CONFIG_FILE: darkConfigPath,
      ATUM_ID_ENABLED: "false",
    });
    assert.equal(dark.issuer, ISSUER);
    assert.equal(dark.enabled, false);

    // 5. World-readable config file (0644) -> refused
    chmodSync(darkConfigPath, 0o644);
    assert.throws(() =>
      resolveServerConfig({
        ATUM_ID_CONFIG_FILE: darkConfigPath,
      }),
    );
  });
});

describe("PA-1 RES-02 — Fail-closed trusted Cloudflare Tunnel client-IP extraction", () => {
  function fakeReq(
    remoteAddress: string,
    headers: Record<string, string | string[]>,
  ): IncomingMessage {
    const distinct: Record<string, string[]> = {};
    const flat: Record<string, string> = {};
    for (const [k, v] of Object.entries(headers)) {
      const lower = k.toLowerCase();
      distinct[lower] = Array.isArray(v) ? v : [v];
      flat[lower] = Array.isArray(v) ? v.join(", ") : v;
    }
    return {
      socket: { remoteAddress },
      headers: flat,
      headersDistinct: distinct,
    } as unknown as IncomingMessage;
  }

  it("extracts CF-Connecting-IP only when enabled, peer is in trustedPeerIps, and header is a single valid IP literal", () => {
    const enabledCfg: TrustedProxyConfig = {
      enabled: true,
      header: "cf-connecting-ip",
      trustedPeerIps: ["127.0.0.1", "172.18.0.5"],
    };
    const disabledCfg: TrustedProxyConfig = {
      enabled: false,
      header: "cf-connecting-ip",
      trustedPeerIps: ["127.0.0.1"],
    };

    // Default (undefined) and disabled ignore headers
    assert.equal(
      resolveClientIp(fakeReq("127.0.0.1", { "cf-connecting-ip": "198.51.100.7", "x-forwarded-for": "203.0.113.1" })),
      "127.0.0.1",
    );
    assert.equal(
      resolveClientIp(fakeReq("127.0.0.1", { "cf-connecting-ip": "198.51.100.7" }), disabledCfg),
      "127.0.0.1",
    );

    // Trusted peer + valid IPv4 & IPv6 literals -> accepted
    assert.equal(
      resolveClientIp(fakeReq("127.0.0.1", { "cf-connecting-ip": "198.51.100.7" }), enabledCfg),
      "198.51.100.7",
    );
    assert.equal(
      resolveClientIp(fakeReq("::ffff:172.18.0.5", { "cf-connecting-ip": "2001:DB8::1" }), enabledCfg),
      "2001:db8::1",
    );

    // Untrusted peer -> ignored even with valid CF-Connecting-IP
    assert.equal(
      resolveClientIp(fakeReq("10.0.0.99", { "cf-connecting-ip": "198.51.100.7" }), enabledCfg),
      "10.0.0.99",
    );

    // Spoofed X-Forwarded-For alone -> always ignored
    assert.equal(
      resolveClientIp(fakeReq("127.0.0.1", { "x-forwarded-for": "203.0.113.9" }), enabledCfg),
      "127.0.0.1",
    );

    // Malformed / duplicate CF-Connecting-IP -> falls back to socket.remoteAddress
    for (const bad of [
      "198.51.100.7, 198.51.100.8",
      "198.51.100.7:443",
      "not-an-ip",
      "fe80::1%eth0",
      "",
    ]) {
      assert.equal(
        resolveClientIp(fakeReq("127.0.0.1", { "cf-connecting-ip": bad }), enabledCfg),
        "127.0.0.1",
        `bad CF-Connecting-IP "${bad}" must fall back to socket.remoteAddress`,
      );
    }
    assert.equal(
      resolveClientIp(
        fakeReq("127.0.0.1", { "cf-connecting-ip": ["198.51.100.7", "198.51.100.8"] }),
        enabledCfg,
      ),
      "127.0.0.1",
    );
  });

  it("rejects invalid trustedProxy configs (empty trustedPeerIps when enabled, non-IP peers, wrong header)", () => {
    const client = makeClient("moon", "live");
    const opKey = makeEs256Key("op-proxy-val");
    const base = {
      issuer: "https://127.0.0.1:8443/",
      clients: [client],
      signingKeys: [opKey.priv],
      cookieKeys: [random()],
      mas: makeLocalMas(),
      vault: new MemoryVault(randomBytes(32)),
      authority: new FixtureAuthority([client]),
    };

    assert.throws(() =>
      createAtumIdApp({
        ...base,
        trustedProxy: { enabled: true, header: "cf-connecting-ip", trustedPeerIps: [] },
      }),
    );
    assert.throws(() =>
      createAtumIdApp({
        ...base,
        trustedProxy: { enabled: true, header: "cf-connecting-ip", trustedPeerIps: ["not-an-ip"] },
      }),
    );
    assert.throws(() =>
      createAtumIdApp({
        ...base,
        trustedProxy: {
          enabled: true,
          header: "x-forwarded-for" as "cf-connecting-ip",
          trustedPeerIps: ["127.0.0.1"],
        },
      }),
    );
  });

  it("buckets /token rate limits per verified CF-Connecting-IP when trusted, and refuses spoofed headers when disabled or untrusted", async (t) => {
    const tls = localTls();
    const client = makeClient("moon", "live");
    const opKey = makeEs256Key("op-proxy-e2e");

    async function launchWithProxy(trustedProxy?: TrustedProxyConfig) {
      const server = createServer(tls);
      await new Promise<void>((res) => server.listen(0, "127.0.0.1", res));
      t.after(() => new Promise<void>((res) => { server.closeAllConnections(); server.close(() => res()); }));
      const port = (server.address() as AddressInfo).port;
      const issuer = `https://127.0.0.1:${port}/`;
      const app = createAtumIdApp({
        enabled: true,
        issuer,
        clients: [client],
        signingKeys: [opKey.priv],
        cookieKeys: [random()],
        mas: makeLocalMas(),
        vault: new MemoryVault(randomBytes(32)),
        authority: new FixtureAuthority([client]),
        trustedProxy,
      });
      server.on("request", app);
      return issuer;
    }

    async function postBadToken(origin: string, headers: Record<string, string>) {
      return httpsSend(origin, tls.cert, "/token", {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded", ...headers },
        body: `grant_type=authorization_code&code=bad&client_id=${client.client_id}`,
      });
    }

    // Case A: Trusted peer 127.0.0.1 enabled -> Client A gets 429, Client B stays unblocked (400/401)
    const trustedOrigin = await launchWithProxy({
      enabled: true,
      header: "cf-connecting-ip",
      trustedPeerIps: ["127.0.0.1"],
    });
    for (let i = 0; i < 30; i++) {
      const r = await postBadToken(trustedOrigin, { "cf-connecting-ip": "198.51.100.10" });
      assert.notEqual(r.status, 429);
    }
    const blockedA = await postBadToken(trustedOrigin, { "cf-connecting-ip": "198.51.100.10" });
    assert.equal(blockedA.status, 429);
    const allowedB = await postBadToken(trustedOrigin, { "cf-connecting-ip": "198.51.100.20" });
    assert.notEqual(allowedB.status, 429, "distinct verified client IP must have its own bucket");

    // Malformed CF-Connecting-IP and spoofed X-Forwarded-For collapse to 127.0.0.1 bucket and hit 429
    let malformedHit429 = false;
    for (let i = 0; i < 35; i++) {
      const r = await postBadToken(trustedOrigin, {
        "cf-connecting-ip": `198.51.100.${i}, 1.2.3.4`,
        "x-forwarded-for": `203.0.113.${i + 1}`,
      });
      if (r.status === 429) {
        malformedHit429 = true;
        break;
      }
    }
    assert.equal(malformedHit429, true, "malformed CF-Connecting-IP must collapse to peer IP");

    // Case B: Enabled but peer 127.0.0.1 is NOT in trustedPeerIps -> rotating CF-Connecting-IP still hits 429
    const untrustedOrigin = await launchWithProxy({
      enabled: true,
      header: "cf-connecting-ip",
      trustedPeerIps: ["10.255.255.99"],
    });
    let untrustedHit429 = false;
    for (let i = 0; i < 35; i++) {
      const r = await postBadToken(untrustedOrigin, { "cf-connecting-ip": `198.51.100.${i + 1}` });
      if (r.status === 429) {
        untrustedHit429 = true;
        break;
      }
    }
    assert.equal(untrustedHit429, true, "untrusted peer must ignore CF-Connecting-IP");

    // Case C: Disabled default -> rotating CF-Connecting-IP and X-Forwarded-For still hit 429
    const defaultOrigin = await launchWithProxy(undefined);
    let defaultHit429 = false;
    for (let i = 0; i < 35; i++) {
      const r = await postBadToken(defaultOrigin, {
        "cf-connecting-ip": `198.51.100.${i + 1}`,
        "x-forwarded-for": `203.0.113.${i + 1}`,
      });
      if (r.status === 429) {
        defaultHit429 = true;
        break;
      }
    }
    assert.equal(defaultHit429, true, "default disabled proxy must ignore CF-Connecting-IP and X-Forwarded-For");
  });
});

describe("PA-1 RES-03 — Periodic purge loop & one-shot purge CLI guards", () => {
  it("startVaultPurgeLoop purges expired rows without overlapping and stops cleanly", async () => {
    const vault = new MemoryVault(randomBytes(32));
    await vault.put("Screen", "short-lived", { ok: true }, now() + 1);
    let purgeCalls = 0;
    const wrapped = {
      async purge() {
        purgeCalls++;
        return vault.purge();
      },
    };
    const loop = startVaultPurgeLoop(wrapped, { intervalMs: 50 });
    await new Promise((res) => setTimeout(res, 140));
    loop.stop();
    const callsAtStop = purgeCalls;
    assert.ok(callsAtStop >= 1, "periodic purge loop should execute at least once");
    await new Promise((res) => setTimeout(res, 120));
    assert.equal(purgeCalls, callsAtStop, "stop() must prevent any further purge ticks");
  });

  it("purge.js CLI fails closed with redacted JSON on bad args or missing DB URL (zero secret leakage)", () => {
    const secret = "SUPER_SECRET_STORAGE_KEY_NEVER_PRINT_12345";
    const badArgs = spawnSync(process.execPath, [PURGE_SCRIPT, "--unknown"], {
      env: { ...process.env, ATUM_ID_DATABASE_URL: `postgres://atum_id_login:${secret}@localhost:5432/postgres` },
      encoding: "utf8",
    });
    assert.equal(badArgs.status, 1);
    assert.deepEqual(JSON.parse(badArgs.stderr), { ok: false, error: "invalid_arguments" });
    assert.equal(badArgs.stdout.includes(secret), false);
    assert.equal(badArgs.stderr.includes(secret), false);

    for (const args of [["--config", "--dry-run", "--config", "valid.json"], ["--config", "a", "--config", "b"]]) {
      const ambiguous = spawnSync(process.execPath, [PURGE_SCRIPT, ...args], { encoding: "utf8" });
      assert.equal(ambiguous.status, 1);
      assert.deepEqual(JSON.parse(ambiguous.stderr), { ok: false, error: "invalid_arguments" });
    }

    const noDb = spawnSync(process.execPath, [PURGE_SCRIPT, "--dry-run"], {
      env: { PATH: process.env.PATH },
      encoding: "utf8",
    });
    assert.equal(noDb.status, 1);
    assert.deepEqual(JSON.parse(noDb.stderr), { ok: false, error: "missing_database_url" });
  });
});

describe("PA-1 RES-10 — generate-keys.mjs metadata-digest matches frozen atum.id/1 vector byte-for-byte", () => {
  it("matches D-CM-1 in spec/atum-id/v1/vectors.json via both --file and --stdin, and rejects invalid/private inputs", (t) => {
    const tmp = mkdtempSync(join(tmpdir(), "atum-id-res10-"));
    t.after(() => rmSync(tmp, { recursive: true, force: true }));

    const vectors = JSON.parse(readFileSync(VECTORS_PATH, "utf8")) as {
      vectors: Array<{
        id: string;
        kind: string;
        metadata: Record<string, unknown>;
        derived: { canonical_json: string; sha256: string };
      }>;
    };
    const vector = vectors.vectors.find((v) => v.kind === "client_metadata_digest");
    assert.ok(vector, "expected client_metadata_digest vector in vectors.json");

    // 1. --file against exact D-CM-1 vector
    const vectorFile = join(tmp, "d-cm-1.json");
    writeFileSync(vectorFile, JSON.stringify(vector.metadata, null, 2));
    const fromFile = JSON.parse(
      execFileSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--file", vectorFile], {
        encoding: "utf8",
      }),
    );
    assert.equal(fromFile.action, "metadata-digest");
    assert.equal(fromFile.client_id, vector.metadata.client_id);
    assert.equal(fromFile.metadata_sha256, vector.derived.sha256);
    assert.equal(fromFile.canonical_json, vector.derived.canonical_json);

    // 2. --stdin against D-CM-1 vector
    const fromStdin = JSON.parse(
      execFileSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--stdin"], {
        input: JSON.stringify(vector.metadata),
        encoding: "utf8",
      }),
    );
    assert.equal(fromStdin.metadata_sha256, vector.derived.sha256);
    assert.equal(fromStdin.canonical_json, vector.derived.canonical_json);

    // 3. Registration shorthand + unsorted multi-key JWKS matches @atum/atum-id metadataDigest()
    const k1 = makeEs256Key("moon-key-b");
    const k2 = makeEs256Key("moon-key-a");
    const reg = {
      client_id: "moon-web",
      app_id: randomUUID(),
      version: randomUUID(),
      redirect_uri: "https://moon.example/auth/atum/callback",
      jwks: { keys: [k1.pub, k2.pub] },
    };
    const regOut = JSON.parse(
      execFileSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--stdin"], {
        input: JSON.stringify(reg),
        encoding: "utf8",
      }),
    );
    assert.equal(regOut.metadata_sha256, metadataDigest(reg));
    assert.deepEqual(regOut.kids, ["moon-key-a", "moon-key-b"]);

    // 4. Rejects private key scalar `d`
    const withPrivateKey = {
      ...reg,
      jwks: { keys: [k1.priv] },
    };
    const privRun = spawnSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--stdin"], {
      input: JSON.stringify(withPrivateKey),
      encoding: "utf8",
    });
    assert.equal(privRun.status, 1);
    assert.equal(privRun.stderr.includes(String(k1.priv.d)), false, "never leak private scalar");

    // 5. Rejects symlink --file
    const linkPath = join(tmp, "link.json");
    symlinkSync(vectorFile, linkPath);
    const linkRun = spawnSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--file", linkPath], {
      encoding: "utf8",
    });
    assert.equal(linkRun.status, 1);

    // 6. Rejects loopback redirect URI
    for (const invalid of [
      { ...reg, redirect_uri: "https://127.0.0.1/cb" },
      { ...reg, redirect_uri: "https://rp.localhost/cb" },
      { ...reg, redirect_uri: "https://rp.localhost./cb" },
      { ...reg, unrecognized: true },
    ]) {
      const rejected = spawnSync(process.execPath, [GENERATE_KEYS_SCRIPT, "metadata-digest", "--stdin"], {
        input: JSON.stringify(invalid),
        encoding: "utf8",
      });
      assert.equal(rejected.status, 1);
    }
  });
});

describe("PA-1 RES-01 — deploy/atum-id Compose, .env.example, Dockerfile & cloudflared consistency", () => {
  it("verifies ports, HTTPS/TLS, healthcheck, ATUM_ID_CONFIG_FILE, ATUM_ID_ENABLED, mounts, and cloudflared originRequest agree end-to-end", () => {
    const dockerfile = readFileSync(join(REPO_ROOT, "apps/atum-id/Dockerfile"), "utf8");
    const compose = readFileSync(join(REPO_ROOT, "deploy/atum-id/compose.yaml"), "utf8");
    const envExample = readFileSync(join(REPO_ROOT, "deploy/atum-id/.env.example"), "utf8");
    const cloudflared = readFileSync(join(REPO_ROOT, "deploy/atum-id/cloudflared.yaml.example"), "utf8");

    const envMap = new Map<string, string>();
    for (const line of envExample.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      const eq = trimmed.indexOf("=");
      assert.ok(eq > 0, `malformed .env.example line: ${line}`);
      envMap.set(trimmed.slice(0, eq), trimmed.slice(eq + 1));
    }

    // Port & scheme parity: HTTPS 8443 everywhere
    assert.equal(envMap.get("ATUM_ID_PORT"), "8443");
    assert.match(dockerfile, /^EXPOSE 8443$/m);
    assert.match(compose, /127\.0\.0\.1:21895:8443/);
    assert.match(cloudflared, /service:\s*https:\/\/atum-id:8443/);
    assert.doesNotMatch(compose, /:3010/);
    assert.doesNotMatch(cloudflared, /http:\/\/atum-id/);

    // Healthcheck parity: node dist/healthcheck.js in both Dockerfile and compose.yaml
    assert.match(dockerfile, /CMD \["node","dist\/healthcheck\.js"\]/);
    assert.match(compose, /test:\s*\[CMD,\s*node,\s*dist\/healthcheck\.js\]/);
    assert.doesNotMatch(compose, /fetch\('http:\/\//);

    // Fail-closed defaults in .env.example
    assert.equal(envMap.get("ATUM_ID_ENABLED"), "false");
    assert.equal(envMap.get("ATUM_ID_ALLOW_PRODUCTION_ISSUER"), "false");
    assert.equal(envMap.get("ATUM_ID_TRUSTED_PROXY_ENABLED"), "false");
    assert.equal(envMap.get("ATUM_ID_TRUSTED_PROXY_HEADER"), "cf-connecting-ip");
    assert.equal(envMap.get("ATUM_ID_DATABASE_ROLE"), "atum_id_provider");

    // Mounted read-only config/keys/secrets/tls paths align between .env.example and compose.yaml
    const expectedMountPrefixes = [
      "/run/atum-id/config/",
      "/run/atum-id/keys/",
      "/run/atum-id/secrets/",
      "/run/atum-id/tls/",
    ];
    for (const prefix of expectedMountPrefixes) {
      const mountTarget = prefix.slice(0, -1);
      assert.ok(
        compose.includes(`:${mountTarget}:ro`),
        `compose.yaml missing read-only mount for ${mountTarget}`,
      );
    }
    for (const key of [
      "ATUM_ID_CONFIG_FILE",
      "ATUM_ID_TLS_KEY_FILE",
      "ATUM_ID_TLS_CERT_FILE",
      "ATUM_ID_TLS_CA_FILE",
      "ATUM_ID_JWKS_PRIVATE_FILE",
      "ATUM_ID_COOKIE_KEYS_FILE",
      "ATUM_ID_MAS_CLIENT_SECRET_FILE",
      "ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE",
      "ATUM_ID_DATABASE_SSL_CA_FILE",
    ]) {
      const val = envMap.get(key);
      assert.ok(val && expectedMountPrefixes.some((p) => val.startsWith(p)), `${key} must point inside a mounted /run/atum-id/* directory`);
    }

    // Cloudflared dark connector profile + verified TLS with local CA pin
    assert.match(compose, /profiles:\s*\[connector\]/);
    assert.match(compose, /cloudflared:\s*\n[\s\S]*user: '1000:1000'/);
    assert.ok(compose.includes("/tls/ca.pem:/etc/cloudflared/origin-ca.pem:ro"));
    assert.match(cloudflared, /caPool:\s*\/etc\/cloudflared\/origin-ca\.pem/);
    assert.match(cloudflared, /originServerName:\s*id\.atumplatform\.com/);
    assert.match(cloudflared, /httpHostHeader:\s*id\.atumplatform\.com/);
    assert.match(cloudflared, /noTLSVerify:\s*false/);
    assert.match(cloudflared, /http_status:404/);
  });
});
