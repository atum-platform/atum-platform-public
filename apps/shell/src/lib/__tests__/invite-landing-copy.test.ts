import { describe, expect, it } from "vitest";

import { INVITE_COPY, pickInviteLanguage } from "../invite-landing-copy.ts";
import { inviteLinkTokenDigest } from "../invite-link-digest.ts";

describe("invite landing language", () => {
  it("prefers the explicit switch, then the first Accept-Language tag, defaulting to Vietnamese", () => {
    expect(pickInviteLanguage("en", "vi")).toBe("en");
    expect(pickInviteLanguage("de", "en-US")).toBe("en");
    expect(pickInviteLanguage(undefined, "en-US,vi;q=0.8")).toBe("en");
    expect(pickInviteLanguage(undefined, "vi-VN,en;q=0.5")).toBe("vi");
    expect(pickInviteLanguage(undefined, "fr-FR")).toBe("vi");
    expect(pickInviteLanguage(undefined, null)).toBe("vi");
  });
  it("has the same variants and actions in both languages", () => {
    for (const variant of ["share", "email", "unavailable"] as const) {
      expect(Boolean(INVITE_COPY.en[variant].open)).toBe(Boolean(INVITE_COPY.vi[variant].open));
      expect(Boolean(INVITE_COPY.en[variant].recovery)).toBe(Boolean(INVITE_COPY.vi[variant].recovery));
    }
  });
});

describe("invite link digest", () => {
  it("is deterministic, pepper-bound, and refuses a weak pepper", () => {
    const pepper = "p".repeat(40);
    expect(inviteLinkTokenDigest("t", pepper)).toMatch(/^[0-9a-f]{64}$/u);
    expect(inviteLinkTokenDigest("t", pepper)).toBe(inviteLinkTokenDigest("t", pepper));
    expect(inviteLinkTokenDigest("t", pepper)).not.toBe(inviteLinkTokenDigest("t", "q".repeat(40)));
    expect(inviteLinkTokenDigest("t", "short")).toBeNull();
    expect(inviteLinkTokenDigest("t", undefined)).toBeNull();
  });
});
