import { describe, expect, it } from "vitest";
import {
  COMPANY_BASE_MAC_CONTRACT,
  COMPANY_BASE_MAC_CONTRACT_HEADER,
  COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
  COMPANY_BASE_MAC_PROOF_DOMAIN,
  COMPANY_BASE_MAC_REFUSAL_STATUS,
  COMPANY_BASE_MAC_SEAL_PURPOSE,
  CompanyBaseMacClearRequestSchema,
  CompanyBaseMacSetRequestSchema,
  CompanyBaseMacStatusSchema,
  companyBaseMacBodyDigest,
  companyBaseMacProofBytes,
  isAllowedCompanyBaseMacEndpoint,
  isCompanyBaseMacRefusalCode,
} from "../src/company-base-mac.js";

const companyId = "06760000-0000-4000-8000-00000000c001";
const deviceServiceId = "06760000-0000-4000-8000-00000000d001";
const environmentId = "06760000-0000-4000-8000-00000000e001";
const custodianPrincipal = "06760000-0000-4000-8000-00000000f001";
const fakeSig = "A".repeat(85) + "A";
const fakePem = `-----BEGIN PUBLIC KEY-----\n${"M".repeat(60)}\n-----END PUBLIC KEY-----`;

describe("atum.company-base-mac/1", () => {
  it("pins wire constants and distinct purpose/domain", () => {
    expect(COMPANY_BASE_MAC_CONTRACT).toBe("atum.company-base-mac/1");
    expect(COMPANY_BASE_MAC_CONTRACT_HEADER).toBe("x-atum-company-base-mac-contract");
    expect(COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE).toBe("1");
    expect(COMPANY_BASE_MAC_SEAL_PURPOSE).toBe("company_base_mac_v1");
    expect(COMPANY_BASE_MAC_PROOF_DOMAIN).toBe("atum.company-base-mac.v1\u0000PossessionProof\u0000");
    expect(isCompanyBaseMacRefusalCode("rollout_held")).toBe(true);
    expect(isCompanyBaseMacRefusalCode("proof_replayed")).toBe(true);
    expect(isCompanyBaseMacRefusalCode("not_a_real_code")).toBe(false);
    expect(COMPANY_BASE_MAC_REFUSAL_STATUS.rollout_held).toBe(403);
    expect(COMPANY_BASE_MAC_REFUSAL_STATUS.proof_replayed).toBe(409);
  });

  it("matches the bridge digest of the exact stateless inference request", () => {
    expect(companyBaseMacBodyDigest({
      messages: [{ role: "user", content: "Hello base Mac" }], maxTokens: 256,
    })).toBe("8d427e1f45029efb5ed447538ae72ec2bd94cd1b06d18c355e630abf88c80914");
  });

  it("validates only canonical trusted HTTPS endpoints", () => {
    for (const ok of [
      "https://base1.atumplatform.com",
      "https://a.b.atumplatform.com",
    ]) {
      expect(isAllowedCompanyBaseMacEndpoint(ok), ok).toBe(true);
    }

    for (const bad of [
      "https://work-abc123.trycloudflare.com",
      "https://atumplatform.com",
      "https://evil.example.com",
      "https://evilatumplatform.com",
      "http://base1.atumplatform.com",
      "https://127.0.0.1",
      "https://base1.atumplatform.com:443",
      "https://base1.atumplatform.com/",
      "https://base1.atumplatform.com/path",
      "https://base1.atumplatform.com?x=1",
      "https://user@base1.atumplatform.com",
      "https://BASE1.atumplatform.com",
      "https://a..atumplatform.com",
    ]) {
      expect(isAllowedCompanyBaseMacEndpoint(bad), bad).toBe(false);
    }
  });

  it("computes deterministic bodyDigest ignoring proof fields and validates strict set/clear/status", () => {
    const setBody = {
      deviceServiceId,
      enrollmentId: "enr_mac_01",
      enrollmentEpoch: 2,
      environmentId,
      endpoint: "https://base1.atumplatform.com",
      expectedEpoch: 0,
      expiresAt: 1_900_000_000,
    };
    const digest = companyBaseMacBodyDigest(setBody);
    expect(digest).toMatch(/^[0-9a-f]{64}$/);

    const payload = {
      operation: "company_base_mac_set" as const,
      companyId,
      deviceServiceId,
      enrollmentId: setBody.enrollmentId,
      enrollmentEpoch: setBody.enrollmentEpoch,
      environmentId,
      environmentKeySha256: "a".repeat(64),
      expectedEpoch: 0,
      endpoint: setBody.endpoint,
      bodyDigest: digest,
      nonce: "nonce_0123456789abcdefghij",
      expiresAt: 1_800_000_060,
    };
    const fullSet = {
      ...setBody,
      proof: { payload, signature: fakeSig },
      environmentProof: { environmentKeyPem: fakePem, signature: fakeSig },
    };
    expect(companyBaseMacBodyDigest(fullSet)).toBe(digest);
    expect(CompanyBaseMacSetRequestSchema.parse(fullSet)).toEqual(fullSet);
    expect(CompanyBaseMacSetRequestSchema.safeParse({ ...fullSet, credentialRef: "leak" }).success).toBe(false);

    const bytes = companyBaseMacProofBytes(payload);
    expect(new TextDecoder().decode(bytes).startsWith(COMPANY_BASE_MAC_PROOF_DOMAIN)).toBe(true);

    expect(CompanyBaseMacClearRequestSchema.parse({})).toEqual({});
    expect(CompanyBaseMacClearRequestSchema.parse({ expectedEpoch: 2 })).toEqual({ expectedEpoch: 2 });
    expect(CompanyBaseMacClearRequestSchema.safeParse({ expectedEpoch: -1 }).success).toBe(false);
    expect(CompanyBaseMacClearRequestSchema.safeParse({ force: true }).success).toBe(false);

    const status = {
      companyId,
      state: "active" as const,
      epoch: 1,
      ready: true,
      expired: false,
      heartbeatFresh: true,
      deviceServiceId,
      enrollmentEpoch: 2,
      enrollmentId: "enr_mac_01",
      environmentId,
      environmentKeySha256: "a".repeat(64),
      endpoint: "https://base1.atumplatform.com",
      custodianPrincipal,
      expiresAt: "2027-01-01T00:00:00.000000Z",
      lastHeartbeatAt: "2026-12-23T00:00:00.000000Z",
      clearReason: null,
      updatedBy: custodianPrincipal,
      updatedAt: "2026-12-23T00:00:00.000000Z",
    };
    expect(CompanyBaseMacStatusSchema.parse(status)).toEqual(status);
    // Any leaked credential field MUST be rejected by the strict status schema!
    expect(CompanyBaseMacStatusSchema.safeParse({ ...status, credentialRef: "v1.x.y.z" }).success).toBe(false);
  });
});
