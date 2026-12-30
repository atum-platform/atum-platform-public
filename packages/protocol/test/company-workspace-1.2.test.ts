import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_INVITE_LINK_PROFILE, COMPANY_INVITE_LINK_SCHEMA_VERSION, COMPANY_INVITE_LINK_WIRE_VALUE,
  CompanyInviteLinkCreateRequestSchema, CompanyInviteLinkCreateResponseSchema, CompanyInviteLinkErrorSchema,
  CompanyInviteLinkListResponseSchema, CompanyInviteLinkPreviewRequestSchema, CompanyInviteLinkPreviewResponseSchema,
  CompanyInviteLinkRedeemRequestSchema, CompanyInviteLinkRedeemResponseSchema,
  CompanyInviteLinkRevokeRequestSchema, CompanyInviteLinkRevokeResponseSchema,
  CompanyInviteLinkStateSchema, CompanyInviteLinkSummarySchema, CompanyInviteLinkTokenSchema, CompanyInviteLinkUrlSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.2/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemaFor: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "invite-link.create.request": CompanyInviteLinkCreateRequestSchema,
  "invite-link.create.response": CompanyInviteLinkCreateResponseSchema,
  "invite-link.list.response": CompanyInviteLinkListResponseSchema,
  "invite-link.revoke.request": CompanyInviteLinkRevokeRequestSchema,
  "invite-link.revoke.response": CompanyInviteLinkRevokeResponseSchema,
  "invite-link.preview.request": CompanyInviteLinkPreviewRequestSchema,
  "invite-link.preview.response": CompanyInviteLinkPreviewResponseSchema,
  "invite-link.redeem.request": CompanyInviteLinkRedeemRequestSchema,
  "invite-link.redeem.response": CompanyInviteLinkRedeemResponseSchema,
  "invite-link.error.response": CompanyInviteLinkErrorSchema,
};
const fixtures = (message: string, expect: string) =>
  contract.fixtures.filter(item => item.message === message && item.expect === expect)
    .map(item => ({ file: item.file, body: read(item.file) }));

const hasKey = (value: unknown, pattern: RegExp): boolean => {
  if (Array.isArray(value)) return value.some(item => hasKey(item, pattern));
  if (value !== null && typeof value === "object")
    return Object.entries(value).some(([name, item]) => pattern.test(name) || hasKey(item, pattern));
  return false;
};

describe("company-workspace/1.2 invite links", () => {
  it("names one additive wire and one new marker", () => {
    expect(COMPANY_INVITE_LINK_PROFILE).toBe("atum.company-workspace/1.2");
    expect(COMPANY_INVITE_LINK_WIRE_VALUE).toBe("1.2");
    expect(COMPANY_INVITE_LINK_SCHEMA_VERSION).toBe(3);
    expect(CompanyInviteLinkTokenSchema.safeParse("A".repeat(43)).success).toBe(true);
    expect(CompanyInviteLinkTokenSchema.safeParse("A".repeat(42)).success).toBe(false);
    expect(CompanyInviteLinkTokenSchema.safeParse("A".repeat(129)).success).toBe(false);
    expect(CompanyInviteLinkTokenSchema.safeParse("not base64url!".padEnd(43, "A")).success).toBe(false);
    expect(CompanyInviteLinkStateSchema.options).toEqual(["active", "exhausted", "expired", "revoked"]);
  });

  it("every accepted fixture parses and every rejected fixture is refused", () => {
    for (const [message, schema] of Object.entries(schemaFor)) {
      const accepted = fixtures(message, "accept");
      const rejected = fixtures(message, "reject");
      expect(accepted.length + rejected.length, message).toBeGreaterThan(0);
      for (const { file, body } of accepted) expect(schema.safeParse(body).success, file).toBe(true);
      for (const { file, body } of rejected) expect(schema.safeParse(body).success, file).toBe(false);
    }
  });

  it("only the first create answer carries a url, a replay is metadata only, and no other answer carries a token or a principal", () => {
    for (const { file, body } of fixtures("invite-link.create.response", "accept")) {
      const replayed = (body as { replayed: boolean }).replayed;
      expect(hasKey(body, /^url$/u), file).toBe(!replayed);
      if (replayed) expect(hasKey(body, /companyId$/u), file).toBe(false);
    }
    for (const message of ["invite-link.list.response", "invite-link.revoke.response",
      "invite-link.preview.response", "invite-link.redeem.response", "invite-link.error.response"])
      for (const { file, body } of fixtures(message, "accept")) {
        expect(hasKey(body, /url|token|principal|email|credential/iu), file).toBe(false);
      }
  });

  it("every first create url carries at least 32 token bytes", () => {
    for (const { file, body } of fixtures("invite-link.create.response", "accept")) {
      if ((body as { replayed: boolean }).replayed) continue;
      const token = (body as { link: { url: string } }).link.url.split("/j/")[1]!;
      expect(Buffer.from(token, "base64url").length, file).toBeGreaterThanOrEqual(32);
    }
  });

  it("a replay never consumes a use and a join through the link does", () => {
    const joined = fixtures("invite-link.redeem.response", "accept")
      .find(item => (item.body as { link: { consumedNow: boolean } }).link.consumedNow)!.body as {
        link: { consumedNow: boolean; replayed: boolean }
      };
    const replayed = fixtures("invite-link.redeem.response", "accept")
      .find(item => (item.body as { link: { replayed: boolean } }).link.replayed)!.body as {
        link: { consumedNow: boolean; replayed: boolean }
      };
    const member = fixtures("invite-link.redeem.response", "accept")
      .find(item => !(item.body as { link: { consumedNow: boolean; replayed: boolean } }).link.consumedNow
        && !(item.body as { link: { replayed: boolean } }).link.replayed)!.body as {
        link: { consumedNow: boolean; replayed: boolean }
      };
    expect(joined.link).toMatchObject({ consumedNow: true, replayed: false });
    expect(replayed.link).toMatchObject({ consumedNow: false, replayed: true });
    expect(member.link).toMatchObject({ consumedNow: false, replayed: false });
    expect(CompanyInviteLinkRedeemResponseSchema.safeParse({
      schemaVersion: 3, companyId: "1c200000-0000-4000-8000-000000000001",
      memberRef: "A".repeat(43), role: "member", state: "active",
      link: { id: "1c200000-0000-4000-8000-000000000002", maxUses: 5, usesRemaining: 4, consumedNow: true, replayed: true },
    }).success).toBe(false);
  });

  it("the create answer exposes the current count and a replay keeps the same link without a url", () => {
    const create = fixtures("invite-link.create.response", "accept")
      .map(item => item.body as { replayed: boolean; link: { id: string; url?: string; uses: number; maxUses: number } });
    const replay = create.find(item => item.replayed)!;
    const first = create.find(item => !item.replayed && item.link.id === replay.link.id)!;
    expect(replay.link.id).toBe(first.link.id);
    expect(replay.link).not.toHaveProperty("url");
    expect(first.link.url).toMatch(/^https:\/\/atumplatform\.com\/j\//u);
    expect(replay.link.uses).toBeLessThanOrEqual(replay.link.maxUses);
  });

  it("a list row is metadata only", () => {
    const body = fixtures("invite-link.list.response", "accept")
      .map(item => item.body as { links: Array<Record<string, unknown>> })
      .find(item => item.links.length > 0)!;
    for (const link of body.links) {
      expect(Object.keys(link).sort()).toEqual(["createdAt", "expiresAt", "id", "maxUses", "role", "state", "uses"]);
      expect(link.role).toBe("member");
      expect(CompanyInviteLinkSummarySchema.safeParse(link).success).toBe(true);
    }
  });

  it("the closed error union carries the two create-cap refusals", () => {
    for (const reason of ["invite_link_limit_reached", "invite_link_rate_limited"]) {
      const fixture = fixtures("invite-link.error.response", "accept").find(item =>
        (item.body as { details?: { reason?: string } }).details?.reason === reason);
      expect(fixture, reason).toBeDefined();
      expect(CompanyInviteLinkErrorSchema.safeParse(fixture!.body).success, reason).toBe(true);
    }
    expect(CompanyInviteLinkErrorSchema.safeParse({
      error: "matrix_409", details: { reason: "invite_link_unavailable" },
    }).success).toBe(false);
  });

  it("the 1.1 marker is not a 1.2 answer", () => {
    const redeem = fixtures("invite-link.redeem.response", "accept")[0]!.body;
    expect(CompanyInviteLinkRedeemResponseSchema.safeParse({ ...redeem as object, schemaVersion: 2 }).success).toBe(false);
    expect(CompanyInviteLinkCreateRequestSchema.safeParse({
      requestId: "1c200000-0000-4000-8000-000000000006", role: "admin",
    }).success).toBe(false);
    expect(CompanyInviteLinkCreateRequestSchema.safeParse({
      requestId: "1c200000-0000-4000-8000-000000000006", role: "member", token: "A".repeat(43),
    }).success).toBe(false);
  });
});

describe("invite link url projection", () => {
  const token = "Paq1ojtbOpBFZdWuN6RF9Hd9XnQ86Hf_HXqY1jXD8qY";
  it("accepts the fragment form (new links) and the legacy path form (issued links)", () => {
    expect(CompanyInviteLinkUrlSchema.safeParse(`https://atumplatform.com/j#${token}`).success).toBe(true);
    expect(CompanyInviteLinkUrlSchema.safeParse(`https://atumplatform.com/j/${token}`).success).toBe(true);
  });
  it("refuses a query form, an insecure scheme, a short token and a smuggled suffix", () => {
    for (const bad of [`https://atumplatform.com/j?t=${token}`, `http://atumplatform.com/j#${token}`,
      `https://atumplatform.com/j#${token.slice(0, 20)}`, `https://atumplatform.com/j#${token}?x=1`,
      `https://atumplatform.com/j##${token}`, `https://atumplatform.com/k#${token}`]) {
      expect(CompanyInviteLinkUrlSchema.safeParse(bad).success, bad).toBe(false);
    }
  });
});
