// @vitest-environment node
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  WorkDesktopPeerAssertionClaims11Schema, workDesktopPeerBodyDigest, workDesktopPeerProofBytes,
  type WorkDesktopPeerProofPayload,
} from "@atum/protocol";
import { matrixDeviceServices } from "../device-services";

const OWNER = "06570000-0000-4000-8000-000000000001";
const CALLER = "06570000-0000-4000-8000-000000000002";
const TARGET = "06570000-0000-4000-8000-000000000003";
const ENVIRONMENT = "06570000-0000-4000-8000-000000000004";
const ASSERTION = "06570000-0000-4000-8000-000000000005";
const PHONE = "06570000-0000-4000-8000-000000000006";
const MAS_USER = "01JDRVCMPNXQ7R8S9T0V2W0001";
const CLIENT = "01M4AFFPZJKYKMRFVGWZ1GP3FJ";
const SESSION = "01JDRVCMPNXQ7R8S9T0V2W0007";
const NOW = 1_800_000_000_789;
const EPOCH = 4;

const keys = generateKeyPairSync("ec", { namedCurve: "P-256" });
const stranger = generateKeyPairSync("ec", { namedCurve: "P-256" });
const spki = keys.publicKey.export({ format: "der", type: "spki" });
const KEY_ID = createHash("sha256").update(spki).digest("base64url");
const identity = { deviceServiceId: CALLER, enrollmentEpoch: EPOCH, identityKey: spki.toString("base64url"),
  identityKeyId: KEY_ID, state: "active" };

const host = { endpoint: "https://my-mac.trycloudflare.com", environmentId: ENVIRONMENT, routeEpoch: 9, expiresAtMs: NOW + 3_600_000 };
const set = { operation: "work_desktop_peer_host_set", deviceServiceId: CALLER, ...host };
const clear = { operation: "work_desktop_peer_host_clear", deviceServiceId: CALLER };
const mint = { operation: "work_desktop_peer_assertion_mint", deviceServiceId: CALLER, targetDeviceServiceId: TARGET };
const binding = { assertionId: ASSERTION, callerKind: "desktop", callerId: TARGET, callerEpoch: 7,
  targetEnrollmentEpoch: EPOCH, routeEpoch: 9, environmentId: ENVIRONMENT };
const phone = { ...binding, callerKind: "mobile", callerId: PHONE, callerEpoch: 0 };
const check = { operation: "work_desktop_peer_check", deviceServiceId: CALLER, binding };
const snapshot = { ownerPrincipal: OWNER, callerId: CALLER, callerEpoch: EPOCH, peers: [{
  deviceServiceId: TARGET, displayName: "Mac", enrollmentEpoch: 7, livenessState: "online",
  lastSeenAt: "2026-12-17T00:00:00Z", companyRestricted: false, host: { ...host, enrollmentEpoch: 7 },
}] };

function signed(body: Record<string, unknown>, patch: Partial<WorkDesktopPeerProofPayload> = {}, key = keys.privateKey) {
  const request = { ...body, contract: "1.1" };
  const payload = {
    operation: body.operation, owner: OWNER, deviceServiceId: CALLER, enrollmentEpoch: EPOCH,
    bodyDigest: workDesktopPeerBodyDigest(request), nonce: "n".repeat(22), expiresAt: Math.floor(NOW / 1000) + 60, ...patch,
  } as WorkDesktopPeerProofPayload;
  const signature = sign("sha256", workDesktopPeerProofBytes(payload), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return { ...request, proof: { payload, signature } };
}

function route(answer: unknown, options: { identity?: unknown; adminRead?: (route: string) => Promise<unknown>; audience?: string } = {}) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    const value = name === "work_phone_device_identity" ? ("identity" in options ? options.identity : identity)
      : name === "roster_policy_effective" ? { audience: options.audience ?? "internal" } : answer;
    if (value instanceof Error) throw value;
    return value;
  };
  const handle = matrixDeviceServices(rpc, {
    open: () => true,
    mas: () => {
      if (!options.adminRead) throw new Error("unexpected MAS");
      return { adminRead: options.adminRead } as never;
    },
  });
  const post = async (body: unknown) => {
    const response = await handle({ principal: OWNER, issuer: "https://auth.test/", subject: MAS_USER },
      new Request("https://api.test/api/matrix/v1/device-services", {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
      }), "device-services");
    return { status: response.status, body: await response.json() };
  };
  return { post, calls, applied: () => calls.filter(call => call.name.startsWith("work_desktop_peer")) };
}
const refused = (status: number, error: string) => ({ status, body: { error } });

beforeEach(() => {
  vi.spyOn(Date, "now").mockReturnValue(NOW);
  const pair = generateKeyPairSync("ed25519");
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_PRIVATE_KEY", pair.privateKey.export({ format: "jwk" }).d!);
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_KEY_ID",
    createHash("sha256").update(pair.publicKey.export({ format: "der", type: "spki" })).digest("base64url"));
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_ISSUER", undefined);
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_LEGACY_UNSIGNED", undefined);
  vi.stubEnv("ATUM_WORK_PHONE_ENABLED", "true");
  vi.stubEnv("ATUM_WORK_PHONE_AUDIENCE", undefined);
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

describe("possession proof for host control and minting", () => {
  it("retires unsigned writes, keeps the directory read, and opens only for the exact cutover value", async () => {
    for (const body of [set, clear, mint, { ...mint, contract: "1.1" }, { ...check, contract: "1.1" }, check]) {
      const r = route(snapshot);
      expect(await r.post(body)).toEqual(refused(403, "proof_required"));
      expect(r.calls).toEqual([]);
    }
    vi.stubEnv("ATUM_WORK_DESKTOP_PEER_LEGACY_UNSIGNED", "1");
    expect(await route(snapshot).post(mint)).toEqual(refused(403, "proof_required"));
    expect((await route(snapshot).post({ operation: "work_desktop_peers_read", deviceServiceId: CALLER })).status).toBe(200);
  });

  it("sends the verified proof and only the request body to the one transactional RPC", async () => {
    const reply = { ok: true, deviceServiceId: CALLER, enrollmentEpoch: EPOCH, ...host };
    const r = route(reply);
    const request = signed(set);
    expect(await r.post(request)).toEqual({ status: 200, body: reply });
    expect(r.calls).toEqual([
      { name: "work_phone_device_identity", args: { p_owner: OWNER, p_device_service: CALLER } },
      { name: "work_desktop_peer_signed", args: { p_owner: OWNER, p_input: set, p_proof: request.proof.payload,
        p_verified_key_id: KEY_ID, p_assertion_id: null } },
    ]);
    expect(await route({ ok: true, cleared: true }).post(signed(clear))).toEqual({ status: 200, body: { ok: true, cleared: true } });
    expect(await route({ ...reply, enrollmentEpoch: EPOCH + 1 }).post(request)).toEqual(refused(503, "desktop_peer_policy_unavailable"));
  });

  it("refuses a proof for another owner, Mac, epoch, operation, body, time or key before SQL applies anything", async () => {
    const seconds = Math.floor(NOW / 1000);
    const good = signed(mint);
    const cases: unknown[] = [
      signed(mint, { owner: PHONE }), signed(mint, { deviceServiceId: TARGET }), signed(mint, { enrollmentEpoch: EPOCH + 1 }),
      signed(mint, { operation: "work_desktop_peer_host_clear" }), signed(mint, { bodyDigest: "0".repeat(64) }),
      signed(mint, { expiresAt: seconds }), signed(mint, { expiresAt: seconds + 122 }),
      signed(mint, {}, stranger.privateKey),
      { ...good, targetDeviceServiceId: PHONE },
      { ...good, proof: { ...good.proof, payload: { ...good.proof.payload, nonce: "m".repeat(22) } } },
    ];
    for (const body of cases) {
      const r = route(snapshot);
      expect(await r.post(body)).toEqual(refused(403, "bad_proof"));
      expect(r.applied()).toEqual([]);
    }
    for (const row of [null, { ...identity, state: "revoked" }, { ...identity, enrollmentEpoch: EPOCH + 1 }]) {
      const r = route(snapshot, { identity: row });
      expect(await r.post(good)).toEqual(refused(403, "bad_proof"));
      expect(r.applied()).toEqual([]);
    }
    expect(await route(snapshot, { identity: new Error("db") }).post(good)).toEqual(refused(503, "desktop_peer_policy_unavailable"));
    expect(await route(snapshot).post({ ...good, callerKind: "mobile" })).toEqual(refused(400, "invalid"));
  });

  it("passes on the refusals SQL decides under lock, a replayed nonce among them", async () => {
    for (const [error, status] of [["proof_replayed", 409], ["bad_proof", 403], ["caller_denied", 403], ["company_host_restricted", 403]] as const) {
      expect(await route({ error }).post(signed(mint))).toEqual(refused(status, error));
    }
    expect(await route(new Error("db")).post(signed(mint))).toEqual(refused(503, "desktop_peer_policy_unavailable"));
    expect(await route({ ...snapshot, callerEpoch: EPOCH + 1 }).post(signed(mint))).toEqual(refused(503, "desktop_peer_policy_unavailable"));
  });

  it("accepts exactly the contract's valid signature vectors", async () => {
    const pack = JSON.parse(readFileSync(new URL("../../../../../spec/work-desktop-peer/v1.1/proof-vectors.json", import.meta.url), "utf8"));
    vi.spyOn(Date, "now").mockReturnValue(pack.now * 1000);
    for (const { name, valid, request } of pack.vectors) {
      const { deviceServiceId, enrollmentEpoch, owner } = request.proof.payload;
      const calls: string[] = [];
      const handle = matrixDeviceServices(async (rpc) => {
        calls.push(rpc);
        return rpc === "work_phone_device_identity"
          ? { ...identity, deviceServiceId, enrollmentEpoch, identityKey: pack.identityKey } : { error: "caller_denied" };
      }, { open: () => true, mas: () => { throw new Error("unexpected MAS"); } });
      const response = await handle({ principal: owner, issuer: "https://auth.test/", subject: MAS_USER },
        new Request("https://api.test/api/matrix/v1/device-services", { method: "POST",
          headers: { "content-type": "application/json" }, body: JSON.stringify(request) }), "device-services");
      expect(await response.json(), name).toEqual({ error: valid ? "caller_denied" : "bad_proof" });
      expect(calls.some(rpc => rpc.startsWith("work_desktop_peer")), name).toBe(valid);
    }
  });

  it("signs a desktop caller under the assertion id SQL recorded", async () => {
    const r = route(snapshot);
    const { status, body } = await r.post(signed(mint));
    expect(status).toBe(200);
    const claims = WorkDesktopPeerAssertionClaims11Schema.parse(JSON.parse(
      Buffer.from(body.assertion.split(".")[1], "base64url").toString()));
    expect(claims.caller).toEqual({ id: CALLER, epoch: EPOCH, kind: "desktop" });
    expect(claims.jti).toBe(r.applied()[0]!.args.p_assertion_id);
  });
});

describe("the target's online check", () => {
  const live = { ownerPrincipal: OWNER, binding, session: null };
  const reference = { masUser: MAS_USER, clientId: CLIENT, sessionIds: [SESSION] };
  const livePhone = { ownerPrincipal: OWNER, binding: phone, session: reference };
  const mas = (active: boolean) => async (path: string) => path.includes("/users/")
    ? { data: { type: "user", id: MAS_USER, attributes: { locked_at: null, deactivated_at: null } } }
    : { data: active ? [{ type: "oauth2-session", id: SESSION, attributes: { user_id: MAS_USER, client_id: CLIENT, finished_at: null, scope: "openid" } }] : [], links: {} };

  it("answers for a live desktop binding, signed by the target itself", async () => {
    const r = route(live);
    expect(await r.post(signed(check))).toEqual({ status: 200, body: { ok: true, assertionId: ASSERTION, checkedAtMs: NOW } });
    expect(r.applied()).toEqual([{ name: "work_desktop_peer_check",
      args: { p_owner: OWNER, p_target: CALLER, p_binding: binding, p_verified_key_id: KEY_ID } }]);
  });

  it("separates a confirmed removal from an outage", async () => {
    for (const [error, status] of [["binding_revoked", 403], ["company_host_restricted", 403], ["caller_denied", 403],
      ["target_unavailable", 409], ["bad_proof", 403]] as const) {
      expect(await route({ error }).post(signed(check))).toEqual(refused(status, error));
    }
    const stale = { ...check, binding: { ...binding, targetEnrollmentEpoch: EPOCH - 1 } };
    const r = route(live);
    expect(await r.post(signed(stale))).toEqual(refused(403, "binding_revoked"));
    expect(r.applied()).toEqual([]);
    for (const answer of [new Error("db"), null, { ...live, ownerPrincipal: PHONE }, { ...live, binding: { ...binding, routeEpoch: 10 } },
      { ...live, session: reference }, { ownerPrincipal: OWNER, binding }, { error: "new_reason" }]) {
      expect(await route(answer).post(signed(check))).toEqual(refused(503, "desktop_peer_policy_unavailable"));
    }
  });

  it("re-reads the phone session for a mobile binding and never returns the reference", async () => {
    const body = signed({ ...check, binding: phone });
    expect(await route(livePhone, { adminRead: mas(true) }).post(body))
      .toEqual({ status: 200, body: { ok: true, assertionId: ASSERTION, checkedAtMs: NOW } });
    expect(await route(livePhone, { adminRead: mas(false) }).post(body)).toEqual(refused(403, "binding_revoked"));
    expect(await route(livePhone, { adminRead: mas(true), audience: "public" }).post(body)).toEqual(refused(403, "capability_off"));
    const unavailable = refused(503, "desktop_peer_policy_unavailable");
    expect(await route(livePhone).post(body)).toEqual(unavailable);
    expect(await route(livePhone, { adminRead: async () => { throw new Error("mas"); } }).post(body)).toEqual(unavailable);
    expect(await route({ ...livePhone, session: null }).post(body)).toEqual(unavailable);
  });

  it("rejects a binding whose kind and epoch disagree", async () => {
    for (const patch of [{ callerKind: "mobile" }, { callerEpoch: 0 }]) {
      expect(await route(live).post(signed({ ...check, binding: { ...binding, ...patch } }))).toEqual(refused(400, "invalid"));
    }
  });
});
