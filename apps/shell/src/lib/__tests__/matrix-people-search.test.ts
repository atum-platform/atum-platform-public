import { describe, expect, it } from "vitest";
import { MatrixAuthorityError, masAuthority } from "../matrix-authority.ts";
import { matrixPeopleSearch } from "../matrix-people-search.ts";

const SEARCHER_MAS_USER = "01J9ZQ4X7T3H2K5M8N0P6R1SRC";
const TARGET_MAS_USER = "01J9ZQ4X7T3H2K5M8N0P6R1TGT";
const TARGET_MAS_USER_2 = "01J9ZQ4X7T3H2K5M8N0P6R1TG2";
const SEARCHER_MXID = "@searcher:atumplatform.com";
const TARGET_MXID = "@nguyen:atumplatform.com";

const owner = {
  issuer: "https://mas.test/",
  subject: SEARCHER_MAS_USER,
  principal: "10000000-0000-4000-8000-000000000001",
};

function jsonResponse(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function unitFixture(options: {
  allowed?: boolean;
  found?: string | null;
  searcherMxid?: string;
  accountData?: Record<string, Record<string, unknown>>;
  userByEmailError?: unknown;
  accountDataError?: Record<string, unknown>;
} = {}) {
  const calls: string[] = [];
  const search = matrixPeopleSearch({
    consume: async () => ({ allowed: options.allowed ?? true, retryAfterSeconds: 90 }),
    mas: {
      userByEmail: async (email) => {
        calls.push(`email:${email}`);
        if (options.userByEmailError) throw options.userByEmailError;
        return options.found === null ? null : { matrixUser: options.found ?? TARGET_MXID };
      },
      userMatrixId: async (binding) => {
        calls.push(`mxid:${binding.masUser}`);
        return options.searcherMxid ?? SEARCHER_MXID;
      },
      synapseUserAccountData: async (user) => {
        calls.push(`accountData:${user}`);
        if (options.accountDataError && user in options.accountDataError) {
          throw options.accountDataError[user];
        }
        return (options.accountData?.[user] ?? {}) as Record<string, unknown>;
      },
    },
  });
  return { calls, search };
}

function realMasFixture(options: {
  emailEntries?: unknown[];
  emailListStatus?: number;
  targetUser?: Record<string, unknown>;
  targetUserStatus?: number;
  accountData?: Record<string, Record<string, unknown>>;
  synapseStatus?: Record<string, number>;
  limitAfter?: number;
} = {}) {
  let lookups = 0;
  const synapseReads: string[] = [];
  const masFetch = async (input: URL | string) => {
    const url = new URL(String(input));
    if (url.pathname === "/.well-known/openid-configuration") {
      return jsonResponse({
        issuer: "https://mas.test/",
        token_endpoint: "https://mas.test/oauth2/token",
        introspection_endpoint: "https://mas.test/oauth2/introspect",
      });
    }
    if (url.pathname === "/oauth2/token") {
      return jsonResponse({ access_token: "op-token", token_type: "Bearer", expires_in: 3600 });
    }
    if (url.pathname === "/api/admin/v1/site-config") {
      return jsonResponse({ server_name: "atumplatform.com" });
    }
    if (url.pathname === "/api/admin/v1/user-emails") {
      if (options.emailListStatus && options.emailListStatus !== 200) {
        return jsonResponse({ error: "boom" }, options.emailListStatus);
      }
      return jsonResponse({ data: options.emailEntries ?? [] });
    }
    if (url.pathname === `/api/admin/v1/users/${SEARCHER_MAS_USER}`) {
      return jsonResponse({
        data: {
          type: "user",
          id: SEARCHER_MAS_USER,
          attributes: { username: "searcher", locked_at: null, deactivated_at: null },
        },
      });
    }
    if (url.pathname === `/api/admin/v1/users/${TARGET_MAS_USER}`) {
      if (options.targetUserStatus && options.targetUserStatus !== 200) {
        return jsonResponse({ error: "boom" }, options.targetUserStatus);
      }
      return jsonResponse({
        data: options.targetUser ?? {
          type: "user",
          id: TARGET_MAS_USER,
          attributes: { username: "nguyen", locked_at: null, deactivated_at: null },
        },
      });
    }
    return jsonResponse({ error: "not_found" }, 404);
  };

  const synapseFetch = async (input: string | URL | Request) => {
    const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url);
    const match = url.pathname.match(/^\/_synapse\/admin\/v1\/users\/([^/]+)\/accountdata$/);
    if (!match) return jsonResponse({ error: "not_found" }, 404);
    const mxid = decodeURIComponent(match[1]!);
    synapseReads.push(mxid);
    const status = options.synapseStatus?.[mxid] ?? 200;
    if (status !== 200) return jsonResponse({ errcode: "M_UNKNOWN" }, status);
    const global = options.accountData?.[mxid] ?? {};
    return jsonResponse({ account_data: { global } });
  };

  const mas = masAuthority(
    {
      issuer: "https://mas.test/",
      nativeClientId: "native",
      introspectionClientId: "reader",
      introspectionClientSecret: "secret",
      operatorClientId: "operator",
      operatorClientSecret: "op-secret",
      adminBaseUrl: "https://synapse.test/",
      roomVerifierAccessToken: "verifier-tok",
    },
    {
      pooledFetch: masFetch as never,
      freshFetch: masFetch as never,
      synapseFetch: synapseFetch as never,
      readRetryDelayMs: 0,
    },
  );

  const search = matrixPeopleSearch({
    mas,
    consume: async () => {
      lookups += 1;
      const limit = options.limitAfter ?? 20;
      return { allowed: lookups <= limit, retryAfterSeconds: 3600 };
    },
  });

  return { mas, search, synapseReads };
}

describe("exact email people search (W5 hardened)", () => {
  it("is exact, lower-case, reads each user's account data once, and returns no email", async () => {
    const f = unitFixture();
    await expect(f.search(owner, { email: "nguyen@example.com" }))
      .resolves.toEqual({ kind: "search", matrixUser: TARGET_MXID });
    expect(f.calls).toEqual([
      "email:nguyen@example.com",
      `mxid:${SEARCHER_MAS_USER}`,
      `accountData:${TARGET_MXID}`,
      `accountData:${SEARCHER_MXID}`,
    ]);
    for (const email of ["ng", "nguyen@", "@example.com", " Nguyen@example.com", "nguyen@example.com ", "NGUYEN@example.com"]) {
      await expect(f.search(owner, { email })).rejects.toMatchObject({ status: 400 });
    }
  });

  it("LK-1..LK-6 & LK-9: returns byte-identical miss for unknown, hidden, locked, deactivated, ignored (either direction), and ambiguous", async () => {
    const validEmailEntry = (userId: string) => ({
      type: "user-email",
      id: "01J9ZQ4X7T3H2K5M8N0P6R1EM1",
      attributes: { user_id: userId, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" },
    });

    // LK-1: Unknown address
    const lk1 = await realMasFixture({ emailEntries: [] }).search(owner, { email: "nguyen@example.com" });

    // LK-2: Target opted out of discovery
    const lk2Fixture = realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      accountData: { [TARGET_MXID]: { "io.atum.profile.discovery": { enabled: false } } },
    });
    const lk2 = await lk2Fixture.search(owner, { email: "nguyen@example.com" });
    expect(lk2Fixture.synapseReads.filter((u) => u === TARGET_MXID)).toHaveLength(1);
    expect(lk2Fixture.synapseReads.filter((u) => u === SEARCHER_MXID)).toHaveLength(1);

    // LK-3: Target locked
    const lk3 = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      targetUser: {
        type: "user",
        id: TARGET_MAS_USER,
        attributes: { username: "nguyen", locked_at: "2026-12-01T00:00:00Z", deactivated_at: null },
      },
    }).search(owner, { email: "nguyen@example.com" });

    // LK-4: Target deactivated
    const lk4 = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      targetUser: {
        type: "user",
        id: TARGET_MAS_USER,
        attributes: { username: "nguyen", locked_at: null, deactivated_at: "2026-12-01T00:00:00Z" },
      },
    }).search(owner, { email: "nguyen@example.com" });

    // LK-5: Target ignores searcher
    const lk5 = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      accountData: {
        [TARGET_MXID]: { "m.ignored_user_list": { ignored_users: { [SEARCHER_MXID]: {} } } },
      },
    }).search(owner, { email: "nguyen@example.com" });

    // LK-6: Searcher ignores target
    const lk6 = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      accountData: {
        [SEARCHER_MXID]: { "m.ignored_user_list": { ignored_users: { [TARGET_MXID]: {} } } },
      },
    }).search(owner, { email: "nguyen@example.com" });

    // LK-9: Two well-formed accounts for the same email
    const lk9 = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER), validEmailEntry(TARGET_MAS_USER_2)],
    }).search(owner, { email: "nguyen@example.com" });

    // Malformed m.ignored_user_list also fails closed to the same miss.
    const malformedIgnore = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      accountData: {
        [TARGET_MXID]: { "m.ignored_user_list": { ignored_users: "corrupt" } },
      },
    }).search(owner, { email: "nguyen@example.com" });

    const expectedBytes = JSON.stringify({ kind: "search", matrixUser: null });
    for (const answer of [lk1, lk2, lk3, lk4, lk5, lk6, lk9, malformedIgnore]) {
      expect(answer).toEqual({ kind: "search", matrixUser: null });
      expect(JSON.stringify(answer)).toBe(expectedBytes);
    }

    // Active, discoverable, non-ignored user succeeds cleanly.
    const hit = await realMasFixture({
      emailEntries: [validEmailEntry(TARGET_MAS_USER)],
      accountData: {
        [TARGET_MXID]: {
          "io.atum.profile.discovery": { enabled: true },
          "m.ignored_user_list": { ignored_users: { "@someoneelse:atumplatform.com": {} } },
        },
        [SEARCHER_MXID]: { "m.ignored_user_list": { ignored_users: {} } },
      },
    }).search(owner, { email: "nguyen@example.com" });
    expect(hit).toEqual({ kind: "search", matrixUser: TARGET_MXID });
  });

  it("LK-7 & LK-10: returns 503 on MAS down, Synapse down, malformed user/account-data, or any malformed list entry", async () => {
    const validEmailEntry = {
      type: "user-email",
      id: "01J9ZQ4X7T3H2K5M8N0P6R1EM1",
      attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" },
    };

    // LK-7: MAS down on list and user endpoints
    await expect(realMasFixture({ emailListStatus: 503 }).search(owner, { email: "nguyen@example.com" }))
      .rejects.toMatchObject({ status: 503 });
    await expect(realMasFixture({ emailEntries: [validEmailEntry], targetUserStatus: 502 }).search(owner, { email: "nguyen@example.com" }))
      .rejects.toMatchObject({ status: 503 });

    // LK-7: Malformed user body (invalid locked_at shape) -> 503, never miss
    await expect(realMasFixture({
      emailEntries: [validEmailEntry],
      targetUser: {
        type: "user",
        id: TARGET_MAS_USER,
        attributes: { username: "nguyen", locked_at: 12345, deactivated_at: null },
      },
    }).search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });

    // LK-7: Synapse down for target or searcher -> 503
    await expect(realMasFixture({
      emailEntries: [validEmailEntry],
      synapseStatus: { [TARGET_MXID]: 503 },
    }).search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });
    await expect(realMasFixture({
      emailEntries: [validEmailEntry],
      synapseStatus: { [SEARCHER_MXID]: 500 },
    }).search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });

    // LK-10: Upstream list containing a malformed entry (alone OR alongside a valid entry) -> 503 before counting!
    const badEntries = [
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: "not-a-ulid", email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" } },
      { type: "wrong-type", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER, created_at: "2026-12-01T00:00:00Z" } },
      // Missing or malformed MAS resource id / attributes.created_at -> 503 (never hit or miss).
      { type: "user-email", attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "not-a-ulid", attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "not-a-timestamp" } },
      // P1-2: Valid user_id with empty/whitespace/malformed/oversized email must return 503 (never miss or hit).
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER_2, email: "", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER_2, email: "   ", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER_2, email: "not-an-email", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER_2, email: " nguyen@example.com ", created_at: "2026-12-01T00:00:00Z" } },
      { type: "user-email", id: "01J9ZQ4X7T3H2K5M8N0P6R1EM2", attributes: { user_id: TARGET_MAS_USER_2, email: `${"a".repeat(250)}@example.com`, created_at: "2026-12-01T00:00:00Z" } },
      null,
    ];
    for (const bad of badEntries) {
      await expect(realMasFixture({ emailEntries: [bad] }).search(owner, { email: "nguyen@example.com" }))
        .rejects.toMatchObject({ status: 503 });
      await expect(realMasFixture({ emailEntries: [validEmailEntry, bad] }).search(owner, { email: "nguyen@example.com" }))
        .rejects.toMatchObject({ status: 503 });
      await expect(realMasFixture({ emailEntries: [bad, validEmailEntry] }).search(owner, { email: "nguyen@example.com" }))
        .rejects.toMatchObject({ status: 503 });
    }

    // Non-MatrixAuthorityError from upstream is still normalized to 503.
    const f = unitFixture({ accountDataError: { [TARGET_MXID]: new Error("socket hang up") } });
    await expect(f.search(owner, { email: "nguyen@example.com" })).rejects.toBeInstanceOf(MatrixAuthorityError);
    await expect(f.search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });
  });

  it("LK-8: enforces 20/hour rate limit on both hits and misses and returns 429 with Retry-After on the 21st", async () => {
    const f = realMasFixture({ emailEntries: [], limitAfter: 20 });
    for (let i = 0; i < 20; i += 1) {
      await expect(f.search(owner, { email: `miss${i}@example.com` }))
        .resolves.toEqual({ kind: "search", matrixUser: null });
    }
    await expect(f.search(owner, { email: "twentyfirst@example.com" }))
      .rejects.toMatchObject({ status: 429, retryAfterSeconds: 3600 });

    const preExhausted = unitFixture({ allowed: false });
    await expect(preExhausted.search(owner, { email: "nguyen@example.com" }))
      .rejects.toMatchObject({ status: 429, retryAfterSeconds: 90 });
    expect(preExhausted.calls).toEqual([]);
  });

  it("reads account data only once when searching one's own email", async () => {
    const f = unitFixture({ found: SEARCHER_MXID, searcherMxid: SEARCHER_MXID });
    await expect(f.search(owner, { email: "me@example.com" }))
      .resolves.toEqual({ kind: "search", matrixUser: SEARCHER_MXID });
    expect(f.calls).toEqual([
      "email:me@example.com",
      `mxid:${SEARCHER_MAS_USER}`,
      `accountData:${SEARCHER_MXID}`,
    ]);
  });

  it("P1-1: fails closed to standard miss on malformed ignored_users maps (invalid key, >255 key, null or nonempty value) in either party while preserving 503 on upstream failure", async () => {
    const validEmailEntry = {
      type: "user-email",
      id: "01J9ZQ4X7T3H2K5M8N0P6R1EM1",
      attributes: { user_id: TARGET_MAS_USER, email: "nguyen@example.com", created_at: "2026-12-01T00:00:00Z" },
    };
    const oversizedMxid = `@${"a".repeat(245)}:atumplatform.com`;
    expect(oversizedMxid.length).toBeGreaterThan(255);
    const malformedIgnoreLists: Array<Record<string, unknown>> = [
      { "m.ignored_user_list": { ignored_users: { "not-a-mxid": {} } } },
      { "m.ignored_user_list": { ignored_users: { [oversizedMxid]: {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:.atumplatform.com": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com.": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atum..com": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com:0": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com:65536": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:[not-ipv6]": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com": null } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com": { reason: "spam" } } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atumplatform.com": [] } } },
    ];
    const expectedMissBytes = JSON.stringify({ kind: "search", matrixUser: null });
    for (const malformed of malformedIgnoreLists) {
      // Candidate (target) has malformed ignore list -> standard miss.
      const targetRes = await realMasFixture({
        emailEntries: [validEmailEntry],
        accountData: { [TARGET_MXID]: malformed, [SEARCHER_MXID]: {} },
      }).search(owner, { email: "nguyen@example.com" });
      expect(JSON.stringify(targetRes)).toBe(expectedMissBytes);

      // Caller (searcher) has malformed ignore list -> standard miss.
      const callerRes = await realMasFixture({
        emailEntries: [validEmailEntry],
        accountData: { [TARGET_MXID]: {}, [SEARCHER_MXID]: malformed },
      }).search(owner, { email: "nguyen@example.com" });
      expect(JSON.stringify(callerRes)).toBe(expectedMissBytes);
    }

    // Valid Matrix v1.19 IDs with `+` in localpart and bracketed IPv6 server names are accepted (hit succeeds).
    const validSpecialIgnoreHit = await realMasFixture({
      emailEntries: [validEmailEntry],
      accountData: {
        [TARGET_MXID]: {
          "m.ignored_user_list": {
            ignored_users: {
              "@alice+work:atumplatform.com": {},
              "@bob:[2001:db8::1]:8448": {},
              "@carol:[::1]": {},
            },
          },
        },
        [SEARCHER_MXID]: {},
      },
    }).search(owner, { email: "nguyen@example.com" });
    expect(validSpecialIgnoreHit).toEqual({ kind: "search", matrixUser: TARGET_MXID });

    // Failed upstream account-data read still returns 503 (never collapsed to miss).
    await expect(realMasFixture({
      emailEntries: [validEmailEntry],
      synapseStatus: { [TARGET_MXID]: 503 },
    }).search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });
    await expect(realMasFixture({
      emailEntries: [validEmailEntry],
      synapseStatus: { [SEARCHER_MXID]: 503 },
    }).search(owner, { email: "nguyen@example.com" })).rejects.toMatchObject({ status: 503 });
  });
});
