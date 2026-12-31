import { execFileSync } from "node:child_process";
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  randomBytes,
  randomUUID,
  sign,
  verify,
} from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { createServer as createHttpsServer, request as httpsRequest } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import { getCACertificates, setDefaultCACertificates } from "node:tls";
import { pathToFileURL } from "node:url";

import { startMoonPg17, startPlatformPg17 } from "./pg-clusters.mjs";

const ED25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

export function sha256Hex(value) {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

function generateEs256Jwk(kid) {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const pub = publicKey.export({ format: "jwk" });
  const priv = privateKey.export({ format: "jwk" });
  const publicJwk = {
    kty: "EC",
    crv: "P-256",
    x: pub.x,
    y: pub.y,
    kid,
    alg: "ES256",
    use: "sig",
  };
  const privateJwk = {
    ...publicJwk,
    d: priv.d,
  };
  return { publicJwk, privateJwk };
}

function generateEd25519Key(kid) {
  const seed = randomBytes(32);
  const seedB64u = seed.toString("base64url");
  const privateKey = createPrivateKey({
    key: Buffer.concat([ED25519_PKCS8_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
  const publicKeyObj = createPublicKey(privateKey);
  const publicDer = publicKeyObj.export({ format: "der", type: "spki" });
  const publicKeyB64u = publicDer.subarray(-32).toString("base64url");
  return {
    kid,
    seedB64u,
    privateKey,
    publicKeyObj,
    publicKeyB64u,
  };
}

function generateLocalSeamTls() {
  const key = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({
    format: "pem",
    type: "pkcs8",
  });
  const dir = mkdtempSync(join(tmpdir(), "atum-seam-tls-"));
  const keyFile = join(dir, "key.pem");
  try {
    writeFileSync(keyFile, key, { flag: "wx", mode: 0o600 });
    const cert = execFileSync(process.env.OPENSSL ?? "openssl", [
      "req",
      "-new",
      "-x509",
      "-days",
      "1",
      "-key",
      keyFile,
      "-subj",
      "/CN=id.atumplatform.com",
      "-addext",
      "subjectAltName=DNS:id.atumplatform.com,DNS:auth.atumplatform.com,DNS:api.atumplatform.com,DNS:moon.example,DNS:localhost,IP:127.0.0.1",
    ]);
    return { key, cert };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function readIncomingBody(req) {
  const chunks = [];
  for await (const chunk of req) {
    chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
  }
  return Buffer.concat(chunks).toString("utf8");
}

function sendJson(res, status, body, headers = {}) {
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "referrer-policy": "no-referrer",
    ...headers,
  });
  res.end(JSON.stringify(body));
}

function claimRequestDigest(operation, fields) {
  const canonical = Object.keys(fields)
    .sort()
    .map((key) => `${key} ${String(fields[key])}`)
    .join("");
  return sha256Hex(`atum.claims/1 ${operation} ${canonical}`);
}

function launchRequestDigest(operation, fields) {
  const canonical = Object.keys(fields)
    .sort()
    .map((key) => `${key} ${String(fields[key])}`)
    .join("");
  return sha256Hex(`atum.app-launch/1 ${operation} ${canonical}`);
}

/**
 * Performs a real TLS HTTPS request to a local loopback port while preserving
 * the canonical hostname in both TLS SNI (`servername`) and the HTTP `Host` header.
 */
function localHttpsFetch({ targetPort, servername, ca, url, init = {} }) {
  const parsed = new URL(typeof url === "string" ? url : url.toString());
  const method = (init.method ?? "GET").toUpperCase();
  const hdrs = new Headers(init.headers ?? {});
  const outHeaders = {};
  for (const [k, v] of hdrs.entries()) {
    outHeaders[k.toLowerCase()] = v;
  }
  outHeaders["host"] = parsed.host;

  let bodyBuf = null;
  if (init.body !== undefined && init.body !== null) {
    if (init.body instanceof URLSearchParams) {
      bodyBuf = Buffer.from(init.body.toString(), "utf8");
      if (!outHeaders["content-type"]) {
        outHeaders["content-type"] = "application/x-www-form-urlencoded;charset=UTF-8";
      }
    } else if (typeof init.body === "string") {
      bodyBuf = Buffer.from(init.body, "utf8");
    } else if (init.body instanceof Uint8Array || Buffer.isBuffer(init.body)) {
      bodyBuf = Buffer.from(init.body);
    } else {
      bodyBuf = Buffer.from(String(init.body), "utf8");
    }
    outHeaders["content-length"] = String(bodyBuf.byteLength);
  }

  return new Promise((resolve, reject) => {
    let settled = false;
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };

    const req = httpsRequest(
      {
        host: "127.0.0.1",
        port: targetPort,
        path: parsed.pathname + parsed.search,
        method,
        headers: outHeaders,
        servername,
        ca,
        rejectUnauthorized: true,
      },
      (incoming) => {
        const respHeaders = new Headers();
        for (const [name, value] of Object.entries(incoming.headers)) {
          if (Array.isArray(value)) {
            for (const item of value) respHeaders.append(name, item);
          } else if (value !== undefined) {
            respHeaders.set(name, value);
          }
        }
        if (
          init.redirect === "error" &&
          incoming.statusCode &&
          incoming.statusCode >= 300 &&
          incoming.statusCode < 400 &&
          respHeaders.has("location")
        ) {
          incoming.resume();
          finishErr(new TypeError("redirect mode is set to error"));
          return;
        }
        const chunks = [];
        incoming.on("data", (c) => chunks.push(c));
        incoming.on("error", finishErr);
        incoming.on("end", () => {
          if (settled) return;
          settled = true;
          const raw = Buffer.concat(chunks);
          // Null-body statuses (204, 304) must pass null to Response
          const status = incoming.statusCode ?? 500;
          const responseBody = status === 204 || status === 304 ? null : raw;
          resolve(
            new Response(responseBody, {
              status,
              headers: respHeaders,
            }),
          );
        });
      },
    );

    req.once("error", finishErr);

    if (init.signal) {
      if (init.signal.aborted) {
        req.destroy(init.signal.reason ?? new Error("Aborted"));
        return;
      }
      const onAbort = () => req.destroy(init.signal.reason ?? new Error("Aborted"));
      init.signal.addEventListener("abort", onAbort, { once: true });
      req.once("close", () => init.signal.removeEventListener("abort", onAbort));
    }

    if (bodyBuf) req.write(bodyBuf);
    req.end();
  });
}

function makeFakeJwt(payload) {
  const h = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const p = Buffer.from(JSON.stringify(payload)).toString("base64url");
  const s = randomBytes(32).toString("base64url");
  return `${h}.${p}.${s}`;
}

export async function createSeamStack({ platformRoot, moonRepo, pg17, moon }) {
  const opModule = await import(pathToFileURL(join(platformRoot, "apps/atum-id/dist/index.js")).href);
  const { FakeMasServer } = await import(
    pathToFileURL(join(platformRoot, "apps/atum-id/test/helpers/fake-mas.ts")).href
  );
  const protocolModule = await import(
    pathToFileURL(join(platformRoot, "packages/protocol/dist/esm/index.js")).href
  );

  const APP_ID = "00000000-0000-4000-8000-000000000002";
  const APP_VERSION_ID = "68200000-0000-4000-8000-000000000010";
  const PRIOR_APP_VERSION_ID = "68200000-0000-4000-8000-000000000009";
  const CLIENT_ID = "moon-web";
  const OP_ISSUER = "https://id.atumplatform.com/";
  const MAS_ISSUER = "https://auth.atumplatform.com/";
  const PLATFORM_API_ORIGIN = "https://api.atumplatform.com";
  const MOON_ORIGIN = "https://moon.example";
  const MOON_REDIRECT = `${MOON_ORIGIN}/auth/atum/callback`;
  const BOT_ID = "68200000-0000-4000-8000-0000000000b2";

  const opSigningKey = generateEs256Jwk("op-seam-2027-01");
  const moonClientKey = generateEs256Jwk("moon-seam-2027-01");
  const lifecycleKey = generateEd25519Key("lifecycle-seam-k1");
  const launchKey = generateEd25519Key("launch-seam-k1");
  const lifecycleBearerToken = "lc_seam_" + randomBytes(32).toString("base64url");
  const claimsAppToken = "cl_seam_" + randomBytes(32).toString("base64url");
  const launchAppToken = "ln_seam_" + randomBytes(32).toString("base64url");
  const linkRefKey = randomBytes(32).toString("base64url");
  const txKey = randomBytes(32).toString("base64url");

  const registration = {
    issuer: OP_ISSUER,
    clientId: CLIENT_ID,
    appId: APP_ID,
    version: APP_VERSION_ID,
    launchIssuer: PLATFORM_API_ORIGIN,
    lifecycleIssuer: PLATFORM_API_ORIGIN,
    moon: MOON_ORIGIN,
    redirect: MOON_REDIRECT,
  };

  const staticClientReg = {
    client_id: CLIENT_ID,
    app_id: APP_ID,
    version: APP_VERSION_ID,
    redirect_uri: MOON_REDIRECT,
    jwks: { keys: [moonClientKey.publicJwk] },
  };
  const clientMetadataSha256 = opModule.metadataDigest(staticClientReg);
  const staticClient = {
    ...staticClientReg,
    status: "live",
    metadata_sha256: clientMetadataSha256,
  };

  // Start BOTH real PostgreSQL 17.11 clusters in parallel
  const tls = generateLocalSeamTls();
  const prevCaCerts = getCACertificates();
  const clusters = await Promise.allSettled([
    startPlatformPg17({
      platformRoot,
      pg17,
      appId: APP_ID,
      appVersionId: APP_VERSION_ID,
      moonOrigin: MOON_ORIGIN,
      platformApiOrigin: PLATFORM_API_ORIGIN,
      clientId: CLIENT_ID,
      clientMetadataSha256,
      lifecycleKeyId: lifecycleKey.kid,
      lifecyclePublicKey: lifecycleKey.publicKeyB64u,
      launchKeyId: launchKey.kid,
      launchPublicKey: launchKey.publicKeyB64u,
    }),
    startMoonPg17({
      moonRepo,
      pg17,
      registration,
    }),
  ]);

  const failed = clusters.find((c) => c.status === "rejected");
  if (failed) {
    await Promise.all(clusters.filter((c) => c.status === "fulfilled").map((c) => c.value.stop()));
    throw failed.reason;
  }
  const [platformPg, moonPg] = clusters.map((c) => c.value);

  // Fault/outage control switches
  const faults = {
    masDown: false,
    opDown: false,
    platformApiDown: false,
    dropClaimCreateResponseOnce: false,
    dropLinkCompleteResponseOnce: false,
    dropAuthCreateResponseOnce: false,
    unexpectedOutbound: 0,
    moonDown: false,
    deadlocks: 0,
  };

  const capturedLogs = [];
  const origConsoleLog = console.log;
  const origConsoleError = console.error;
  const origConsoleWarn = console.warn;

  // Track resources for guaranteed cleanup
  let fakeMas = null;
  let fakeMasPort = 0;
  let opServer = null;
  let opPort = 0;
  let opVault = null;
  let opAuthority = null;
  let platformApiServer = null;
  let platformApiPort = 0;
  let authServer = null;
  let authPort = 0;
  const origGlobalFetch = globalThis.fetch;
  const savedEnv = { ...process.env };

  const closeAll = async () => {
    globalThis.fetch = origGlobalFetch;
    console.log = origConsoleLog;
    console.error = origConsoleError;
    console.warn = origConsoleWarn;
    setDefaultCACertificates(prevCaCerts);

    // Restore env
    for (const k of Object.keys(process.env)) {
      if (!(k in savedEnv)) delete process.env[k];
    }
    Object.assign(process.env, savedEnv);

    await Promise.allSettled([
      opServer ? new Promise((r) => opServer.close(() => r())) : Promise.resolve(),
      platformApiServer ? new Promise((r) => platformApiServer.close(() => r())) : Promise.resolve(),
      authServer ? new Promise((r) => authServer.close(() => r())) : Promise.resolve(),
      fakeMas ? fakeMas.close() : Promise.resolve(),
      opVault ? opVault.close() : Promise.resolve(),
      opAuthority ? opAuthority.close() : Promise.resolve(),
    ]);

    const stops = await Promise.allSettled([platformPg.stop(), moonPg.stop()]);
    if (stops.some((c) => c.status === "rejected")) throw new Error("PG17 teardown failed");
  };

  try {
    setDefaultCACertificates([...prevCaCerts, tls.cert.toString("utf8")]);
    // 1. Start Recording Fake MAS over real TLS with canonical issuer https://auth.atumplatform.com/
    fakeMas = new FakeMasServer({
      issuerOverride: MAS_ISSUER,
      client: {
        clientId: "01MGATVM7D4N2P9Q6R8S3V5W7X",
        clientSecret: "seam_mas_secret_" + randomBytes(24).toString("base64url"),
        redirectUris: [`${OP_ISSUER}upstream/callback`],
      },
    });
    const fakeMasOrigin = await fakeMas.start("127.0.0.1", 0, tls);
    fakeMasPort = Number(new URL(fakeMasOrigin).port);

    // 2. Start Real Atum ID OP backed by REAL PostgresAuthority + REAL PostgresVault over TLS
    opVault = new opModule.PostgresVault(platformPg.providerUrl, randomBytes(32), platformPg.ca);
    opAuthority = new opModule.PostgresAuthority(platformPg.providerUrl, platformPg.ca);
    const cookieKeys = [randomBytes(32).toString("base64url")];

    const opHandler = opModule.createAtumIdApp({
      enabled: true,
      issuer: OP_ISSUER,
      clients: [staticClient],
      signingKeys: [opSigningKey.privateJwk],
      cookieKeys,
      vault: opVault,
      authority: opAuthority,
      mas: {
        issuer: MAS_ISSUER,
        clientId: fakeMas.getClient().clientId,
        secret: fakeMas.getClient().clientSecret,
        authorization_endpoint: `${MAS_ISSUER}authorize`,
        token_endpoint: `${MAS_ISSUER}oauth2/token`,
        jwks_uri: `${MAS_ISSUER}oauth2/keys.json`,
        revocation_endpoint: `${MAS_ISSUER}oauth2/revoke`,
        alg: "ES256",
      },
    }, { ATUM_ID_ALLOW_PRODUCTION_ISSUER: "true" });

    opServer = createHttpsServer(tls, opHandler);
    opServer.listen(0, "127.0.0.1");
    await once(opServer, "listening");
    opPort = opServer.address().port;

    // 3. Local Shell API adapter over TLS (claims + launch redeem) backed by Platform PG17
    platformApiServer = createHttpsServer(tls, async (req, res) => {
      const parsed = new URL(req.url ?? "/", PLATFORM_API_ORIGIN);
      const authHeader = req.headers.authorization ?? "";
      const rawBody = await readIncomingBody(req);

      if (req.method === "POST" && parsed.pathname === "/api/platform/identity/claims") {
        if (authHeader !== `Bearer ${claimsAppToken}`) {
          return sendJson(res, 401, {
            profile: "atum.claims/1",
            error: "unauthorized",
            message: "invalid app token",
            retryable: false,
            request_id: randomUUID(),
          });
        }
        const body = JSON.parse(rawBody);
        const bound = body.profile === "atum.claims/2";
        const claimToken = randomBytes(32).toString("base64url");
        const tokenHash = sha256Hex(claimToken);
        const attemptHash = bound ? sha256Hex(body.link_attempt) : undefined;
        const digest = claimRequestDigest("claim.create", {
          app_version_id: APP_VERSION_ID,
          external_account_ref_hash: body.external_account_ref_hash,
          return_uri: body.return_uri,
          ttl_seconds: body.ttl_seconds,
          ...(attemptHash ? { link_attempt_hash: attemptHash } : {}),
        });
        const rpcSql = bound
          ? `select atum.create_bound_app_claim($1::uuid,$2::uuid,$3,$4,$5,$6,$7,$8,$9) as data`
          : `select atum.create_app_claim($1::uuid,$2::uuid,$3,$4,$5,$6,$7,$8) as data`;
        const rpcParams = bound
          ? [
              APP_ID,
              APP_VERSION_ID,
              body.external_account_ref_hash,
              body.idempotency_key,
              body.ttl_seconds,
              body.return_uri,
              tokenHash,
              digest,
              attemptHash,
            ]
          : [
              APP_ID,
              APP_VERSION_ID,
              body.external_account_ref_hash,
              body.idempotency_key,
              body.ttl_seconds,
              body.return_uri,
              tokenHash,
              digest,
            ];
        try {
          const { rows } = await platformPg.adminPool.query(rpcSql, rpcParams);
          const result = rows[0].data;
          if (faults.dropClaimCreateResponseOnce) {
            faults.dropClaimCreateResponseOnce = false;
            req.socket.destroy();
            return;
          }
          if (result.replay) {
            return sendJson(res, 200, {
              profile: body.profile,
              claim_id: result.claim_id,
              expires_at: result.expires_at,
              token_returned: false,
            });
          }
          return sendJson(res, 201, {
            profile: body.profile,
            claim_id: result.claim_id,
            claim_token: claimToken,
            status: "pending",
            expires_at: result.expires_at,
            redemption_uri: `${PLATFORM_API_ORIGIN}/connect/redeem`,
          });
        } catch (err) {
          return sendJson(res, 409, {
            profile: "atum.claims/1",
            error: "claim_rejected",
            message: err instanceof Error ? err.message : "rejected",
            retryable: false,
            request_id: randomUUID(),
          });
        }
      }

      if (req.method === "POST" && parsed.pathname === "/api/platform/identity/claims/revoke") {
        if (authHeader !== `Bearer ${claimsAppToken}`) {
          return sendJson(res, 401, {
            profile: "atum.claims/1",
            error: "unauthorized",
            message: "invalid app token",
            retryable: false,
            request_id: randomUUID(),
          });
        }
        const body = JSON.parse(rawBody);
        const digest = claimRequestDigest("claim.revoke", {
          app_version_id: APP_VERSION_ID,
          claim_id: body.claim_id,
          reason: body.reason,
        });
        try {
          const { rows } = await platformPg.adminPool.query(
            `select atum.revoke_app_claim($1::uuid,$2::uuid,$3::uuid,$4,$5,$6) as data`,
            [APP_ID, APP_VERSION_ID, body.claim_id, body.idempotency_key, digest, body.reason],
          );
          const revokedAt = rows[0]?.data?.revoked_at;
          if (!revokedAt || rows[0].data.claim_id !== body.claim_id) return sendJson(res, 503, {});
          return sendJson(res, 200, {
            profile: "atum.claims/1",
            claim_id: body.claim_id,
            status: "revoked",
            revoked_at: new Date(revokedAt).toISOString(),
          });
        } catch (err) {
          return sendJson(res, 409, {
            profile: "atum.claims/1",
            error: "claim_not_pending",
            message: err instanceof Error ? err.message : "not pending",
            retryable: false,
            request_id: randomUUID(),
          });
        }
      }

      if (req.method === "POST" && parsed.pathname === "/api/platform/apps/launch/redeem") {
        if (authHeader !== `Bearer ${launchAppToken}`) {
          return sendJson(res, 401, { error: "app_credential_invalid" });
        }
        const body = JSON.parse(rawBody);
        const codeHash = sha256Hex(body.code);
        const reqDigest = launchRequestDigest("launch.redeem", {
          app_id: APP_ID,
          code_hash: codeHash,
        });
        try {
          const { rows } = await platformPg.adminPool.query(
            `select atum.redeem_app_launch_code($1::uuid,$2,$3::uuid,$4) as data`,
            [APP_ID, codeHash, body.idempotency_key, reqDigest],
          );
          const data = rows[0]?.data;
          if (!data || data.outcome !== "redeemed" || !data.wire) {
            return sendJson(res, 404, { error: "launch_invalid" });
          }
          return sendJson(res, 200, data.wire);
        } catch (err) {
          const msg = err instanceof Error ? err.message : "";
          if (msg.includes("app_launch_signature_pending")) {
            return sendJson(res, 503, { error: "temporarily_unavailable" });
          }
          return sendJson(res, 404, { error: "launch_invalid" });
        }
      }

      return sendJson(res, 404, { error: "not_found" });
    });
    platformApiServer.listen(0, "127.0.0.1");
    await once(platformApiServer, "listening");
    platformApiPort = platformApiServer.address().port;

    // 4. Start Local GoTrue-compatible Auth Server backed directly by Moon PG17
    const magicTokens = new Map();
    authServer = createHttpServer(async (req, res) => {
      const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
      const rawBody = await readIncomingBody(req);

      if (req.method === "POST" && parsed.pathname === "/auth/v1/verify") {
        const body = JSON.parse(rawBody);
        const tokenHash = body.token_hash;
        const entry = magicTokens.get(tokenHash);
        if (!entry) {
          return sendJson(res, 400, { error: "invalid_otp", error_description: "unknown token" });
        }
        magicTokens.delete(tokenHash);
        const sessionId = randomUUID();
        const userAgent = req.headers["user-agent"] ?? "browser";
        try {
          await moonPg.adminPool.query(
            `INSERT INTO auth.sessions(id, user_id, user_agent) VALUES ($1::uuid, $2::uuid, $3)`,
            [sessionId, entry.userId, userAgent],
          );
          await moonPg.adminPool.query(
            `INSERT INTO auth.refresh_tokens(session_id, parent) VALUES ($1::uuid, null)`,
            [sessionId],
          );
        } catch (err) {
          return sendJson(res, 400, {
            error: "session_insert_denied",
            error_description: err instanceof Error ? err.message : "denied",
          });
        }
        const nowSec = Math.floor(Date.now() / 1000);
        const accessToken = makeFakeJwt({
          sub: entry.userId,
          session_id: sessionId,
          role: "authenticated",
          aud: "authenticated",
          iat: nowSec,
          exp: nowSec + 3600,
        });
        const refreshToken = randomBytes(24).toString("base64url");
        return sendJson(res, 200, {
          access_token: accessToken,
          token_type: "bearer",
          expires_in: 3600,
          expires_at: nowSec + 3600,
          refresh_token: refreshToken,
          user: {
            id: entry.userId,
            email: entry.email,
            aud: "authenticated",
            role: "authenticated",
            app_metadata: entry.appMetadata ?? {},
            user_metadata: {},
            created_at: new Date().toISOString(),
          },
        });
      }

      if (req.method === "GET" && parsed.pathname === "/auth/v1/user") {
        const auth = req.headers.authorization ?? "";
        const tok = auth.replace(/^Bearer\s+/i, "").trim();
        const parts = tok.split(".");
        if (parts.length !== 3) return sendJson(res, 401, { error: "unauthorized" });
        const claims = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8"));
        const { rows } = await moonPg.servicePool.query(
          `SELECT public.atum_session_authorized($1::uuid, $2::uuid) AS ok`,
          [claims.session_id, claims.sub],
        );
        if (!rows[0]?.ok) return sendJson(res, 401, { error: "session_revoked" });
        const uRes = await moonPg.adminPool.query(
          `SELECT id, email, raw_app_meta_data FROM auth.users WHERE id = $1::uuid`,
          [claims.sub],
        );
        if (!uRes.rows[0]) return sendJson(res, 401, { error: "user_not_found" });
        return sendJson(res, 200, {
          id: uRes.rows[0].id,
          email: uRes.rows[0].email,
          app_metadata: uRes.rows[0].raw_app_meta_data ?? {},
          user_metadata: {},
          aud: "authenticated",
          role: "authenticated",
        });
      }

      return sendJson(res, 404, { error: "not_found" });
    });
    authServer.listen(0, "127.0.0.1");
    await once(authServer, "listening");
    authPort = authServer.address().port;

    // 5. Configure Moon environment variables cleanly
    Object.assign(process.env, {
      ATUM_ID_LOGIN_ENABLED: "true",
      ATUM_ID_ISSUER: OP_ISSUER,
      ATUM_ID_CLIENT_ID: CLIENT_ID,
      ATUM_ID_APP_ID: APP_ID,
      ATUM_ID_APPROVED_VERSION: APP_VERSION_ID,
      ATUM_APP_ID: APP_ID,
      ATUM_APP_VERSION_ID: APP_VERSION_ID,
      ATUM_LAUNCH_ENABLED: "true",
      ATUM_LAUNCH_ISSUER: PLATFORM_API_ORIGIN,
      ATUM_LIFECYCLE_ISSUER: PLATFORM_API_ORIGIN,
      ATUM_LAUNCH_AUDIENCE: MOON_ORIGIN,
      ATUM_LIFECYCLE_AUDIENCE: MOON_ORIGIN,
      NEXT_PUBLIC_APP_URL: MOON_ORIGIN,
      ATUM_ID_JWKS: JSON.stringify({ keys: [opSigningKey.publicJwk] }),
      ATUM_ID_CLIENT_PRIVATE_KEY_JWK: JSON.stringify(moonClientKey.privateJwk),
      ATUM_ID_TRANSACTION_KEY: txKey,
      ATUM_PLATFORM_API_ORIGIN: PLATFORM_API_ORIGIN,
      ATUM_CLAIMS_APP_TOKEN: claimsAppToken,
      ATUM_LAUNCH_APP_TOKEN: launchAppToken,
      ATUM_APP_PROTOCOL_VERSION: "2",
      ATUM_LINK_RETURN_URI: `${MOON_ORIGIN}/atum/lien-ket/hoan-tat`,
      ATUM_LINK_REF_KEY: linkRefKey,
      ATUM_ACCOUNT_LINK_ENABLED: "true",
      ATUM_ACCOUNT_LINK_COHORT: "all",
      ATUM_LIFECYCLE_TOKEN_RING: JSON.stringify([lifecycleBearerToken]),
      ATUM_LIFECYCLE_VERIFY_KEYS: JSON.stringify({ [lifecycleKey.kid]: lifecycleKey.publicKeyB64u }),
      ATUM_LIFECYCLE_PRIOR_APP_VERSION_IDS: JSON.stringify([PRIOR_APP_VERSION_ID]),
      ATUM_LAUNCH_VERIFY_KEYS: JSON.stringify({ [launchKey.kid]: launchKey.publicKeyB64u }),
      ATUM_BOT_ID: BOT_ID,
      NEXT_PUBLIC_SUPABASE_URL: `http://127.0.0.1:${authPort}`,
      NEXT_PUBLIC_SUPABASE_ANON_KEY: "seam_local_anon_key_" + "a".repeat(32),
    });

    const moonConfig = moon.idConfig.atumIdConfig(process.env);
    if (!moonConfig) throw new Error("Failed to build Moon atumIdConfig from seam env");

    // 6. Install globalThis.fetch router for UpstreamMas -> FakeMasServer over real TLS
    globalThis.fetch = async (input, init) => {
      const urlStr = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      const u = new URL(urlStr);
      if (u.origin === new URL(MAS_ISSUER).origin) {
        if (faults.masDown) {
          throw new TypeError("fetch failed: ECONNREFUSED (MAS outage injected)");
        }
        return localHttpsFetch({
          targetPort: fakeMasPort,
          servername: "auth.atumplatform.com",
          ca: tls.cert,
          url: u,
          init,
        });
      }
      if (u.origin === `http://127.0.0.1:${authPort}`) return origGlobalFetch(input, init);
      faults.unexpectedOutbound++;
      throw new Error("non-loopback transport refused");
    };

    // 7. Seam transport passed to Moon modules (OP + Platform Shell API over real TLS)
    const seamTransport = async (input, init = {}) => {
      const urlStr = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      const u = new URL(urlStr);
      if (u.origin === new URL(OP_ISSUER).origin) {
        if (faults.opDown) {
          throw new TypeError("fetch failed: ECONNREFUSED (OP outage injected)");
        }
        if (u.pathname === "/link/complete" && faults.beforeComplete) {
          const hook = faults.beforeComplete;
          delete faults.beforeComplete;
          await hook({
            claimId: init.body.get("claim_id"),
            claimToken: init.body.get("claim_token"),
            bearer: new Headers(init.headers).get("authorization").slice(7),
          });
        }
        const resp = await localHttpsFetch({
          targetPort: opPort,
          servername: "id.atumplatform.com",
          ca: tls.cert,
          url: u,
          init,
        });
        if (u.pathname === "/link/complete" && faults.dropLinkCompleteResponseOnce) {
          faults.dropLinkCompleteResponseOnce = false;
          throw new TypeError("fetch failed: ECONNRESET after /link/complete commit");
        }
        return resp;
      }
      if (u.origin === PLATFORM_API_ORIGIN) {
        if (faults.platformApiDown) {
          throw new TypeError("fetch failed: ECONNREFUSED (Platform API outage injected)");
        }
        return localHttpsFetch({
          targetPort: platformApiPort,
          servername: "api.atumplatform.com",
          ca: tls.cert,
          url: u,
          init,
        });
      }
      if (u.origin === `http://127.0.0.1:${authPort}`) return origGlobalFetch(input, init);
      faults.unexpectedOutbound++;
      throw new Error("non-loopback transport refused");
    };

    // Capture console logs cleanly without leaking raw secrets to stdout
    console.error = (...args) => {
      capturedLogs.push(args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))).join(" "));
    };
    console.log = console.error;
    console.warn = (...args) => {
      capturedLogs.push(args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))).join(" "));
    };

    // 8. Moon RPC client + Admin client backed directly by Moon PG17
    const moonRpcClient = {
      async rpc(name, args = {}) {
        try {
          const keys = Object.keys(args);
          if (keys.length === 1 && keys[0] === "p_input") {
            const { rows } = await moonPg.servicePool.query(
              `SELECT public.${name}($1::jsonb) AS data`,
              [JSON.stringify(args.p_input)],
            );
            return { data: rows[0]?.data, error: null };
          }
          // Named parameter RPC invocation (apply_atum_app_lifecycle, reserve_atum_launch, etc.)
          const paramList = keys.map((k, idx) => `${k} := $${idx + 1}`).join(", ");
          const values = keys.map((k) => args[k]);
          const { rows } = await moonPg.servicePool.query(
            `SELECT * FROM public.${name}(${paramList})`,
            values,
          );
          if (rows.length === 1 && Object.keys(rows[0]).length === 1) {
            return { data: Object.values(rows[0])[0], error: null };
          }
          return { data: rows, error: null };
        } catch (err) {
          if (err?.code === "40P01") faults.deadlocks++;
          return {
            data: null,
            error: {
              message: err instanceof Error ? err.message : String(err),
              code: err && typeof err === "object" && "code" in err ? String(err.code) : "P0001",
            },
          };
        }
      },
    };

    const moonStore = moon.idStore.rpcStore(moonRpcClient);

    const moonAdmin = {
      rpc: moonRpcClient.rpc,
      from(table) {
        return {
          async upsert(row) {
            if (table !== "profiles") return { error: new Error("unsupported_table") };
            try {
              await moonPg.adminPool.query(
                `INSERT INTO public.profiles(id, email, onboarded, language)
                 VALUES ($1::uuid, $2, $3, $4)
                 ON CONFLICT (id) DO NOTHING`,
                [row.id, row.email, row.onboarded ?? false, row.language ?? "vi"],
              );
              return { error: null };
            } catch (err) {
              return { error: err };
            }
          },
        };
      },
      auth: {
        admin: {
          async createUser({ email, app_metadata }) {
            const id = randomUUID();
            await moonPg.adminPool.query(
              `INSERT INTO auth.users(id, email, raw_app_meta_data) VALUES ($1::uuid, $2, $3::jsonb)`,
              [id, email, JSON.stringify(app_metadata ?? {})],
            );
            if (faults.dropAuthCreateResponseOnce) {
              faults.dropAuthCreateResponseOnce = false;
              throw new Error("simulated_auth_create_response_lost");
            }
            return { data: { user: { id, email, app_metadata } }, error: null };
          },
          async deleteUser(id) {
            await moonPg.adminPool.query(`DELETE FROM auth.users WHERE id = $1::uuid`, [id]);
            return { error: null };
          },
          async getUserById(id) {
            const { rows } = await moonPg.adminPool.query(
              `SELECT id, email, raw_app_meta_data FROM auth.users WHERE id = $1::uuid`,
              [id],
            );
            if (!rows[0]) return { data: { user: null }, error: new Error("user_not_found") };
            return {
              data: {
                user: {
                  id: rows[0].id,
                  email: rows[0].email,
                  app_metadata: rows[0].raw_app_meta_data ?? {},
                },
              },
              error: null,
            };
          },
          async generateLink({ email }) {
            const { rows } = await moonPg.adminPool.query(
              `SELECT id, email, raw_app_meta_data FROM auth.users WHERE email = $1`,
              [email],
            );
            if (!rows[0]) return { data: null, error: new Error("user_not_found") };
            const tokenHash = randomBytes(32).toString("hex");
            magicTokens.set(tokenHash, {
              userId: rows[0].id,
              email: rows[0].email,
              appMetadata: rows[0].raw_app_meta_data ?? {},
            });
            return {
              data: {
                user: { id: rows[0].id },
                properties: { hashed_token: tokenHash },
              },
              error: null,
            };
          },
        },
      },
    };

    // 9. Real Platform Ed25519 Lifecycle Signing & Delivery Pump
    async function signNextLifecycleEnvelope() {
      const { rows } = await platformPg.adminPool.query(
        `select atum.prepare_next_app_lifecycle_envelope($1) as value`,
        [lifecycleKey.kid],
      );
      const signable = rows[0]?.value;
      if (!signable) return null;
      const profile = signable.profile ?? "atum.app-lifecycle/2";
      const signingInput =
        profile === "atum.app-lifecycle/1"
          ? protocolModule.lifecycleSigningInput(signable.payload_utf8)
          : protocolModule.lifecycleV2SigningInput(signable.payload_utf8);
      const sigBytes = sign(null, signingInput, lifecycleKey.privateKey);
      if (!verify(null, signingInput, lifecycleKey.publicKeyObj, sigBytes)) {
        throw new Error("lifecycle_signature_self_check_failed");
      }
      const signature = sigBytes.toString("base64url");
      await platformPg.adminPool.query(
        `select atum.store_app_lifecycle_signature($1::uuid, $2, $3, $4)`,
        [signable.outbox_id, lifecycleKey.kid, signable.payload_utf8, signature],
      );
      const wire = {
        profile,
        event_id: signable.event_id,
        key_id: lifecycleKey.kid,
        signature,
        payload_base64url: Buffer.from(signable.payload_utf8, "utf8").toString("base64url"),
      };
      return { outboxId: signable.outbox_id, eventId: signable.event_id, wire, payloadUtf8: signable.payload_utf8 };
    }

    async function deliverLifecycleWireToMoon(wire, { bearerToken = lifecycleBearerToken, now } = {}) {
      const req = new Request(`${MOON_ORIGIN}/api/atum/lifecycle`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${bearerToken}`,
          "content-type": "application/json",
          "atum-protocol-version": "0",
        },
        body: JSON.stringify(wire),
      });
      if (!moon.lifecycle.isAuthorizedLifecycleRequest(req)) {
        throw new Error("lifecycle_unauthorized");
      }
      const verified = await moon.lifecycle.verifyAppLifecycle(req, now);
      const applied = await moon.lifecycle.applyAppLifecycle(moonRpcClient, verified);
      return { verified, applied };
    }

    async function signAndDeliverAllOutbox() {
      const delivered = [];
      // 1. Sign every pending unsigned row in Platform PG17 outbox
      while (true) {
        const signed = await signNextLifecycleEnvelope();
        if (!signed) break;
      }
      // 2. Claim and deliver every signed due row through Platform's canonical delivery RPCs
      while (true) {
        const claimed = await platformPg.adminPool.query(
          `select atum.claim_app_lifecycle_delivery(60) as lease`,
        );
        const lease = claimed.rows[0]?.lease;
        if (!lease) break;
        const result = await deliverLifecycleWireToMoon(lease.wire);
        if (!["applied", "replayed"].includes(result.applied.state)) throw new Error("delivery rejected");
        const responseText = JSON.stringify({
          event_id: lease.wire.event_id,
          outcome: result.applied.state,
        });
        const settled = await platformPg.adminPool.query(
          `select atum.settle_app_lifecycle_delivery(
             $1::uuid, $2, true, 200, $3::uuid, $4, null, 30, true
           ) as state`,
          [lease.outbox_id, lease.lease_token, lease.wire.event_id, sha256Hex(responseText)],
        );
        if (settled.rows[0]?.state !== "delivered") throw new Error("delivery not settled");
        delivered.push({
          outboxId: lease.outbox_id,
          eventId: lease.wire.event_id,
          wire: lease.wire,
          settledState: settled.rows[0]?.state,
          ...result,
        });
      }
      return delivered;
    }

    // 10. Real Platform Ed25519 Launch v1 Signing Helper
    async function issueAndSignAppLaunchV1(principalId, routeId = "readings") {
      const code = randomBytes(32).toString("base64url");
      const codeHash = sha256Hex(code);
      const { rows } = await platformPg.adminPool.query(
        `select atum.matrix_issue_app_launch_code($1::uuid, $2::uuid, $3, 1, $4, $5, $6) as data`,
        [principalId, APP_ID, routeId, codeHash, PLATFORM_API_ORIGIN, MOON_ORIGIN],
      );
      const issued = rows[0]?.data;
      if (!issued?.launch_id) throw new Error("Failed to issue app launch code");

      const prepRes = await platformPg.adminPool.query(
        `select atum.prepare_next_app_launch_envelope($1) as value`,
        [launchKey.kid],
      );
      const signable = prepRes.rows[0]?.value;
      if (!signable) throw new Error("No signable app launch envelope found");
      const signingInput = protocolModule.appLaunchSigningInput(signable.payload_utf8);
      const sigBytes = sign(null, signingInput, launchKey.privateKey);
      const signature = sigBytes.toString("base64url");
      await platformPg.adminPool.query(
        `select atum.store_app_launch_signature($1::uuid, $2, $3, $4)`,
        [signable.launch_id, launchKey.kid, signable.payload_utf8, signature],
      );
      return { code, launchId: signable.launch_id };
    }

    // 11. Helper to build a real Ed25519 signed atum.app-launch/2 (bot panel) envelope
    function signAppLaunchV2Envelope({
      botId = BOT_ID,
      externalUserId,
      bindingRevision = 1,
      routeId = "readings",
      launchId = randomUUID(),
      issuer = PLATFORM_API_ORIGIN,
      audience = MOON_ORIGIN,
      appId = APP_ID,
      appVersionId = APP_VERSION_ID,
      key = launchKey,
    }) {
      const nowMs = Date.now();
      const payloadObj = {
        profile: "atum.app-launch/2",
        protocol_version: 0,
        purpose: "app_launch",
        operation: "session.create",
        issuer,
        audience,
        app_id: appId,
        app_version_id: appVersionId,
        key_id: key.kid,
        issued_at: new Date(nowMs).toISOString(),
        expires_at: new Date(nowMs + 30_000).toISOString(),
        launch: { launch_id: launchId, route_id: routeId },
        subject: {
          kind: "bot_api",
          bot_id: botId,
          user_id: externalUserId,
          binding_revision: bindingRevision,
        },
        surface: "panel",
        embed: {
          profile: "atum.panel/1",
          chrome: "host",
        },
      };
      const payloadUtf8 = JSON.stringify(payloadObj);
      const signingInput = protocolModule.appLaunchV2SigningInput(payloadUtf8);
      const sigBytes = sign(null, signingInput, key.privateKey);
      return {
        profile: "atum.app-launch/2",
        launch_id: launchId,
        key_id: key.kid,
        signature: sigBytes.toString("base64url"),
        payload_base64url: Buffer.from(payloadUtf8, "utf8").toString("base64url"),
      };
    }

    // 12. Helper to sign custom Ed25519 lifecycle v2 envelopes for chaos tests (P2-16)
    function signCustomLifecycleV2({
      operation,
      eventId = randomUUID(),
      occurredAt = new Date().toISOString(),
      appVersionId = APP_VERSION_ID,
      linkEpoch,
      claimId,
      installationId,
      pairwiseSubject,
      externalAccountRefHash,
      unlinkReason = "member_disconnected",
      key = lifecycleKey,
      tamperSignature = false,
    }) {
      const nowMs = Date.now();
      const event =
        operation === "claim.redeemed"
          ? {
              event_id: eventId,
              profile: "atum.claims/1",
              type: "claim.redeemed",
              app_id: APP_ID,
              app_version_id: appVersionId,
              occurred_at: occurredAt,
              data: {
                claim_id: claimId,
                installation_id: installationId,
                pairwise_subject: pairwiseSubject,
                external_account_ref_hash: externalAccountRefHash,
                link_epoch: linkEpoch,
              },
            }
          : {
              event_id: eventId,
              profile: "atum.link/1",
              type: "link.unlinked",
              app_id: APP_ID,
              app_version_id: appVersionId,
              occurred_at: occurredAt,
              data: {
                installation_id: installationId,
                pairwise_subject: pairwiseSubject,
                external_account_ref_hash: externalAccountRefHash,
                link_epoch: linkEpoch,
                assertions_revoked_at: occurredAt,
                reason: unlinkReason,
                data_disposition: "app_retains",
              },
            };

      const payloadObj = {
        profile: "atum.app-lifecycle/2",
        protocol_version: 0,
        purpose: "app_lifecycle",
        operation,
        issuer: PLATFORM_API_ORIGIN,
        audience: MOON_ORIGIN,
        app_id: APP_ID,
        app_version_id: appVersionId,
        key_id: key.kid,
        issued_at: new Date(nowMs).toISOString(),
        expires_at: new Date(nowMs + 300_000).toISOString(),
        event,
      };
      const payloadUtf8 = JSON.stringify(payloadObj);
      const signingInput = protocolModule.lifecycleV2SigningInput(payloadUtf8);
      const sigBytes = Buffer.from(sign(null, signingInput, key.privateKey));
      if (tamperSignature) sigBytes[0] ^= 0xff;
      return {
        profile: "atum.app-lifecycle/2",
        event_id: eventId,
        key_id: key.kid,
        signature: sigBytes.toString("base64url"),
        payload_base64url: Buffer.from(payloadUtf8, "utf8").toString("base64url"),
      };
    }

    // 13. Moon RLS & Session Authority helpers
    async function isSessionAuthorized(sessionId, userId) {
      const { rows } = await moonPg.servicePool.query(
        `SELECT public.atum_session_authorized($1::uuid, $2::uuid) AS ok`,
        [sessionId, userId],
      );
      return rows[0]?.ok === true;
    }

    async function rlsReadProfilesCount(sessionId, userId) {
      const client = await moonPg.adminPool.connect();
      try {
        await client.query("BEGIN");
        await client.query("SET LOCAL ROLE authenticated");
        await client.query(`SELECT set_config('request.jwt.claims', $1, true)`, [
          JSON.stringify({ sub: userId, session_id: sessionId }),
        ]);
        const res = await client.query(`SELECT id FROM public.profiles WHERE id = $1::uuid`, [
          userId,
        ]);
        return res.rowCount ?? 0;
      } finally {
        await client.query("ROLLBACK");
        client.release();
      }
    }

    // 14. Reset rate-limit buckets between independent scenarios (never mid-scenario)
    async function resetRateLimitsBetweenScenarios() {
      await platformPg.adminPool.query(`TRUNCATE atum_id.ingress, atum_id.limits, atum.rate_limits`);
      await moonPg.adminPool.query(`TRUNCATE atum_id.limits`);
    }

    // 15. Stateful BrowserAgent driving real Moon handleAtumId + real TLS OP + real TLS Fake MAS
    function createBrowserAgent({ actor = null, userAgent = "Mozilla/5.0 (Macintosh) Chrome/131.0" } = {}) {
      const cookiesByHost = new Map(); // host -> Map<name, value>
      const observedArtifacts = [];
      let currentActorState = actor;

      function hostJar(host) {
        if (!cookiesByHost.has(host)) cookiesByHost.set(host, new Map());
        return cookiesByHost.get(host);
      }

      function storeSetCookies(host, setCookieHeaders) {
        const jar = hostJar(host);
        for (const raw of setCookieHeaders) {
          observedArtifacts.push(`Set-Cookie(${host}): ${raw}`);
          const [pair, ...attrs] = raw.split(";");
          const eq = pair.indexOf("=");
          if (eq <= 0) continue;
          const name = pair.slice(0, eq).trim();
          const value = pair.slice(eq + 1).trim();
          const lowerAttrs = attrs.map((a) => a.trim().toLowerCase());
          const maxAgeAttr = lowerAttrs.find((a) => a.startsWith("max-age="));
          if (name.startsWith("__Host-")) {
            if (!lowerAttrs.includes("secure") || !lowerAttrs.includes("httponly")) {
              throw new Error(`__Host- cookie missing Secure/HttpOnly: ${raw}`);
            }
            if (!lowerAttrs.includes("path=/") || lowerAttrs.some((a) => a.startsWith("domain="))) {
              throw new Error(`__Host- cookie violated Path=/ or Domain invariant: ${raw}`);
            }
          }
          if (!value || (maxAgeAttr && Number(maxAgeAttr.slice("max-age=".length)) <= 0)) {
            jar.delete(name);
          } else {
            jar.set(name, value);
          }
        }
      }

      function cookieHeaderFor(host) {
        const jar = cookiesByHost.get(host);
        if (!jar || jar.size === 0) return "";
        return [...jar.entries()].map(([k, v]) => `${k}=${v}`).join("; ");
      }

      async function moonCall(route, { method = "POST", pathQuery = "", fields = null, headers = {}, storeOverride = null, afterActivation } = {}) {
        if (faults.moonDown) throw new Error("moon_offline");
        const url = `${MOON_ORIGIN}/auth/atum/${route}${pathQuery}`;
        const reqHeaders = new Headers({
          host: "moon.example",
          "user-agent": userAgent,
          ...headers,
        });
        const ck = cookieHeaderFor("moon.example");
        if (ck) reqHeaders.set("cookie", ck);
        let body;
        if (method === "POST") {
          reqHeaders.set("origin", MOON_ORIGIN);
          reqHeaders.set("sec-fetch-site", "same-origin");
          reqHeaders.set("content-type", "application/x-www-form-urlencoded");
          body = new URLSearchParams(fields ?? {}).toString();
        } else if (route === "callback") {
          reqHeaders.set("sec-fetch-mode", "navigate");
          reqHeaders.set("sec-fetch-dest", "document");
        } else {
          reqHeaders.set("x-atum-id", "1");
          reqHeaders.set("sec-fetch-site", "same-origin");
        }

        const nextReq = new moon.NextRequest(url, {
          method,
          headers: reqHeaders,
          ...(body !== undefined ? { body } : {}),
        });
        const res = await moon.idHttp.handleAtumId(route, nextReq, {
          store: storeOverride ?? moonStore,
          admin: moonAdmin,
          actor: async () => currentActorState,
          transport: seamTransport,
          afterActivation: afterActivation ?? (async () => false),
        });
        const setCookies = res.headers.getSetCookie?.() ?? [];
        storeSetCookies("moon.example", setCookies);
        const text = await res.text();
        observedArtifacts.push(`MoonResponse(${route} ${res.status}): ${res.headers.get("location") ?? ""} ${text}`);
        let jsonBody = null;
        try {
          jsonBody = text ? JSON.parse(text) : null;
        } catch {
          // non-JSON (e.g. 303 redirect)
        }
        return {
          status: res.status,
          location: res.headers.get("location"),
          headers: res.headers,
          setCookies,
          text,
          json: jsonBody,
        };
      }

      async function tlsGetOrPost(targetUrl, { method = "GET", fields = null, origin = null } = {}) {
        const u = new URL(targetUrl);
        const host = u.host;
        const headers = {
          "user-agent": userAgent,
          "accept-language": "en",
        };
        const ck = cookieHeaderFor(host);
        if (ck) headers["cookie"] = ck;
        let body;
        if (method === "GET") {
          headers["sec-fetch-mode"] = "navigate";
          headers["sec-fetch-dest"] = "document";
        } else {
          headers["origin"] = origin ?? u.origin;
          headers["content-type"] = "application/x-www-form-urlencoded";
          body = new URLSearchParams(fields ?? {});
        }

        let targetPort;
        let servername;
        if (u.origin === new URL(OP_ISSUER).origin) {
          if (faults.opDown) throw new TypeError("fetch failed: ECONNREFUSED (OP outage injected)");
          targetPort = opPort;
          servername = "id.atumplatform.com";
        } else if (u.origin === new URL(MAS_ISSUER).origin) {
          if (faults.masDown) throw new TypeError("fetch failed: ECONNREFUSED (MAS outage injected)");
          targetPort = fakeMasPort;
          servername = "auth.atumplatform.com";
        } else {
          throw new Error(`Unexpected external origin in seam browser: ${u.origin}`);
        }

        const resp = await localHttpsFetch({
          targetPort,
          servername,
          ca: tls.cert,
          url: u,
          init: { method, headers, body, redirect: "manual" },
        });
        const setCookies = resp.headers.getSetCookie?.() ?? [];
        storeSetCookies(host, setCookies);
        const text = await resp.text();
        observedArtifacts.push(`TlsResponse(${u.host}${u.pathname} ${resp.status}): ${resp.headers.get("location") ?? ""}`);
        return {
          status: resp.status,
          location: resp.headers.get("location"),
          headers: resp.headers,
          text,
        };
      }

      function parseConsentForm(html) {
        const inputVal = (name) => {
          const m = html.match(new RegExp(`name="${name}"[^>]*value="([^"]+)"`, "i"));
          return m ? m[1] : null;
        };
        const decisionAction = html.match(/<form class="decision"[^>]*action="([^"]+)"/i)?.[1] ?? null;
        const switchAction = html.match(/<form class="switch"[^>]*action="([^"]+)"/i)?.[1] ?? null;
        return {
          decisionAction,
          switchAction,
          csrf: inputVal("csrf"),
          locale: inputVal("locale"),
          copy_digest: inputVal("copy_digest"),
          account_terms_version: inputVal("account_terms_version"),
          app_connection_version: inputVal("app_connection_version"),
        };
      }

      /**
       * Drives the full real OIDC leg from Moon `/auth/atum/start` through OP + Fake MAS
       * up to the OP consent page (returns parsed consent form & tx/csrf).
       */
      async function startToConsent({ intent = "login", destination = "readings", preview } = {}) {
        const boot = await moonCall("start", {
          method: "GET",
          headers: { "x-atum-intent": intent, "x-atum-destination": destination, ...(preview && { "x-atum-preview": preview }) },
        });
        if (boot.status !== 200 || !boot.json?.tx || !boot.json?.csrf) {
          throw new Error(`Moon start bootstrap failed: status=${boot.status} body=${boot.text}`);
        }
        const tx = boot.json.tx;
        const startRes = await moonCall("start", {
          method: "POST",
          fields: { tx, csrf: boot.json.csrf, action: "start" },
        });
        if (startRes.status !== 303 || !startRes.location) {
          return { tx, stage: "start_failed", startRes };
        }

        // Follow redirects: OP /authorize -> OP /interaction/{uid} -> Fake MAS /authorize -> OP /upstream/callback -> OP /interaction/{uid}/consent
        let nextUrl = startRes.location;
        for (let hop = 0; hop < 8; hop++) {
          const u = new URL(nextUrl);
          if (u.origin === MOON_ORIGIN) {
            return {
              tx,
              stage: u.pathname === "/auth/atum/callback" ? "early_callback" : "moon_redirect",
              callbackUrl: nextUrl,
              location: nextUrl,
            };
          }
          const resp = await tlsGetOrPost(nextUrl, { method: "GET" });
          if (resp.status === 200 && u.pathname.endsWith("/consent")) {
            return {
              tx,
              stage: "consent",
              consentUrl: nextUrl,
              consentHtml: resp.text,
              consentForm: parseConsentForm(resp.text),
            };
          }
          if (resp.status >= 300 && resp.status < 400 && resp.location) {
            nextUrl = new URL(resp.location, u).href;
            continue;
          }
          return { tx, stage: "op_error", status: resp.status, headers: resp.headers, text: resp.text };
        }
        throw new Error("Exceeded redirect hop budget before consent");
      }

      /**
       * Submits the OP consent decision (approve or deny), follows OP `/authorize/{uid}`,
       * and delivers the real callback to Moon `/auth/atum/callback`.
       */
      async function submitConsentAndCallback({ tx, consentForm, decision = "approve", stopBeforeCallback = false }) {
        const fields = {
          csrf: consentForm.csrf,
          locale: consentForm.locale,
          copy_digest: consentForm.copy_digest,
          decision,
        };
        if (decision === "approve") {
          if (consentForm.account_terms_version) {
            fields.account_terms_version = consentForm.account_terms_version;
          }
          if (consentForm.app_connection_version) {
            fields.app_connection_version = consentForm.app_connection_version;
          }
        }
        const decResp = await tlsGetOrPost(`${OP_ISSUER.slice(0, -1)}${consentForm.decisionAction}`, {
          method: "POST",
          fields,
          origin: OP_ISSUER.slice(0, -1),
        });
        if (decResp.status !== 303 || !decResp.location) {
          return { stage: "decision_refused", decResp };
        }
        // Follow OP /authorize/{uid} -> Moon /auth/atum/callback?code=...&state=...&iss=...
        const resumeUrl = new URL(decResp.location, OP_ISSUER).href;
        const resumeResp = await tlsGetOrPost(resumeUrl, { method: "GET" });
        if (resumeResp.status !== 303 || !resumeResp.location) {
          return { stage: "resume_refused", resumeResp };
        }
        const callbackUrl = resumeResp.location;
        if (stopBeforeCallback) {
          return { stage: "before_callback", callbackUrl };
        }
        const cbParsed = new URL(callbackUrl);
        const cbResp = await moonCall("callback", {
          method: "GET",
          pathQuery: cbParsed.search,
        });
        return { stage: "callback_done", callbackUrl, cbResp };
      }

      async function switchAccountAtOp({ tx, consentForm }) {
        const swResp = await tlsGetOrPost(`${OP_ISSUER.slice(0, -1)}${consentForm.switchAction}`, {
          method: "POST",
          fields: { csrf: consentForm.csrf },
          origin: OP_ISSUER.slice(0, -1),
        });
        if (swResp.status !== 303 || !swResp.location) {
          return { stage: "switch_failed", swResp };
        }
        let nextUrl = swResp.location;
        for (let hop = 0; hop < 6; hop++) {
          const u = new URL(nextUrl);
          const resp = await tlsGetOrPost(nextUrl, { method: "GET" });
          if (resp.status === 200 && u.pathname.endsWith("/consent")) {
            return {
              tx,
              stage: "consent",
              consentUrl: nextUrl,
              consentHtml: resp.text,
              consentForm: parseConsentForm(resp.text),
            };
          }
          if (resp.status >= 300 && resp.status < 400 && resp.location) {
            nextUrl = new URL(resp.location, u).href;
            continue;
          }
          return { tx, stage: "switch_error", status: resp.status, text: resp.text };
        }
        throw new Error("Exceeded redirect hop budget during OP switch");
      }

      async function getCsrf(tx) {
        const res = await moonCall("status", {
          method: "GET",
          headers: { "x-atum-transaction": tx },
        });
        if (res.status !== 200 || !res.json?.csrf) {
          throw new Error(`Failed to fetch Moon CSRF for tx: status=${res.status} body=${res.text}`);
        }
        return res.json.csrf;
      }

      async function postMoon(route, tx, fields = {}, extraOpts = {}) {
        const csrf = await getCsrf(tx);
        return moonCall(route, {
          method: "POST",
          fields: { tx, csrf, ...fields },
          ...extraOpts,
        });
      }

      function extractSessionIdFromSetCookies(setCookies) {
        const authCookies = setCookies
          .map((raw) => raw.split(";")[0])
          .filter((pair) => /^sb-.+-auth-token/.test(pair));
        if (authCookies.length === 0) return null;
        // Reassemble chunked or single @supabase/ssr cookie value
        const single = authCookies.find((p) => !/\.\d+=/.test(p));
        let encoded;
        if (single) {
          encoded = single.slice(single.indexOf("=") + 1);
        } else {
          const sorted = authCookies
            .map((p) => {
              const eq = p.indexOf("=");
              const name = p.slice(0, eq);
              const idx = Number(name.split(".").pop());
              return { idx, val: p.slice(eq + 1) };
            })
            .sort((a, b) => a.idx - b.idx);
          encoded = sorted.map((s) => s.val).join("");
        }
        const decoded = decodeURIComponent(encoded);
        const rawJson = decoded.startsWith("base64-")
          ? Buffer.from(decoded.slice("base64-".length), "base64url").toString("utf8")
          : decoded;
        const parsed = JSON.parse(rawJson);
        const token = Array.isArray(parsed) ? parsed[0] : parsed?.access_token;
        if (!token) return null;
        return moon.launch.sessionIdFromAccessToken(token);
      }

      return {
        setActor(a) {
          currentActorState = a;
        },
        getActor() {
          return currentActorState;
        },
        cookiesByHost,
        observedArtifacts,
        moonCall,
        tlsGetOrPost,
        startToConsent,
        submitConsentAndCallback,
        switchAccountAtOp,
        getCsrf,
        postMoon,
        extractSessionIdFromSetCookies,
      };
    }

    /**
     * Full high-level helper for a brand-new principal signup -> consent -> callback ->
     * Moon create -> Platform /link/complete -> Ed25519 claim.redeemed delivery ->
     * recovery enrollment + confirmation -> activated Moon session.
     */
    async function completeFullNewUserSignup({ masSub, canaryClaims = undefined, intent = "signup" }) {
      fakeMas.setDefaultSub(masSub);
      fakeMas.setFaults(canaryClaims ? { canaryClaims } : {});
      const browser = createBrowserAgent();

      const consentStep = await browser.startToConsent({ intent });
      if (consentStep.stage !== "consent") {
        throw new Error(`Expected consent stage for ${masSub}, got ${consentStep.stage}`);
      }
      const { tx, consentForm } = consentStep;
      const cbStep = await browser.submitConsentAndCallback({ tx, consentForm, decision: "approve" });
      if (cbStep.stage !== "callback_done" || cbStep.cbResp.status !== 303 || cbStep.cbResp.location !== `${MOON_ORIGIN}/login/atum#${tx}`) {
        throw new Error(`Expected callback redirect to #tx, got ${cbStep.cbResp?.status} ${cbStep.cbResp?.location}`);
      }

      // Check status -> choose
      const status1 = await browser.postMoon("status", tx);
      if (status1.status !== 200 || status1.json?.state !== "choose") {
        throw new Error(`Expected status=choose, got ${status1.status} ${status1.text}`);
      }

      // Explicit new-account creation -> create_bound_app_claim + POST /link/complete
      const createRes = await browser.postMoon("decision", tx, { action: "create" });
      if (createRes.status !== 202 || createRes.json?.state !== "pending") {
        throw new Error(`Expected decision(create)=202 pending, got ${createRes.status} ${createRes.text}`);
      }

      // Deliver signed Ed25519 claim.redeemed event from Platform PG17 outbox to Moon PG17
      const deliveries = await signAndDeliverAllOutbox();
      if (deliveries.length !== 1 || deliveries[0].applied.state !== "applied") {
        throw new Error(`Expected 1 applied lifecycle delivery, got ${JSON.stringify(deliveries.map((d) => d.applied))}`);
      }

      // Status -> enroll (needs recovery code enrollment for synthetic account)
      const status2 = await browser.postMoon("status", tx);
      if (status2.status !== 200 || status2.json?.state !== "enroll") {
        throw new Error(`Expected status=enroll after delivery, got ${status2.status} ${status2.text}`);
      }

      // Enroll recovery codes
      const enrollRes = await browser.postMoon("decision", tx, { action: "enroll" });
      if (enrollRes.status !== 200 || enrollRes.json?.state !== "save" || enrollRes.json?.codes?.length !== 8) {
        throw new Error(`Expected 8 recovery codes on enroll, got ${enrollRes.status} ${enrollRes.text}`);
      }
      const recoveryCodes = enrollRes.json.codes;

      // Confirm one saved recovery code
      const confirmRes = await browser.postMoon("recovery", tx, {
        action: "confirm",
        code: recoveryCodes[0],
      });
      if (confirmRes.status !== 200 || confirmRes.json?.state !== "confirmed") {
        throw new Error(`Expected recovery confirm=confirmed, got ${confirmRes.status} ${confirmRes.text}`);
      }

      // Finalize and mint real Moon session
      const finishRes = await browser.postMoon("decision", tx, { action: "finish" });
      if (finishRes.status !== 303 || finishRes.location !== `${MOON_ORIGIN}/readings`) {
        throw new Error(`Expected 303 /readings on finish, got ${finishRes.status} ${finishRes.location}`);
      }
      const sessionId = browser.extractSessionIdFromSetCookies(finishRes.setCookies);
      if (!sessionId) throw new Error("Missing sessionId in finish Set-Cookie");

      // Query authoritative platform + Moon IDs
      const platRow = (
        await platformPg.adminPool.query(
          `select pi.principal, s.subject_token, i.id as installation_id, i.link_epoch
             from atum.principal_identities pi
             join atum.app_installations i on i.principal = pi.principal and i.app_id = $1::uuid
             join atum.app_subjects s on s.id = i.subject_id
            where pi.issuer = $2 and pi.subject = $3`,
          [APP_ID, MAS_ISSUER, masSub],
        )
      ).rows[0];

      const moonRow = (
        await moonPg.adminPool.query(
          `select user_id, installation_id, atum_subject, claim_id, external_account_ref_hash
             from public.atum_account_links
            where installation_id = $1::uuid and unlinked_at is null`,
          [platRow.installation_id],
        )
      ).rows[0];

      return {
        browser,
        tx,
        principalId: platRow.principal,
        pairwiseSubject: platRow.subject_token,
        installationId: platRow.installation_id,
        linkEpoch: platRow.link_epoch,
        moonUserId: moonRow.user_id,
        claimId: moonRow.claim_id,
        externalAccountRefHash: moonRow.external_account_ref_hash,
        sessionId,
        recoveryCodes,
        deliveries,
      };
    }

    return {
      constants: {
        APP_ID,
        APP_VERSION_ID,
        PRIOR_APP_VERSION_ID,
        CLIENT_ID,
        OP_ISSUER,
        MAS_ISSUER,
        PLATFORM_API_ORIGIN,
        MOON_ORIGIN,
        MOON_REDIRECT,
        BOT_ID,
        registration,
      },
      keys: {
        opSigningKey,
        moonClientKey,
        lifecycleKey,
        launchKey,
        lifecycleBearerToken,
      },
      platformPg,
      moonPg,
      fakeMas,
      opAuthority,
      opVault,
      opModule,
      protocolModule,
      moon,
      moonConfig,
      moonStore,
      moonRpcClient,
      moonAdmin,
      seamTransport,
      faults,
      capturedLogs,
      createBrowserAgent,
      completeFullNewUserSignup,
      signNextLifecycleEnvelope,
      deliverLifecycleWireToMoon,
      signAndDeliverAllOutbox,
      issueAndSignAppLaunchV1,
      signAppLaunchV2Envelope,
      signCustomLifecycleV2,
      isSessionAuthorized,
      rlsReadProfilesCount,
      resetRateLimitsBetweenScenarios,
      closeAll,
    };
  } catch (err) {
    await closeAll();
    throw err;
  }
}
