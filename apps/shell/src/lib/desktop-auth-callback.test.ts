import { describe, expect, it } from "vitest";
import { desktopAuthHandoff } from "./desktop-auth-callback.ts";

const STATE = "abcdefghijklmnop0123456789_-AB";

describe("desktopAuthHandoff", () => {
  it("hands a success code to the desktop deep link unchanged", () => {
    expect(desktopAuthHandoff(STATE, "abc123._~-", null)).toEqual({
      ok: true,
      outcome: "success",
      deepLink: `atum://auth-callback/${STATE}?code=abc123._~-`,
    });
  });

  it("hands an upstream denial through as an error, not a success", () => {
    expect(desktopAuthHandoff(STATE, null, "access_denied")).toEqual({
      ok: true,
      outcome: "error",
      deepLink: `atum://auth-callback/${STATE}?error=access_denied`,
    });
  });

  it("refuses a state that the desktop's own pattern would reject", () => {
    expect(desktopAuthHandoff("short", "abc", null).ok).toBe(false);
    expect(desktopAuthHandoff(undefined, "abc", null)).toEqual({ ok: false, reason: "state_invalid" });
    expect(desktopAuthHandoff(`${STATE}/../evil`, "abc", null)).toEqual({ ok: false, reason: "state_invalid" });
  });

  it("refuses values that would inject a second parameter or markup into the link", () => {
    expect(desktopAuthHandoff(STATE, "abc&error=access_denied", null)).toEqual({ ok: false, reason: "code_invalid" });
    expect(desktopAuthHandoff(STATE, null, "a b")).toEqual({ ok: false, reason: "error_invalid" });
    expect(desktopAuthHandoff(STATE, '"><script>', null)).toEqual({ ok: false, reason: "code_invalid" });
  });

  it("refuses a callback carrying both a code and an error, and one carrying neither", () => {
    expect(desktopAuthHandoff(STATE, "abc", "access_denied")).toEqual({ ok: false, reason: "ambiguous_result" });
    expect(desktopAuthHandoff(STATE, null, null)).toEqual({ ok: false, reason: "missing_result" });
  });

  it("accepts a code at the 4096-char ceiling and refuses one past it", () => {
    expect(desktopAuthHandoff(STATE, "a".repeat(4096), null).ok).toBe(true);
    expect(desktopAuthHandoff(STATE, "a".repeat(4097), null)).toEqual({ ok: false, reason: "code_invalid" });
  });
});
