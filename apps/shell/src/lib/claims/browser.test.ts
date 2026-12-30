import { describe, expect, it } from "vitest";
import {
  CLAIM_RESUME_STORAGE_KEY,
  clearClaimResume,
  loadClaimResume,
  markClaimResumeRedeemed,
  navigateToClaimLogin,
  navigateToClaimReturn,
  parseClaimCompletion,
  parseClaimResume,
  saveClaimResume,
} from "./browser";

const NOW = Date.parse("2026-08-21T17:00:00.000Z");
const RESUME = {
  claim_id: "50000000-0000-4000-8000-000000000021",
  app_display_name: "Moon",
  expires_at: "2026-08-21T17:10:00.000Z",
  csrf: "a".repeat(43),
  saved_at_ms: NOW,
  redeemed_at_ms: null,
};

function storage() {
  const values = new Map<string, string>();
  return {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => { values.set(key, value); },
    removeItem: (key: string) => { values.delete(key); },
  } as Storage;
}

describe("claim browser resume", () => {
  it("round-trips only the non-secret continuation state", () => {
    const target = storage();
    expect(saveClaimResume(target, RESUME)).toBe(true);
    expect(target.getItem(CLAIM_RESUME_STORAGE_KEY)).not.toContain("claim_token");
    expect(loadClaimResume(target, NOW)).toEqual(RESUME);
    clearClaimResume(target);
    expect(target.getItem(CLAIM_RESUME_STORAGE_KEY)).toBeNull();
  });

  it("uses browser-relative age instead of server expiry to reject stale records", () => {
    expect(parseClaimResume(JSON.stringify({ ...RESUME, saved_at_ms: NOW - 16 * 60_000 - 1 }), NOW)).toBeNull();
    expect(parseClaimResume(JSON.stringify({ ...RESUME, expires_at: "2026-08-21T16:59:59.000Z" }), NOW))
      .toEqual({ ...RESUME, expires_at: "2026-08-21T16:59:59.000Z" });
    expect(parseClaimResume(JSON.stringify(RESUME), NOW - 60 * 60_000)).toEqual(RESUME);
  });

  it("marks a matching tab continuation redeemed without granting return authority", () => {
    const target = storage();
    saveClaimResume(target, RESUME);
    expect(markClaimResumeRedeemed(target, RESUME.claim_id, NOW + 1_000)).toBe(true);
    expect(loadClaimResume(target, NOW + 1_000)).toEqual({
      ...RESUME,
      saved_at_ms: NOW + 1_000,
      redeemed_at_ms: NOW + 1_000,
    });
    expect(markClaimResumeRedeemed(target, "50000000-0000-4000-8000-000000000099", NOW + 2_000)).toBe(false);
  });

  it("rejects malformed and widened records", () => {
    expect(parseClaimResume(JSON.stringify({ ...RESUME, claim_id: "not-a-uuid" }), NOW)).toBeNull();
    expect(parseClaimResume(JSON.stringify({ ...RESUME, claim_token: "secret" }), NOW)).toBeNull();
    expect(parseClaimResume(JSON.stringify({ ...RESUME, saved_at_ms: "now" }), NOW)).toBeNull();
    expect(parseClaimResume("not-json", NOW)).toBeNull();
  });

  it("degrades safely when browser storage is unavailable", () => {
    const blocked = {
      getItem: () => { throw new Error("blocked"); },
      setItem: () => { throw new Error("blocked"); },
      removeItem: () => { throw new Error("blocked"); },
    } as unknown as Storage;
    expect(saveClaimResume(blocked, RESUME)).toBe(false);
    expect(loadClaimResume(blocked, NOW)).toBeNull();
    expect(() => clearClaimResume(blocked)).not.toThrow();
  });

  it("validates the disclosed target and replaces the document history entry", () => {
    const completion = {
      claim_id: RESUME.claim_id,
      status: "redeemed",
      return_uri: "https://moon.example/linked?source=atum",
      auto: true,
    };
    expect(parseClaimCompletion(completion)).toEqual(completion);
    expect(parseClaimCompletion({ ...completion, return_uri: "https://evil.test/#fragment" })).toBeNull();
    expect(parseClaimCompletion({ ...completion, user_id: RESUME.claim_id })).toBeNull();
    let replaced = "";
    navigateToClaimReturn({ replace: (value) => { replaced = String(value); } }, completion.return_uri);
    expect(replaced).toBe(completion.return_uri);
  });

  it("uses a full navigation for the server-owned account switch", () => {
    let assigned = "";
    navigateToClaimLogin({ assign: (value) => { assigned = String(value); } });
    expect(assigned).toBe("/login?next=%2Flink%2Fclaim");
  });
});
