// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

const session = vi.hoisted(() => ({ client: null as unknown }));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => session.client }));

import { registryReadiness } from "@/lib/app-registry-readiness";
import { RIVER, registryFixture, sha256 } from "@/lib/__tests__/app-registry-fixture";
import { GET } from "./route";

const ADMIN = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const auth = (userId: string | null) => ({ auth: { getUser: async () => ({ data: { user: userId ? { id: userId } : null } }) } });
const COMMIT = "0123456789abcdef0123456789abcdef01234567";

function deployment(mode = "enforce") {
  const f = registryFixture({ mode });
  const environment: Record<string, string | undefined> = {
    ...f.environment, ATUM_SHELL_BUILD_COMMIT: COMMIT, SUPABASE_SERVICE_ROLE_KEY: "service-role-secret",
  };
  return { f, environment, read: (userId: string | null = ADMIN) => registryReadiness({ auth: auth(userId), adminIds: ADMIN, environment }) };
}

beforeEach(() => { session.client = null; });

describe("GET /api/admin/apps/registry/readiness", () => {
  it.each([["an unauthenticated caller", null], ["a signed-in non-admin", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"]])(
    "answers %s with the 404 an unknown path gets, and no configuration", async (_name, userId) => {
      const response = await deployment().read(userId);
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: "not_found" });
      expect(response.headers.get("cache-control")).toBe("no-store");
    });

  it("is unavailable, not open, when there is no session client", async () => {
    const { environment } = deployment();
    const response = await registryReadiness({ auth: null, adminIds: ADMIN, environment });
    expect([response.status, await response.json()]).toEqual([503, { error: "temporarily_unavailable" }]);
  });

  it("gives an admin exactly the readiness fields, and nothing secret", async () => {
    const { f, environment, read } = deployment();
    const response = await read();
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const text = await response.text();
    expect(JSON.parse(text)).toEqual({
      ready: true,
      reason: null,
      mode: "enforce",
      environment: RIVER.environment,
      project: RIVER.project,
      trust_generation: sha256(environment.ATUM_APP_REGISTRY_TRUST!),
      key_ids: ["reg-test-a", "reg-test-b"],
      signing_key_ids: ["reg-test-a"],
      legacy_allowlist_not_after: "2027-03-01T00:00:00Z",
      build_commit: COMMIT,
      statement_profile: "atum.app-registration-approval/1",
    });
    // Key ids only: no public key, no configuration text, no other environment value.
    for (const secret of [f.keys.a.publicKey, f.keys.b.publicKey, "service-role-secret", "provider-secret", "public_key", "revoked_approvals"]) {
      expect(text).not.toContain(secret);
    }
  });

  it("reports a new trust generation for any edit of the configured text", async () => {
    const { environment, read } = deployment();
    const before = (await (await read()).json()).trust_generation;
    environment.ATUM_APP_REGISTRY_TRUST = `${environment.ATUM_APP_REGISTRY_TRUST} `;
    expect((await (await read()).json()).trust_generation).not.toBe(before);
  });

  it.each([
    ["shadow", "{", "registry_trust_config_invalid"],
    ["enforce", undefined, "registry_trust_config_invalid"],
    ["enforced", "valid", "registry_mode_invalid"],
  ])("fails the check in mode %s with trust %j: %s", async (mode, trust, reason) => {
    const { environment, read } = deployment(mode);
    if (trust === undefined) delete environment.ATUM_APP_REGISTRY_TRUST;
    else if (trust !== "valid") environment.ATUM_APP_REGISTRY_TRUST = trust;
    const response = await read();
    expect(response.status).toBe(503);
    expect(await response.json()).toMatchObject({
      ready: false, reason, mode: mode === "enforced" ? "invalid" : mode, statement_profile: "atum.app-registration-approval/1",
      ...(trust === "valid" ? {} : { environment: null, project: null, trust_generation: null, key_ids: [], signing_key_ids: [] }),
    });
  });

  it("off needs no trust configuration, and reports one that is staged ahead of the cutover", async () => {
    const staged = deployment("off");
    expect(await (await staged.read()).json()).toMatchObject({ ready: true, mode: "off", project: RIVER.project, key_ids: ["reg-test-a", "reg-test-b"] });
    const bare = deployment("off");
    delete bare.environment.ATUM_APP_REGISTRY_MODE;
    delete bare.environment.ATUM_APP_REGISTRY_TRUST;
    const response = await bare.read();
    expect([response.status, await response.json()]).toEqual([200, expect.objectContaining({
      ready: true, reason: null, mode: "off", environment: null, project: null, trust_generation: null, key_ids: [],
    })]);
  });

  it("reports an unknown build commit as null, never a guess", async () => {
    const { environment, read } = deployment();
    environment.ATUM_SHELL_BUILD_COMMIT = "main";
    expect((await (await read()).json()).build_commit).toBeNull();
    delete (environment as Record<string, string | undefined>).ATUM_SHELL_BUILD_COMMIT;
    (environment as Record<string, string | undefined>).VERCEL_GIT_COMMIT_SHA = COMMIT;
    expect((await (await read()).json()).build_commit).toBe(COMMIT);
  });

  it("the route handler uses the session client and the configured admin list", async () => {
    expect((await GET()).status).toBe(503);
    session.client = auth("bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb");
    expect((await GET()).status).toBe(404);
    vi.stubEnv("ATUM_ADMIN_USER_IDS", ADMIN);
    session.client = auth(ADMIN);
    const response = await GET();
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ ready: true, mode: "off" });
    vi.unstubAllEnvs();
  });
});
