// @vitest-environment node
import { createHash, randomBytes } from "node:crypto";
import { describe, expect, it } from "vitest";
import { authenticateSupervisor } from "../connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "../connection-device-flow.ts";
import { CloudAuthorityError } from "../cloud-execution-authority.ts";
import type { Rpc } from "../matrix-authority.ts";
import {
  GOOGLE_CONNECTION_PROFILE,
  GOOGLE_SCOPES,
  googleConnectionAuthority,
  sealGoogleCredential,
} from "../google-connection-authority.ts";
import {
  HOST_GOOGLE_INDEX_DENIAL_HEADER,
  HOST_GOOGLE_INDEX_DENIAL_REASON,
  hostGoogleDriveIndexCheck,
  hostGoogleDriveIndexToken,
} from "../host-google.ts";

const owner = "47300000-0000-4000-8000-000000000011";
const agent = "47300000-0000-4000-8000-000000000012";
const computer = "47300000-0000-4000-8000-000000000013";
const incarnation = "47300000-0000-4000-8000-000000000014";
const runtime = "synthetic-drive-index-runtime";
const processId = "b".repeat(64);
const binding = {
  owner,
  agent,
  computer,
  incarnation,
  generation: 1,
  audience: "owner",
  runtime: "hermes",
  state: "active",
  desired: "running",
};

function hostFixture() {
  const state = { binding: { ...binding }, revoked: false, allowed: true };
  const authenticate = authenticateSupervisor({
    enrollments: async () =>
      state.allowed
        ? [{
            computer,
            incarnation,
            owners: [owner],
            digest: createHash("sha256").update("synthetic-host-secret").digest("hex"),
          }]
        : [],
    checkRuntime: async (credential) => {
      expect(credential).toBe(runtime);
      if (state.revoked) throw new BoundaryError(403);
      return state.binding;
    },
  });
  return { state, authenticate };
}

function post(path: string, body: unknown, headers: Record<string, string> = {}, query = "") {
  return new Request(`https://shell.test/api/matrix/v1/cloud/host/${path}${query}`, {
    method: "POST",
    headers: {
      [bridgeHeader]: bridgeVersion,
      authorization: "Bearer synthetic-host-secret",
      "x-atum-computer": computer,
      "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime,
      "content-type": "application/json",
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function envelope(extra: Record<string, unknown> = {}) {
  return {
    owner,
    agent,
    generation: 1,
    operationId: "gdrive-index-op-1",
    processCredentialId: processId,
    ...extra,
  };
}

function authorityFixture({
  scopes = [...GOOGLE_SCOPES],
  revision = 7,
  confirmed = true,
  googleResponse = undefined as Response | undefined,
} = {}) {
  const key = randomBytes(32);
  const env = {
    ATUM_MATRIX_GOOGLE_ENABLED: "true",
    ATUM_GOOGLE_WEB_CLIENT_ID: "client-id",
    ATUM_GOOGLE_WEB_CLIENT_SECRET: "client-secret",
    ATUM_GOOGLE_REDIRECT_URI: "https://shell.test/api/matrix/v1/google/callback",
    GOOGLE_GRANT_SEALING_KEY: key.toString("base64url"),
  };
  const sealed = sealGoogleCredential("refresh-secret-never-leaves-shell", key, "refresh", owner, undefined);
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const fetchCalls: string[] = [];
  let confirmState = confirmed;
  let currentRevision = revision;

  const rpc: Rpc = async (name, args) => {
    rpcCalls.push({ name, args });
    if (name === "agent_runtime_google_prepare") {
      return {
        ownerPrincipal: owner,
        agentPrincipal: agent,
        revision: currentRevision,
        refreshCiphertext: sealed,
        keyVersion: 1,
        scopes,
        latchedAt: 0,
      };
    }
    if (name === "agent_runtime_google_confirm") {
      return confirmState && args.p_revision === currentRevision;
    }
    throw new Error(`unexpected rpc ${name}`);
  };

  const fetchImpl = (async (_url: unknown, init?: RequestInit) => {
    fetchCalls.push(String(init?.body ?? ""));
    return googleResponse ?? Response.json({
      access_token: "ya29.drive-index-access-token-1234567890",
      token_type: "Bearer",
      expires_in: 1800,
      scope: GOOGLE_SCOPES.join(" "),
    });
  }) as typeof fetch;

  const authority = googleConnectionAuthority(rpc, {
    env: () => env,
    fetchImpl,
    now: () => 2_000_000,
  });

  return {
    authority,
    rpcCalls,
    fetchCalls,
    setConfirmed: (value: boolean) => { confirmState = value; },
    setRevision: (value: number) => { currentRevision = value; },
  };
}

describe("host Google Drive index broker", () => {
  it("mints a short-lived access token with connectionRevision and confirms it without leaking refresh tokens", async () => {
    const host = hostFixture();
    const auth = authorityFixture({ revision: 9 });
    const handleToken = hostGoogleDriveIndexToken({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexToken: auth.authority.hostDriveIndexToken,
    });
    const handleCheck = hostGoogleDriveIndexCheck({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexCheck: auth.authority.hostDriveIndexCheck,
    });

    const tokenRes = await handleToken(post("google-drive-index/token", envelope()));
    expect(tokenRes.status).toBe(200);
    expect(tokenRes.headers.get(bridgeHeader)).toBe(bridgeVersion);
    const tokenBody = await tokenRes.json() as Record<string, unknown>;
    expect(tokenBody.profile).toBe(GOOGLE_CONNECTION_PROFILE);
    expect(tokenBody.state).toBe("active");
    expect(tokenBody.accessToken).toBe("ya29.drive-index-access-token-1234567890");
    expect(tokenBody.expiresAt).toBe(2_000_000 + 1_800_000);
    expect(tokenBody.connectionRevision).toBe(9);
    expect(tokenBody.modelPolicy).toBe("google_protected_only");
    expect(tokenBody.scopes).toEqual([...GOOGLE_SCOPES]);
    expect(JSON.stringify(tokenBody)).not.toContain("refresh");
    expect(auth.fetchCalls[0]).toContain("refresh_token=refresh-secret-never-leaves-shell");
    expect(auth.rpcCalls.map(c => c.name)).toEqual(["agent_runtime_google_prepare", "agent_runtime_google_confirm"]);
    expect(auth.rpcCalls[0]?.args).toEqual({ p_credential: runtime });
    expect(auth.rpcCalls[1]?.args).toEqual({ p_credential: runtime, p_revision: 9 });

    const checkRes = await handleCheck(post("google-drive-index/check", envelope({ connectionRevision: 9 })));
    expect(checkRes.status).toBe(200);
    expect(await checkRes.json()).toEqual({
      profile: GOOGLE_CONNECTION_PROFILE,
      state: "active",
      connectionRevision: 9,
      modelPolicy: "google_protected_only",
    });
  });

  it("refuses with 403 when drive.readonly (and drive) scope is missing without contacting Google", async () => {
    const host = hostFixture();
    const scopesWithoutDrive = GOOGLE_SCOPES.filter(
      s => s !== "https://www.googleapis.com/auth/drive.readonly" && s !== "https://www.googleapis.com/auth/drive",
    );
    const auth = authorityFixture({ scopes: scopesWithoutDrive });

    await expect(auth.authority.hostDriveIndexToken(runtime)).rejects.toSatisfy(
      (err: unknown) => err instanceof CloudAuthorityError && err.status === 403 && err.reason === "not_eligible",
    );
    expect(auth.fetchCalls).toEqual([]);

    const handleToken = hostGoogleDriveIndexToken({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexToken: auth.authority.hostDriveIndexToken,
    });
    const res = await handleToken(post("google-drive-index/token", envelope()));
    expect(res.status).toBe(403);
    expect(res.headers.get(bridgeHeader)).toBe(bridgeVersion);
    expect(res.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBe(HOST_GOOGLE_INDEX_DENIAL_REASON);
    expect(await res.json()).toEqual({ state: "refused" });
    expect(auth.fetchCalls).toEqual([]);
  });

  it("refuses with 403 on stale revision, disconnect, or opt-out during check and token confirm", async () => {
    const host = hostFixture();
    const auth = authorityFixture({ revision: 5 });
    const handleCheck = hostGoogleDriveIndexCheck({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexCheck: auth.authority.hostDriveIndexCheck,
    });

    // Revision rotated from 5 -> 6 while indexing was in flight.
    auth.setRevision(6);
    const staleRes = await handleCheck(post("google-drive-index/check", envelope({ connectionRevision: 5 })));
    expect(staleRes.status).toBe(403);
    expect(staleRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBe(HOST_GOOGLE_INDEX_DENIAL_REASON);
    expect(await staleRes.json()).toEqual({ state: "refused" });

    // Connection disconnected / source gate opted out.
    auth.setConfirmed(false);
    const disconnectedRes = await handleCheck(post("google-drive-index/check", envelope({ connectionRevision: 6 })));
    expect(disconnectedRes.status).toBe(403);
    expect(disconnectedRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBe(HOST_GOOGLE_INDEX_DENIAL_REASON);
    expect(await disconnectedRes.json()).toEqual({ state: "refused" });

    // Token confirm rejects when eligibility flips mid-mint.
    const handleToken = hostGoogleDriveIndexToken({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexToken: auth.authority.hostDriveIndexToken,
    });
    const midFlipRes = await handleToken(post("google-drive-index/token", envelope()));
    expect(midFlipRes.status).toBe(403);
    expect(midFlipRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBe(HOST_GOOGLE_INDEX_DENIAL_REASON);
    expect(await midFlipRes.json()).toEqual({ state: "refused" });
  });

  it("refuses revoked or replaced host bearers mid-flight on both token and check", async () => {
    const hostA = hostFixture();
    const handleToken = hostGoogleDriveIndexToken({
      authenticateSupervisor: hostA.authenticate,
      hostDriveIndexToken: async () => {
        hostA.state.revoked = true;
        return {
          profile: GOOGLE_CONNECTION_PROFILE,
          state: "active",
          accessToken: "ya29.must-never-be-released-123456",
          expiresAt: 9_999_999,
          connectionRevision: 3,
          scopes: [...GOOGLE_SCOPES],
        };
      },
    });
    const tokenRes = await handleToken(post("google-drive-index/token", envelope()));
    expect(tokenRes.status).toBe(403);
    expect(tokenRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBeNull();
    expect(await tokenRes.json()).toEqual({ state: "refused" });

    const hostB = hostFixture();
    const handleCheck = hostGoogleDriveIndexCheck({
      authenticateSupervisor: hostB.authenticate,
      hostDriveIndexCheck: async () => {
        hostB.state.revoked = true;
        return {
          profile: GOOGLE_CONNECTION_PROFILE,
          state: "active",
          connectionRevision: 3,
          modelPolicy: "google_protected_only",
        };
      },
    });
    const checkRes = await handleCheck(post("google-drive-index/check", envelope({ connectionRevision: 3 })));
    expect(checkRes.status).toBe(403);
    expect(checkRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBeNull();
    expect(await checkRes.json()).toEqual({ state: "refused" });

    // Unrecognized host enrollment or mid-flight runtime revocation during Google check MUST NOT emit denial header.
    const hostUnenrolled = hostFixture();
    hostUnenrolled.state.allowed = false;
    let googleCalled = 0;
    const handleUnenrolled = hostGoogleDriveIndexToken({
      authenticateSupervisor: hostUnenrolled.authenticate,
      hostDriveIndexToken: async () => {
        googleCalled += 1;
        throw new CloudAuthorityError(403, "not_eligible");
      },
    });
    const unenrolledRes = await handleUnenrolled(post("google-drive-index/token", envelope()));
    expect(unenrolledRes.status).toBe(403);
    expect(unenrolledRes.headers.get(bridgeHeader)).toBe(bridgeVersion);
    expect(unenrolledRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBeNull();
    expect(await unenrolledRes.json()).toEqual({ state: "refused" });
    expect(googleCalled).toBe(0);

    const hostMidRevoked = hostFixture();
    const handleMidRevoked = hostGoogleDriveIndexCheck({
      authenticateSupervisor: hostMidRevoked.authenticate,
      hostDriveIndexCheck: async () => {
        hostMidRevoked.state.revoked = true;
        throw new CloudAuthorityError(403, "not_eligible");
      },
    });
    const midRevokedRes = await handleMidRevoked(post("google-drive-index/check", envelope({ connectionRevision: 3 })));
    expect(midRevokedRes.status).toBe(403);
    expect(midRevokedRes.headers.get(HOST_GOOGLE_INDEX_DENIAL_HEADER)).toBeNull();
    expect(await midRevokedRes.json()).toEqual({ state: "refused" });
  });

  it("rejects invalid revision payloads and fails closed if any refresh token field appears", async () => {
    const host = hostFixture();
    let checkCalled = 0;
    const handleCheck = hostGoogleDriveIndexCheck({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexCheck: async () => {
        checkCalled += 1;
        return { state: "active", connectionRevision: 1 };
      },
    });

    for (const bad of [0, -1, 1.5, "2", null, undefined]) {
      const res = await handleCheck(post("google-drive-index/check", envelope({ connectionRevision: bad })));
      expect(res.status).toBe(400);
    }
    expect(checkCalled).toBe(0);

    // Defense in depth: even if a downstream dependency leaked a refresh field, route refuses with 503.
    const leakyHandle = hostGoogleDriveIndexToken({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexToken: async () => ({
        accessToken: "ya29.leak-test-token-1234567890",
        connectionRevision: 2,
        scopes: [...GOOGLE_SCOPES],
        refreshToken: "must-never-exit",
      }),
    });
    const leakyRes = await leakyHandle(post("google-drive-index/token", envelope()));
    expect(leakyRes.status).toBe(503);
    expect(await leakyRes.json()).toEqual({ state: "unavailable" });
  });

  it("propagates Retry-After on Google 429 rate limits while keeping exact { state: 'unavailable' } body", async () => {
    const host = hostFixture();
    const auth = authorityFixture({
      googleResponse: new Response(JSON.stringify({ error: "invalid_grant" }), {
        status: 429,
        headers: { "retry-after": "33" },
      }),
    });
    const handleToken = hostGoogleDriveIndexToken({
      authenticateSupervisor: host.authenticate,
      hostDriveIndexToken: auth.authority.hostDriveIndexToken,
    });
    const res = await handleToken(post("google-drive-index/token", envelope()));
    expect(res.status).toBe(503);
    expect(res.headers.get("retry-after")).toBe("33");
    expect(await res.json()).toEqual({ state: "unavailable" });
    expect(auth.rpcCalls.map(c => c.name)).toEqual(["agent_runtime_google_prepare"]);
  });
});
