// @vitest-environment node
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import fixtures from "../../../../../../../../../spec/native-auth-http/v1/matrix-binding-responses.json";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const POST = matrixV1RouteHandler("auth/matrix-binding", "POST");

vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({ fetch: vi.fn(), service: vi.fn() }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: state.service }));
vi.mock("@/lib/matrix-authority", async (original) => {
  const actual = await original<typeof import("@/lib/matrix-authority")>();
  return {
    ...actual,
    masAuthority: (config: Parameters<typeof actual.masAuthority>[0]) =>
      actual.masAuthority(config, { pooledFetch: state.fetch, freshFetch: state.fetch, readRetryDelayMs: 0 }),
  };
});

const issuer = "https://mas.example/";
const now = 1_900_000_000;
const domainToken = "synthetic-domain";
const matrixToken = "synthetic-matrix";
const [iosDomain, iosMatrix] = ["fixture-ios-domain", "fixture-ios-matrix"];
const deviceId = "FIXTUREDEVICE";
const stableApi = "urn:matrix:client:api:*";
const stableDevice = `urn:matrix:client:device:${deviceId}`;
const legacyApi = "urn:matrix:org.matrix.msc2967.client:api:*";
const legacyDevice = `urn:matrix:org.matrix.msc2967.client:device:${deviceId}`;
const normalized = `openid ${stableApi} ${stableDevice} ${legacyApi} ${legacyDevice}`;
const domain = {
  active: true, client_id: iosDomain, scope: "openid", token_type: "access_token",
  sub: "fixture-person-one", exp: now + 60, nbf: now - 10,
};
const matrix = {
  ...domain, client_id: iosMatrix, exp: now + 120, scope: normalized,
  username: "extra-mas-username", jti: "extra-mas-id", secret: matrixToken,
};

function request(options: { headers?: Record<string, string>; query?: string; body?: string } = {}) {
  return new Request(`https://api.example/api/matrix/v1/auth/matrix-binding${options.query ?? ""}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${domainToken}`,
      "x-atum-matrix-authorization": `Bearer ${matrixToken}`,
      ...options.headers,
    },
    body: options.body ?? null,
  });
}

function masReplies(account: unknown = domain, proof: unknown = matrix) {
  state.fetch.mockImplementation(async (input: string | URL, init?: RequestInit) => {
    const url = String(input);
    if (url === `${issuer}.well-known/openid-configuration`) {
      return Response.json({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` });
    }
    expect(url).toBe(`${issuer}oauth2/introspect`);
    expect(init?.method).toBe("POST");
    expect(new Headers(init?.headers).get("authorization")).toBe("Basic " + Buffer.from("reader:testreader").toString("base64"));
    const token = new URLSearchParams(String(init?.body)).get("token");
    expect([domainToken, matrixToken]).toContain(token);
    const result = token === domainToken ? account : proof;
    return result instanceof Response ? result.clone() : Response.json(result);
  });
}

function introspectedTokens() {
  return state.fetch.mock.calls.filter(([url]) => String(url) === `${issuer}oauth2/introspect`)
    .map(([, init]) => new URLSearchParams(String(init.body)).get("token"));
}

async function expectFixture(response: Response, name: string) {
  const fixture = fixtures.responses.find(entry => entry.name === name)!;
  expect(response.status).toBe(fixture.status);
  for (const [header, value] of Object.entries(fixture.headers)) expect(response.headers.get(header)).toBe(value);
  expect(response.headers.get("set-cookie")).toBeNull();
  expect(response.headers.get("location")).toBeNull();
  expect(await response.text()).toBe(fixture.body);
}

beforeEach(() => {
  for (const [key, value] of Object.entries({
    DOMAIN_ENABLED: "true", ISSUER: issuer, NATIVE_CLIENT_ID: "fixture-mac-domain",
    INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "testreader",
    OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-operator", ADMIN_BASE_URL: "https://admin.example/",
    IOS_DOMAIN_CLIENT_ID: iosDomain, IOS_MATRIX_CLIENT_ID: iosMatrix, IOS_BINDING_ENABLED: "true",
  })) vi.stubEnv(`ATUM_MATRIX_${key}`, value);
  vi.spyOn(Date, "now").mockReturnValue(now * 1000);
  vi.spyOn(console, "warn").mockImplementation(() => {});
  masReplies();
});

afterEach(() => {
  expect(state.service).not.toHaveBeenCalled();
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
  vi.resetAllMocks();
});

it.each([normalized, `openid ${stableApi} ${stableDevice}`, `${legacyApi} ${legacyDevice}`])(
  "projects one device on the real route using the same confidential introspection client (%s)",
  async scope => {
    masReplies(domain, { ...matrix, scope });
    await expectFixture(await POST(request()), "matrix-binding-verified");
    expect(introspectedTokens()).toEqual([domainToken, matrixToken]);
    expect(state.fetch.mock.calls.every(([url]) => String(url).startsWith(issuer))).toBe(true);
  },
);

it.each([undefined, "false", "1"])("defaults off and requires the literal flag true (%s)", async flag => {
  vi.stubEnv("ATUM_MATRIX_IOS_BINDING_ENABLED", flag);
  await expectFixture(await POST(request()), "matrix-binding-disabled");
  expect(state.fetch).not.toHaveBeenCalled();
});

// Evaluation order (contract "Evaluation order"): authentication precedes the flag
// as on every Matrix route, so an unauthenticated probe learns nothing about it.
it("with the flag off, a well-formed bearer gets the closed 404 even without iPhone registration", async () => {
  vi.stubEnv("ATUM_MATRIX_IOS_BINDING_ENABLED", "false");
  vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", undefined);
  vi.stubEnv("ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", undefined);
  await expectFixture(await POST(request()), "matrix-binding-disabled");
  expect(state.fetch).not.toHaveBeenCalled();
});

it.each([["no bearer", ""], ["a malformed bearer", "Basic x"]])(
  "with the flag off, %s is refused as 401 before the flag is revealed", async (_label, authorization) => {
    vi.stubEnv("ATUM_MATRIX_IOS_BINDING_ENABLED", "false");
    const response = await POST(request({ headers: { authorization } }));
    expect(response.status).toBe(401);
    expect(await response.text()).toBe('{"error":"matrix_401"}');
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(state.fetch).not.toHaveBeenCalled();
  });

it("fails closed when the iPhone Matrix registration is missing", async () => {
  vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", undefined);
  await expectFixture(await POST(request()), "matrix-binding-unavailable");
  expect(state.fetch).not.toHaveBeenCalled();
});

it.each([
  { origin: "https://web.example" }, { cookie: "session=synthetic" }, { "x-atum-principal": "other" },
] satisfies Record<string, string>[])("refuses browser or caller-asserted identity headers (%o)", async headers => {
  await expectFixture(await POST(request({ headers: headers as Record<string, string> })), "matrix-binding-forbidden");
  expect(state.fetch).not.toHaveBeenCalled();
});

it.each([{ query: "?deviceId=OTHER" }, { body: "{}" }, { body: " " }])(
  "requires a bodyless request and no query (%o)",
  async options => {
    await expectFixture(await POST(request(options)), "matrix-binding-bad-request");
    expect(introspectedTokens()).toEqual([domainToken]);
  },
);

it.each([
  { client_id: "fixture-mac-domain" }, { client_id: iosMatrix }, { token_type: "refresh_token" },
  { active: false }, { sub: "" }, { scope: `openid ${stableApi}` }, { iss: "https://other.example/" },
])("refuses an invalid or non-iPhone account grant before reading the proof (%o)", async patch => {
  masReplies({ ...domain, ...patch });
  await expectFixture(await POST(request()), "matrix-binding-unauthenticated");
  expect(introspectedTokens()).toEqual([domainToken]);
});

it.each([
  { active: false }, { sub: "other-person", username: matrix.username }, { sub: "" },
  { client_id: "dynamic-registration" }, { client_id: iosDomain }, { token_type: "refresh_token" },
  { iss: "https://other.example/" }, { exp: undefined }, { exp: Infinity }, { exp: String(now + 120) },
  { exp: now }, { exp: now + 0.5 }, { nbf: undefined }, { nbf: now + 6 }, { nbf: now + 5, exp: now + 4 },
  { scope: "openid" }, { scope: stableApi }, { scope: `urn:matrix:client:api:read ${stableDevice}` },
  { scope: `${stableApi} ${legacyDevice}` }, { scope: `${stableApi} urn:matrix:client:device:` },
  { scope: `${normalized} urn:matrix:client:device:OTHER` },
  { scope: `${stableApi} ${stableDevice} urn:matrix:org.matrix.msc2967.client:device:OTHER` },
  { scope: `${normalized} urn:mas:admin` },
])("refuses invalid Matrix claims without exposing the reason (%o)", async patch => {
  masReplies(domain, { ...matrix, ...patch });
  await expectFixture(await POST(request()), "matrix-binding-unauthenticated");
  expect(introspectedTokens()).toEqual([domainToken, matrixToken]);
});

it("requires both well-formed bearer headers", async () => {
  await expectFixture(await POST(request({ headers: { authorization: "" } })), "matrix-binding-unauthenticated");
  expect(state.fetch).not.toHaveBeenCalled();
  for (const proof of ["", "Basic synthetic", "Bearer has spaces", `Bearer ${"t".repeat(16_385)}`]) {
    await expectFixture(await POST(request({ headers: { "x-atum-matrix-authorization": proof } })), "matrix-binding-unauthenticated");
  }
  expect(introspectedTokens()).toEqual(Array(4).fill(domainToken));
});

it("returns a closed unavailable response and logs only structural failure fields", async () => {
  masReplies(domain, Response.json({ error: "contains-secret", token: matrixToken }, { status: 500 }));
  await expectFixture(await POST(request()), "matrix-binding-unavailable");
  expect(console.warn).toHaveBeenCalledWith(expect.stringMatching(/^atum_matrix_503 route=matrix-binding reason=mas_unavailable ms=\d+ phase=introspect kind=http_500 attempt=2$/));
  expect(JSON.stringify(vi.mocked(console.warn).mock.calls)).not.toMatch(/contains-secret|synthetic-matrix|synthetic-domain/);
});

it("projects the combined grant's device from one bearer and one introspection", async () => {
  const combined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  vi.stubEnv("ATUM_MATRIX_IOS_COMBINED_CLIENT_ID", combined);
  vi.stubEnv("ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", undefined);
  vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", undefined);
  masReplies({ ...matrix, client_id: combined, scope: normalized + " urn:atum:account" });
  const post = (headers: Record<string, string>) => POST(new Request("https://api.example/api/matrix/v1/auth/matrix-binding", {
    method: "POST", headers: { authorization: `Bearer ${domainToken}`, ...headers },
  }));
  const proof = await post({});
  expect(proof.status).toBe(200);
  expect(await proof.json()).toEqual({ issuer, subject: domain.sub, clientId: combined,
    deviceId, expiresAt: matrix.exp, notBefore: matrix.nbf, scopeFamily: "matrix" });
  expect(introspectedTokens()).toEqual([domainToken]);
  await expectFixture(await post({ "x-atum-matrix-authorization": `Bearer ${matrixToken}` }), "matrix-binding-unauthenticated");
  expect(introspectedTokens()).toEqual([domainToken, domainToken]);
});
