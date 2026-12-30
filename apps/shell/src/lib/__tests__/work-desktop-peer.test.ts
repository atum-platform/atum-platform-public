// @vitest-environment node
import { createHash, createPublicKey, generateKeyPairSync, verify } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { GET } from "../../app/api/work/desktop-peer/jwks/route";
import { matrixDeviceServices } from "../device-services";
import { workDesktopPeerAssertionSigner } from "../atum-work-desktop-peer-assertion";

const owner = "06570000-0000-4000-8000-000000000001";
const deviceServiceId = "06570000-0000-4000-8000-000000000002";
const targetDeviceServiceId = "06570000-0000-4000-8000-000000000003";
const now = 1_800_000_000_789;
const host = {
  endpoint: "https://my-mac.trycloudflare.com", environmentId: "06570000-0000-4000-8000-000000000004",
  routeEpoch: 9, expiresAtMs: now + 3_600_000,
};
const set = { operation: "work_desktop_peer_host_set", deviceServiceId, ...host };
const clear = { operation: "work_desktop_peer_host_clear", deviceServiceId };
const read = { operation: "work_desktop_peers_read", deviceServiceId };
const mint = { operation: "work_desktop_peer_assertion_mint", deviceServiceId, targetDeviceServiceId };
const peer = {
  deviceServiceId: targetDeviceServiceId, displayName: "Mac", enrollmentEpoch: 7,
  livenessState: "online", lastSeenAt: "2026-12-17T00:00:00Z",
  companyRestricted: false, host: { ...host, enrollmentEpoch: 7 },
};
const snapshot = (...peers: unknown[]) => ({ ownerPrincipal: owner, callerId: deviceServiceId, callerEpoch: 4, peers });

function route(result: unknown, open = true) {
  const rpc = vi.fn(async () => {
    if (result instanceof Error) throw result;
    return result;
  });
  const handle = matrixDeviceServices(rpc, { open: () => open, mas: () => { throw new Error("unexpected MAS"); } });
  const post = async (body: unknown) => {
    const response = await handle({ principal: owner, issuer: "https://auth.test/", subject: "owner" },
      new Request("https://api.test/api/matrix/v1/device-services", {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
      }), "device-services");
    expect(response.headers.get("cache-control")).toBe("no-store");
    return { status: response.status, body: await response.json() };
  };
  return { post, rpc };
}

function configure(prefix = "ATUM_WORK_DESKTOP_PEER") {
  const pair = generateKeyPairSync("ed25519");
  const kid = createHash("sha256").update(pair.publicKey.export({ format: "der", type: "spki" })).digest("base64url");
  vi.stubEnv(prefix + "_ASSERTION_PRIVATE_KEY", pair.privateKey.export({ format: "jwk" }).d!);
  vi.stubEnv(prefix + "_ASSERTION_KEY_ID", kid);
  return kid;
}

beforeEach(() => {
  vi.spyOn(Date, "now").mockReturnValue(now);
  for (const key of ["PRIVATE_KEY", "KEY_ID", "ISSUER"]) vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_" + key, undefined);
  // These are the unsigned /1 requests. They answer only while the cutover switch is on (work-desktop-peer-1.1.test.ts).
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_LEGACY_UNSIGNED", "true");
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

describe("device-services desktop peer authority", () => {
  it("sets at the inclusive TTL cap and clears idempotently under the signed-in owner", async () => {
    const expected = { ok: true, deviceServiceId, enrollmentEpoch: 4, ...host };
    const r = route(expected);
    expect(await r.post(set)).toEqual({ status: 200, body: expected });
    expect(r.rpc).toHaveBeenCalledWith("work_desktop_peer", { p_owner: owner, p_input: set });
    for (const cleared of [true, false]) {
      const reply = { ok: true, cleared };
      expect(await route(reply).post(clear)).toEqual({ status: 200, body: reply });
    }
    const closed = route(null, false);
    expect((await closed.post(read)).status).toBe(503);
    expect(closed.rpc).not.toHaveBeenCalled();
    expect(await route({ error: "caller_denied" }).post(clear)).toEqual({ status: 403, body: { error: "caller_denied" } });
  });

  it("rejects invalid host, TTL and authority fields before SQL", async () => {
    const r = route(null);
    for (const patch of [{ expiresAtMs: now }, { expiresAtMs: now - 1 }, { expiresAtMs: now + 3_600_001 },
      { expiresAtMs: now + 0.5 }, { routeEpoch: 1e9 }, { routeEpoch: 0 }, { environmentId: "not-a-uuid" },
      { ownerPrincipal: owner }, { enrollmentEpoch: 4 }, { endpoint: "https://127.0.0.1" },
      { endpoint: "https://169.254.169.254" }, { endpoint: "https://evilatumplatform.com" },
      { endpoint: "http://a.trycloudflare.com" }, { endpoint: host.endpoint + ":443" }, { endpoint: host.endpoint + "/" }]) {
      expect(await r.post({ ...set, ...patch })).toEqual({ status: 400, body: { error: "invalid" } });
    }
    expect(await r.post({ ...mint, targetDeviceServiceId: deviceServiceId }))
      .toEqual({ status: 400, body: { error: "target_same_device" } });
    expect(r.rpc).not.toHaveBeenCalled();
  });

  it("fails closed for company hosts, policy failures and incomplete or misbound snapshots", async () => {
    expect(await route({ error: "company_host_restricted" }).post(set))
      .toEqual({ status: 403, body: { error: "company_host_restricted" } });
    const unavailable = { status: 503, body: { error: "desktop_peer_policy_unavailable" } };
    for (const op of [set, read, mint]) expect(await route(new Error("policy")).post(op)).toEqual(unavailable);
    for (const invalid of [null, { ...snapshot(peer), callerId: owner }, { ...snapshot(peer), ownerPrincipal: deviceServiceId },
      snapshot({ ...peer, companyRestricted: undefined }), snapshot({ ...peer, host: { ...peer.host, endpoint: "https://evil.test" } })]) {
      expect(await route(invalid).post(read)).toEqual(unavailable);
      expect(await route(invalid).post(mint)).toEqual(unavailable);
    }
  });

  it("returns a stable, sorted public projection and masks all four private fields together", async () => {
    const others = [{ companyRestricted: true }, { host: { ...peer.host, expiresAtMs: now } },
      { host: { ...peer.host, enrollmentEpoch: 6 } }, { host: null }, { livenessState: "sleeping", lastSeenAt: null }]
      .map((patch, i) => ({ ...peer, ...patch, deviceServiceId: targetDeviceServiceId.slice(0, -1) + (i + 4) }));
    const rows = [peer, ...others];
    const response = await route(snapshot(...rows)).post(read);
    expect(response.status).toBe(200);
    expect(await route(snapshot(...rows.reverse())).post(read)).toEqual(response);
    const { peers, revision } = response.body;
    expect(peers).toHaveLength(6);
    const v11 = await route(snapshot(...rows)).post({ ...read, contract: "1.1" });
    expect(v11.body.peers.map((row: { companyRestricted: boolean }) => row.companyRestricted))
      .toEqual([false, true, false, false, false, false]);
    expect(peers[0]).toEqual({ deviceServiceId: targetDeviceServiceId, displayName: "Mac", enrollmentEpoch: 7,
      livenessState: "online", lastSeenAt: peer.lastSeenAt, reachable: true, ...host });
    for (const row of peers.slice(1, 5)) {
      expect(row).toMatchObject({ reachable: false, endpoint: null, environmentId: null, routeEpoch: null, expiresAtMs: null });
      expect(row).not.toHaveProperty("companyRestricted");
    }
    expect(peers[5]).toMatchObject({ reachable: false, livenessState: "sleeping", lastSeenAt: null, ...host });
    expect((await route(snapshot()).post(read)).body).toEqual({ revision: expect.any(String), peers: [] });
    expect((await route(snapshot(peer)).post(read)).body.revision).not.toBe(revision);
  });

  it("refuses unknown, restricted, offline and unavailable targets before touching the signer", async () => {
    for (const [result, status, error] of [
      [snapshot(), 404, "target_unknown"],
      [snapshot({ ...peer, deviceServiceId: owner }), 404, "target_unknown"],
      [snapshot({ ...peer, companyRestricted: true, livenessState: "offline" }), 403, "company_host_restricted"],
      [snapshot({ ...peer, livenessState: "offline", host: null }), 409, "target_offline"],
      [snapshot({ ...peer, livenessState: "sleeping" }), 409, "target_offline"],
      [snapshot({ ...peer, host: null }), 409, "target_unavailable"],
      [snapshot({ ...peer, host: { ...peer.host, expiresAtMs: now } }), 409, "target_unavailable"],
      [snapshot({ ...peer, host: { ...peer.host, enrollmentEpoch: 8 } }), 409, "target_unavailable"],
      [snapshot(peer), 503, "desktop_peer_signer_unavailable"],
    ] as const) expect(await route(result).post(mint)).toEqual({ status, body: { error } });
  });
});

describe("desktop peer signer and public JWKS", () => {
  it("verifies real Ed25519 bytes against the published public key and pins every claim", async () => {
    const kid = configure();
    const response = await GET();
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toMatch(/^public, max-age=\d+$/u);
    const { keys } = await response.json();
    expect(keys).toEqual([{ kid, alg: "EdDSA", use: "sig", kty: "OKP", crv: "Ed25519", x: expect.any(String) }]);
    const r = route(snapshot(peer));
    const { status, body } = await r.post(mint);
    expect(status).toBe(200);
    expect(r.rpc).toHaveBeenCalledWith("work_desktop_peer", { p_owner: owner, p_input: mint });
    expect(body).toEqual({ assertion: expect.any(String), expiresAt: 1_800_000_090, endpoint: host.endpoint,
      environmentId: host.environmentId, targetDeviceServiceId, targetEnrollmentEpoch: 7, targetRouteEpoch: 9 });
    const [header, payload, signature] = body.assertion.split(".");
    const decode = (part: string) => JSON.parse(Buffer.from(part, "base64url").toString());
    expect(decode(header)).toEqual({ alg: "EdDSA", typ: "atum-work-desktop-peer+jwt", kid });
    expect(decode(payload)).toEqual({
      iss: "https://api.atumplatform.com", aud: "atum-work-desktop-peer:" + targetDeviceServiceId,
      sub: owner, iat: 1_800_000_000, exp: body.expiresAt, jti: expect.stringMatching(/^[0-9a-f-]{36}$/u),
      caller: { id: deviceServiceId, epoch: 4 }, target: { id: targetDeviceServiceId, epoch: 7, route: 9 },
      env: host.environmentId,
    });
    expect(verify(null, Buffer.from(header + "." + payload), createPublicKey({ key: keys[0], format: "jwk" }),
      Buffer.from(signature, "base64url"))).toBe(true);
    expect((await r.post(mint)).body.assertion).not.toBe(body.assertion);
    vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_ISSUER", "https://api.test");
    expect(workDesktopPeerAssertionSigner(process.env).issuer).toBe("https://api.test");
  });

  it("never falls back to Connect or phone and rejects malformed configuration on both routes", async () => {
    configure("ATUM_CONNECT");
    configure("ATUM_WORK_PHONE");
    vi.stubEnv("ATUM_CONNECT_ASSERTION_ISSUER", "https://api.test");
    vi.stubEnv("ATUM_CONNECT_ASSERTION_AUDIENCE", "https://relay.test");
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_ISSUER", "https://api.test");
    const unavailable = async () => {
      const response = await GET();
      expect(response.status).toBe(503);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ error: "unavailable" });
      expect(await route(snapshot(peer)).post(mint)).toEqual({ status: 503, body: { error: "desktop_peer_signer_unavailable" } });
    };
    await unavailable();
    for (const [key, value] of [["KEY_ID", "wrong"], ["PRIVATE_KEY", "bad"], ["ISSUER", "http://api.test"],
      ["ISSUER", "https://api.test/path"], ["ISSUER", " https://api.test"], ["ISSUER", ""]] as const) {
      configure();
      vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_" + key, value);
      await unavailable();
    }
  });
});
