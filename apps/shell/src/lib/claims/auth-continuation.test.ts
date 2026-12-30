import { describe, expect, it } from "vitest";
import { authCallbackUrl, postAuthContinuation, postAuthDestination } from "./auth-continuation";

describe("post-auth continuation", () => {
  it("allows only exact, fixed product continuations", () => {
    expect(postAuthContinuation("/link/claim")).toBe("/link/claim");
    expect(postAuthContinuation("/link/apps")).toBe("/link/apps");
    for (const candidate of [null, undefined, "", "/", "//evil.test", "https://evil.test", "/link/claim?token=x", "/link/claim#x", "/link/apps?x=1", "/link/apps#x"]) {
      expect(postAuthContinuation(candidate)).toBe("/");
    }
  });

  it("carries the exact allowlisted destination through OAuth without a fragment", () => {
    expect(authCallbackUrl("https://atum.example", null, "/link/claim").toString())
      .toBe("https://atum.example/auth/callback?next=%2Flink%2Fclaim");
    expect(authCallbackUrl("https://atum.example", null, "/link/apps").toString())
      .toBe("https://atum.example/auth/callback?next=%2Flink%2Fapps");
    expect(authCallbackUrl("https://atum.example", null, "https://evil.test").toString())
      .toBe("https://atum.example/auth/callback");
  });

  it("keeps invite completion authoritative over a claim continuation", () => {
    expect(postAuthDestination("invite/token", "/link/claim")).toBe("/invite/invite%2Ftoken");
    expect(postAuthDestination(null, "/link/claim")).toBe("/link/claim");
  });
});
