// @vitest-environment node
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { GET as nativeMe } from "@/app/api/matrix/v1/me/route";
import { GET as browserMe } from "@/app/api/matrix/web/v1/me/route";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const nativeDrive = matrixV1RouteHandler("drive/account", "POST");
import { POST as browserDrive } from "@/app/api/matrix/web/v1/drive/account/route";
const agentIdentity = matrixV1RouteHandler("local-hermes/identity", "POST");

const mas = vi.hoisted(() => ({
  introspect: vi.fn(),
  userMatrixId: vi.fn(),
  userProfile: vi.fn(),
  userStatus: vi.fn(),
}));
const rpc = vi.hoisted(() => vi.fn());
vi.mock("server-only", () => ({}));
vi.mock("../supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc }) }),
}));
vi.mock("../matrix-authority", async original => ({
  ...await original<typeof import("../matrix-authority")>(),
  masAuthority: () => mas,
}));

const issuer = "https://auth.atumplatform.com/";
const origin = new URL(issuer).origin;
const first = { issuer, subject: "fixture-person-one", principal: "18000000-0000-4000-8000-000000000001" };
const second = { issuer, subject: "fixture-person-two", principal: "18000000-0000-4000-8000-000000000002" };
const extras = { handle: "fixture_handle", future: { accessToken: "synthetic-sentinel" } };
const executor = "18000000-0000-4000-8000-0000000000ab";
const agent = { executorId: executor, agentPrincipal: "18000000-0000-4000-8000-000000000004",
  userId: "@fixture_agent:atumplatform.com", deviceId: "FIXTURE_DEVICE", initializer: true };
const iosDomain = "fixture-ios-domain";
const webDomain = "fixture-web-domain";
const environment = {
  ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: issuer,
  ATUM_MATRIX_NATIVE_CLIENT_ID: "fixture-mac-domain",
  ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: iosDomain, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: "fixture-ios-matrix",
  ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "fixture-introspection", ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "fixture-only",
  ATUM_MATRIX_OPERATOR_CLIENT_ID: "fixture-operator", ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "fixture-only",
  ATUM_MATRIX_ADMIN_BASE_URL: origin, ATUM_MATRIX_BROWSER_CLIENT_ID: webDomain,
  ATUM_MATRIX_BROWSER_ORIGINS: JSON.stringify([origin]), ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "fixture-web-matrix",
  ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID: "fixture-drive", ATUM_MATRIX_DRIVE_ENABLED: "true",
  ATUM_DRIVE_SERVER_URL: origin,
};

beforeEach(() => {
  vi.resetAllMocks();
  for (const [key, value] of Object.entries(environment)) vi.stubEnv(key, value);
  // Unexpected network access must fail even when this test runs with a developer's environment.
  vi.stubGlobal("fetch", () => { throw new Error("unexpected network request"); });
  vi.spyOn(console, "warn").mockImplementation(() => {});
  mas.userStatus.mockResolvedValue("active");
  mas.userMatrixId.mockResolvedValue("@fixture_person:atumplatform.com");
  mas.userProfile.mockResolvedValue({ displayName: "Fixture Person" });
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.unstubAllEnvs();
});

function introspection(client: string, subject = first.subject) {
  const now = Math.floor(Date.now() / 1000);
  return { active: true, client_id: client, token_type: "access_token", scope: "openid",
    iss: issuer, sub: subject, nbf: now - 10, exp: now + 60 };
}

const ok = (data: unknown) => ({ data, error: null });
const fail = (code: string, message?: string, details?: string) => ({ data: null, error: { code, message, details } });
const missing0424 = fail("PGRST202");
const request = (path: string, browser = false, body?: object, bearer = true) => new Request(origin + path, {
  method: body ? "POST" : "GET",
  headers: { ...(bearer ? { authorization: "Bearer fixture-only" } : {}),
    ...(browser ? { origin } : {}), ...(body ? { "content-type": "application/json" } : {}) },
  ...(body ? { body: JSON.stringify(body) } : {}),
});
const nativePath = "/api/matrix/v1";
const browserPath = "/api/matrix/web/v1";
const routes = [
  { name: "native", path: nativePath, me: nativeMe, drive: nativeDrive, client: iosDomain, browser: false },
  { name: "web", path: browserPath, me: browserMe, drive: browserDrive, client: webDomain, browser: true },
] as const;
type Fixture = {
  name: string;
  status: number;
  headers: Record<string, string>;
  body: string;
};

async function capture(name: string, response: Response, status: number, expected: unknown, retryAfter?: string): Promise<Fixture> {
  const body = await response.text();
  expect(response.status, name).toBe(status);
  expect(JSON.parse(body), name).toEqual(expected);
  expect(response.headers.get("content-type"), name).toBe("application/json");
  expect(response.headers.get("retry-after"), name).toBe(retryAfter ?? null);
  return { name, status: response.status, headers: { "Content-Type": response.headers.get("content-type")!,
    ...(retryAfter === undefined ? {} : { "Retry-After": retryAfter }) }, body };
}

const directory = new URL("../../../../../spec/native-auth-http/v1/", import.meta.url);
const manifestFile = new URL("PROVENANCE.json", directory);
const responseFile = new URL("responses.json", directory);
const command = "ATUM_WRITE_NATIVE_AUTH_FIXTURES=1 pnpm --filter shell exec vitest run src/lib/__tests__/native-auth-contract.test.ts";
const json = (value: unknown) => JSON.stringify(value, null, 2) + "\n";

it("projects native and browser identity routes and captures versioned HTTP fixtures", async () => {
  const fixtures: Fixture[] = [];
  for (const route of routes) {
    const lookup = route.browser ? "matrix_identity_handle" : "matrix_me_read";
    const me = () => route.me(request(route.path + "/me", route.browser));
    const drive = () => route.drive(request(route.path + "/drive/account", route.browser, {}));
    const profile = (identity: typeof first, betaFeatures: boolean) =>
      route.browser ? identity : { ...identity, betaFeatures };

    for (const branch of ["handled", "named", "no-profile", "legacy", "named-fallback"] as const) {
      rpc.mockReset();
      mas.userProfile.mockClear();
      mas.userProfile.mockResolvedValue({ displayName: "Fixture Person" });
      const identity = branch === "legacy" ? second : first;
      mas.introspect.mockResolvedValue(introspection(route.client, identity.subject));
      if (branch === "no-profile") mas.userProfile.mockRejectedValueOnce(new Error("fixture profile unavailable"));
      const rpcIdentity = { p_issuer: issuer, p_subject: identity.subject };
      rpc.mockImplementation(async (name: string, args: unknown) => {
        if (name === "roster_policy_effective") {
          expect(args).toEqual({ p_owner: identity.principal });
          return ok({ audience: branch === "handled" ? "internal" : "public", entries: [] });
        }
        if (name === "matrix_me_read") {
          expect(args).toEqual(rpcIdentity);
          if (branch === "handled") return ok({ ...identity, ...extras, audience: "internal" });
          return branch === "legacy" ? fail("PGRST202") : ok(null);
        }
        if (name === "matrix_identity_handle") {
          expect(args).toEqual(rpcIdentity);
          if (branch === "handled") return ok({ ...identity, ...extras });
          return branch === "legacy" ? missing0424 : ok(null);
        }
        if (name === "matrix_resolve_principal_named") {
          expect(args).toEqual({ ...rpcIdentity, p_display_name: branch === "no-profile" ? null : "Fixture Person" });
          return branch === "named-fallback" ? missing0424 : ok({ ...identity, ...extras });
        }
        if (name === "matrix_resolve_principal") {
          expect(args).toEqual(rpcIdentity);
          return ok(branch === "legacy" ? identity : { ...identity, future: extras.future });
        }
        throw new Error("unexpected RPC");
      });
      fixtures.push(await capture(route.name + "-me-" + branch, await me(), 200, profile(identity, branch === "handled")));
      const expectedCalls = {
        handled: [lookup],
        named: [lookup, "matrix_resolve_principal_named"],
        "no-profile": [lookup, "matrix_resolve_principal_named"],
        legacy: [lookup, ...(route.browser ? [] : ["matrix_identity_handle"]), "matrix_resolve_principal"],
        "named-fallback": [lookup, "matrix_resolve_principal_named", "matrix_resolve_principal"],
      }[branch];
      expect(rpc.mock.calls.map(([name]) => name)).toEqual(
        route.browser || branch === "handled" ? expectedCalls : [...expectedCalls, "roster_policy_effective"]);
      expect(mas.userProfile).toHaveBeenCalledTimes(expectedCalls.includes("matrix_resolve_principal_named") ? 1 : 0);
    }

    mas.introspect.mockResolvedValue(introspection(route.client));
    rpc.mockReset();
    const malformedRows = [{ ...first, principal: "invalid" }, { ...first, subject: second.subject },
      { ...first, issuer: "https://wrong.atumplatform.com/" }, { issuer, subject: first.subject }];
    for (const [index, row] of malformedRows.entries()) {
      rpc.mockResolvedValueOnce(ok(row));
      const malformed = await capture(route.name + "-me-malformed", await me(), 503, { error: "matrix_503" });
      if (index === 0) fixtures.push(malformed);
    }
    expect(rpc.mock.calls.map(([name]) => name)).toEqual(Array(4).fill(lookup));

    for (const [status, error] of [[403, fail("42501", "matrix_denied")],
      [429, fail("PT429", "fixture_rate_limited", "12")], [503, fail("08006", "fixture-store-error")]] as const) {
      rpc.mockResolvedValueOnce(error);
      fixtures.push(await capture(route.name + "-me-" + status, await me(), status, { error: "matrix_" + status },
        status === 429 ? "12" : undefined));
    }

    rpc.mockClear();
    fixtures.push(await capture(route.name + "-me-401",
      await route.me(request(route.path + "/me", route.browser, undefined, false)), 401, { error: "matrix_401" }));
    const valid = introspection(route.client);
    for (const token of [{ ...valid, nbf: undefined }, { ...valid, exp: undefined }, { ...valid, token_type: "refresh_token" },
      { ...valid, iss: "https://wrong.atumplatform.com/" }, { ...valid, scope: "openid extra" },
      ...[environment.ATUM_MATRIX_IOS_MATRIX_CLIENT_ID, "fixture-ios-drive", "fixture-dynamic",
        route.browser ? iosDomain : webDomain].map(client_id => ({ ...valid, client_id }))]) {
      mas.introspect.mockResolvedValueOnce(token);
      expect((await me()).status).toBe(401);
    }
    expect(rpc).not.toHaveBeenCalled();
    rpc.mockImplementation(async (name: string, args: unknown) => {
      if (name === "matrix_identity_handle") return ok({ ...first, ...extras });
      if (name === "drive_mapping_provision_begin") {
        expect(args).toEqual({ p_issuer: first.issuer, p_subject: first.subject });
        return ok({ state: "active", ...extras });
      }
      throw new Error("unexpected RPC");
    });
    fixtures.push(await capture(route.name + "-drive-active", await drive(), 200, { state: "active", serverUrl: origin }));
    vi.stubEnv("ATUM_MATRIX_DRIVE_ENABLED", "false");
    fixtures.push(await capture(route.name + "-drive-unavailable", await drive(), 503,
      { error: "matrix_503", details: { reason: "unavailable" } }));
    vi.stubEnv("ATUM_MATRIX_DRIVE_ENABLED", "true");
  }

  const write = process.env.ATUM_WRITE_NATIVE_AUTH_FIXTURES === "1";
  const previous = write ? undefined : JSON.parse(readFileSync(manifestFile, "utf8"));
  const cwd = fileURLToPath(new URL("../../", directory));
  if (write) {
    // A revision is meaningful only when its tracked inputs are what the test ran.
    execFileSync("git", ["diff", "--quiet", "HEAD", "--", "apps/shell", "supabase/migrations"], { cwd });
  }
  const platformCommit: string = write
    ? execFileSync("git", ["rev-parse", "HEAD"], { cwd, encoding: "utf8" }).trim()
    : previous.platformCommit;
  expect(platformCommit).toMatch(/^[0-9a-f]{40}$/);
  const responses = json({ schemaVersion: 1, platformCommit, responses: fixtures });
  const provenance = { schemaVersion: 1, platformCommit, generator: command,
    responseSHA256: createHash("sha256").update(responses).digest("hex") };
  if (write) {
    mkdirSync(directory, { recursive: true });
    writeFileSync(responseFile, responses);
    writeFileSync(manifestFile, json(provenance));
  } else {
    expect(readFileSync(responseFile, "utf8")).toBe(responses);
    expect(previous).toEqual(provenance);
  }
});

it("projects the local agent identity from the checked executor and rejects a mismatched row", async () => {
  mas.introspect.mockResolvedValue(introspection(environment.ATUM_MATRIX_NATIVE_CLIENT_ID));
  // PostgreSQL serializes UUIDs in lowercase even when the request spells one in uppercase.
  const post = () => agentIdentity(request(nativePath + "/local-hermes/identity", false,
    { executorId: executor.toUpperCase() }));
  rpc.mockResolvedValueOnce(ok({ ...first, ...extras }))
    .mockResolvedValueOnce(ok({ issuer, agentPrincipal: agent.agentPrincipal, masUser: "fixtureAgent", appId: null }))
    .mockResolvedValueOnce(ok({ ...agent, ...extras }));
  await capture("agent-identity", await post(), 200, agent);

  rpc.mockResolvedValueOnce(ok({ ...first, ...extras }))
    .mockResolvedValueOnce(ok({ issuer, agentPrincipal: agent.agentPrincipal, masUser: "fixtureAgent", appId: null }))
    .mockResolvedValueOnce(ok({ ...agent, agentPrincipal: first.principal }));
  expect((await post()).status).toBe(503);
});
