// @vitest-environment node
import { describe, expect, it } from "vitest";
import {
  CLAIM_PROFILE,
  claimErrorBody,
  claimErrorFromDatabase,
  claimRedemptionUri,
  claimRequestDigest,
  claimTokenHash,
  csrfMatches,
  decodeBindingKey,
  mintClaimToken,
  mintCsrfToken,
  openClaimBinding,
  openClaimReturnHandoff,
  parseClaimCreateRequest,
  parseClaimInspectRequest,
  parseClaimRedeemRequest,
  parseClaimRevokeRequest,
  sealClaimBinding,
  sealClaimReturnHandoff,
  isClaimReturnUri,
} from "./index";

const REF = "A".repeat(43);
const CLAIM_ID = "50000000-0000-4000-8000-000000000001";
const KEY = Buffer.alloc(32, 7);

function createBody(overrides: Record<string, unknown> = {}) {
  return {
    profile: CLAIM_PROFILE,
    external_account_ref_hash: REF,
    idempotency_key: "moon-create-0001",
    ttl_seconds: 600,
    return_uri: "https://moon.example/linked",
    ...overrides,
  };
}

describe("claim request parsing", () => {
  it("accepts a conformant create request", () => {
    expect(parseClaimCreateRequest(createBody())).toEqual({
      external_account_ref_hash: REF,
      idempotency_key: "moon-create-0001",
      ttl_seconds: 600,
      return_uri: "https://moon.example/linked",
    });
  });

  it("rejects a foreign or absent profile before anything else", () => {
    expect(parseClaimCreateRequest(createBody({ profile: "atum.claims/99" }))).toBe("unsupported_claim_profile");
    expect(parseClaimInspectRequest({ claim_token: "x".repeat(43) })).toBe("unsupported_claim_profile");
  });

  it("requires provider attestation only in the new create profile, without widening v1", () => {
    const link_attempt="L".repeat(43);
    expect(parseClaimCreateRequest(createBody({profile:"atum.claims/2",link_attempt}))).toEqual({
      external_account_ref_hash:REF,idempotency_key:"moon-create-0001",ttl_seconds:600,
      return_uri:"https://moon.example/linked",link_attempt,
    });
    for(const value of [undefined,"short",`${link_attempt}=`,"L".repeat(44)]) {
      expect(parseClaimCreateRequest(createBody({profile:"atum.claims/2",link_attempt:value}))).toBe("invalid_request");
    }
    expect(parseClaimCreateRequest(createBody({link_attempt}))).toBe("invalid_request");
    expect(parseClaimCreateRequest(createBody({profile:"atum.claims/2",link_attempt,principal:CLAIM_ID}))).toBe("invalid_request");
  });

  it("rejects unknown fields so the wire surface cannot widen silently", () => {
    expect(parseClaimCreateRequest(createBody({ user_id: CLAIM_ID }))).toBe("invalid_request");
    expect(parseClaimRedeemRequest({
      profile: CLAIM_PROFILE, claim_id: CLAIM_ID, confirmation: true,
      idempotency_key: "moon-redeem-0001", app_id: CLAIM_ID,
    })).toBe("invalid_request");
  });

  it("rejects a raw or predictable app account identifier", () => {
    expect(parseClaimCreateRequest(createBody({ external_account_ref_hash: "user-1042" }))).toBe("invalid_request");
    expect(parseClaimCreateRequest(createBody({ external_account_ref_hash: `${REF}=` }))).toBe("invalid_request");
  });

  it("holds the ttl inside the fifteen minute ceiling", () => {
    expect(parseClaimCreateRequest(createBody({ ttl_seconds: 59 }))).toBe("invalid_request");
    expect(parseClaimCreateRequest(createBody({ ttl_seconds: 901 }))).toBe("invalid_request");
    expect(parseClaimCreateRequest(createBody({ ttl_seconds: 600.5 }))).toBe("invalid_request");
  });

  it("rejects return URIs that carry a fragment, credentials, or a weak scheme", () => {
    expect(parseClaimCreateRequest(createBody({ return_uri: "https://moon.example/linked#x" })))
      .toBe("return_uri_not_allowed");
    expect(parseClaimCreateRequest(createBody({ return_uri: "https://a:b@moon.example/linked" })))
      .toBe("return_uri_not_allowed");
    expect(parseClaimCreateRequest(createBody({ return_uri: "http://moon.example/linked" })))
      .toBe("return_uri_not_allowed");
    expect(parseClaimCreateRequest(createBody({ return_uri: "javascript:alert(1)" })))
      .toBe("return_uri_not_allowed");
  });

  it("requires an explicit literal confirmation to redeem", () => {
    for (const confirmation of [false, "true", 1, undefined]) {
      expect(parseClaimRedeemRequest({
        profile: CLAIM_PROFILE, claim_id: CLAIM_ID, confirmation,
        idempotency_key: "moon-redeem-0001",
      })).toBe("invalid_request");
    }
    expect(parseClaimRedeemRequest({
      profile: CLAIM_PROFILE, claim_id: CLAIM_ID, confirmation: true,
      idempotency_key: "moon-redeem-0001",
    })).toEqual({ claim_id: CLAIM_ID, idempotency_key: "moon-redeem-0001" });
  });

  it("accepts only the enumerated revocation reasons", () => {
    expect(parseClaimRevokeRequest({
      profile: CLAIM_PROFILE, claim_id: CLAIM_ID,
      idempotency_key: "moon-revoke-0001", reason: "operator_override",
    })).toBe("invalid_request");
    expect(parseClaimRevokeRequest({
      profile: CLAIM_PROFILE, claim_id: CLAIM_ID,
      idempotency_key: "moon-revoke-0001", reason: "user_cancelled",
    })).toEqual({ claim_id: CLAIM_ID, idempotency_key: "moon-revoke-0001", reason: "user_cancelled" });
  });

  it("rejects a claim token outside the pinned entropy window", () => {
    expect(parseClaimInspectRequest({ profile: CLAIM_PROFILE, claim_token: "short" })).toBe("invalid_request");
    expect(parseClaimInspectRequest({ profile: CLAIM_PROFILE, claim_token: "x".repeat(129) })).toBe("invalid_request");
    expect(parseClaimInspectRequest({ profile: CLAIM_PROFILE, claim_token: "x".repeat(43) }))
      .toEqual({ claim_token: "x".repeat(43) });
  });
});

describe("claim tokens and digests", () => {
  it("mints 256 bits of unpadded base64url entropy and never repeats", () => {
    const first = mintClaimToken();
    const second = mintClaimToken();
    expect(first.token).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(Buffer.from(first.token, "base64url")).toHaveLength(32);
    expect(first.token).not.toBe(second.token);
    expect(first.tokenHash).toBe(claimTokenHash(first.token));
    expect(first.tokenHash).toMatch(/^[0-9a-f]{64}$/u);
  });

  it("derives a digest that ignores field order but not field values", () => {
    const a = claimRequestDigest("claim.create", { b: "2", a: "1", ttl: 600 });
    const b = claimRequestDigest("claim.create", { a: "1", ttl: 600, b: "2" });
    const c = claimRequestDigest("claim.create", { a: "1", ttl: 601, b: "2" });
    const d = claimRequestDigest("claim.revoke", { b: "2", a: "1", ttl: 600 });
    expect(a).toBe(b);
    expect(a).not.toBe(c);
    expect(a).not.toBe(d);
  });
});

describe("possession binding", () => {
  it("round-trips a sealed binding", () => {
    const csrf = mintCsrfToken();
    const sealed = sealClaimBinding({ claim_id: CLAIM_ID, user_id: null, csrf, issued_at: Date.now() }, KEY);
    expect(sealed).not.toContain(CLAIM_ID);
    expect(openClaimBinding(sealed, KEY)).toMatchObject({ claim_id: CLAIM_ID, user_id: null, csrf });
  });

  it("rejects a tampered, foreign-key, absent, or stale binding", () => {
    const csrf = mintCsrfToken();
    const sealed = sealClaimBinding({ claim_id: CLAIM_ID, user_id: null, csrf, issued_at: Date.now() }, KEY);
    const tampered = `${sealed.slice(0, -2)}${sealed.endsWith("AA") ? "BB" : "AA"}`;
    expect(openClaimBinding(tampered, KEY)).toBeNull();
    expect(openClaimBinding(sealed, Buffer.alloc(32, 9))).toBeNull();
    expect(openClaimBinding(undefined, KEY)).toBeNull();
    const stale = sealClaimBinding(
      { claim_id: CLAIM_ID, user_id: null, csrf, issued_at: Date.now() - 16 * 60_000 }, KEY,
    );
    expect(openClaimBinding(stale, KEY)).toBeNull();
  });

  it("accepts only a 32-byte purpose-scoped binding key", () => {
    expect(decodeBindingKey(undefined)).toBeNull();
    expect(decodeBindingKey("short")).toBeNull();
    expect(decodeBindingKey(Buffer.alloc(16, 1).toString("base64url"))).toBeNull();
    expect(decodeBindingKey(Buffer.alloc(32, 1).toString("base64url"))).toHaveLength(32);
  });

  it("compares CSRF tokens without leaking a length or prefix match", () => {
    const csrf = mintCsrfToken();
    expect(csrfMatches(csrf, csrf)).toBe(true);
    expect(csrfMatches(csrf.slice(0, 42), csrf)).toBe(false);
    expect(csrfMatches(null, csrf)).toBe(false);
    expect(csrfMatches(`${csrf.slice(0, 42)}${csrf.endsWith("A") ? "B" : "A"}`, csrf)).toBe(false);
  });
});

describe("claim return handoff", () => {
  const userId = "50000000-0000-4000-8000-000000000002";
  const returnCsrf = "r".repeat(43);

  it("round-trips only a short-lived user-bound completion handoff", () => {
    const sealed = sealClaimReturnHandoff({
      claim_id: CLAIM_ID,
      user_id: userId,
      csrf: returnCsrf,
      consumed: false,
      issued_at: Date.now(),
    }, KEY);
    expect(sealed).not.toContain(CLAIM_ID);
    expect(openClaimReturnHandoff(sealed, KEY)).toMatchObject({
      claim_id: CLAIM_ID,
      user_id: userId,
      csrf: returnCsrf,
      consumed: false,
    });
  });

  it("rejects stale, foreign-key, and cross-purpose ciphertext", () => {
    const stale = sealClaimReturnHandoff({
      claim_id: CLAIM_ID,
      user_id: userId,
      csrf: returnCsrf,
      consumed: false,
      issued_at: Date.now() - 11 * 60_000,
    }, KEY);
    expect(openClaimReturnHandoff(stale, KEY)).toBeNull();
    expect(openClaimReturnHandoff(stale, Buffer.alloc(32, 9))).toBeNull();
    const binding = sealClaimBinding({
      claim_id: CLAIM_ID,
      user_id: userId,
      csrf: mintCsrfToken(),
      issued_at: Date.now(),
    }, KEY);
    expect(openClaimReturnHandoff(binding, KEY)).toBeNull();
    const handoff = sealClaimReturnHandoff({
      claim_id: CLAIM_ID,
      user_id: userId,
      csrf: returnCsrf,
      consumed: false,
      issued_at: Date.now(),
    }, KEY);
    expect(openClaimBinding(handoff, KEY)).toBeNull();
  });

  it("accepts only canonical HTTPS destinations without credentials or fragments", () => {
    expect(isClaimReturnUri("https://moon.example/linked?source=atum")).toBe(true);
    expect(isClaimReturnUri("http://moon.example/linked")).toBe(false);
    expect(isClaimReturnUri("https://user@moon.example/linked")).toBe(false);
    expect(isClaimReturnUri("https://moon.example/linked#secret")).toBe(false);
    expect(isClaimReturnUri("https://moon.example:443/linked")).toBe(false);
  });
});

describe("claim errors", () => {
  it("maps every code to its pinned status and retry class", () => {
    expect(claimErrorBody("claim_expired").status).toBe(410);
    expect(claimErrorBody("claim_already_redeemed").status).toBe(409);
    expect(claimErrorBody("unsupported_claim_profile").status).toBe(426);
    expect(claimErrorBody("rate_limited").body.retryable).toBe(true);
    expect(claimErrorBody("temporarily_unavailable").body.retryable).toBe(true);
    expect(claimErrorBody("invalid_request").body.retryable).toBe(false);
    expect(claimErrorBody("claim_not_found").body.profile).toBe(CLAIM_PROFILE);
  });

  it("never echoes a database message into the wire body", () => {
    const { body } = claimErrorBody("link_conflict");
    expect(body.message).not.toContain("_");
    expect(JSON.stringify(body)).not.toContain("pg");
  });

  it("maps database failures to the stable wire code", () => {
    expect(claimErrorFromDatabase("account_membership_inactive")).toBe("membership_inactive");
    expect(claimErrorFromDatabase("installation_link_conflict")).toBe("link_conflict");
    expect(claimErrorFromDatabase("external_account_already_linked")).toBe("link_conflict");
    expect(claimErrorFromDatabase("claim_idempotency_conflict")).toBe("idempotency_conflict");
    expect(claimErrorFromDatabase("claim_superseded")).toBe("claim_superseded");
    expect(claimErrorFromDatabase("something we have never seen")).toBe("temporarily_unavailable");
    expect(claimErrorFromDatabase(null)).toBe("temporarily_unavailable");
  });
});

describe("redemption entry point", () => {
  it("accepts only a clean https redemption URI", () => {
    expect(claimRedemptionUri({ ATUM_CLAIM_REDEMPTION_URL: "https://atum.example/link/claim" }))
      .toBe("https://atum.example/link/claim");
    expect(claimRedemptionUri({ ATUM_CLAIM_REDEMPTION_URL: "https://atum.example/link/claim?a=1" })).toBeNull();
    expect(claimRedemptionUri({ ATUM_CLAIM_REDEMPTION_URL: "https://atum.example/link/claim#t" })).toBeNull();
    expect(claimRedemptionUri({ ATUM_CLAIM_REDEMPTION_URL: "http://atum.example/link/claim" })).toBeNull();
    expect(claimRedemptionUri({})).toBeNull();
  });
});
