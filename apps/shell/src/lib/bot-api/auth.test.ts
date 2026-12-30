import { describe, expect, it } from "vitest";
import { botApiToken, redactBotApiPath } from "./auth";
describe("Bot API credential transport", () => {
  it("uses bearer auth with a credential-free placeholder URL", () => {
    expect(botApiToken(new Request("https://api.test/api/bot-api/_/getMe", {
      headers: { authorization: "Bearer synthetic-marker" },
    }), "_")).toBe("synthetic-marker");
  });
  it("retains legacy tokens only when the header is absent", () => {
    expect(botApiToken(new Request("https://api.test"), "legacy")).toBe("legacy");
    expect(botApiToken(new Request("https://api.test"), "_")).toBe("");
    for (const authorization of ["", "Basic invalid", "Bearer a,b", "Bearer a b"]) {
      expect(botApiToken(new Request("https://api.test", { headers: { authorization } }), "legacy")).toBe("");
    }
  });
  it.each(["/api/bot-api/synthetic-marker/getMe", "/api/bot-api-file/synthetic-marker/media/file",
    "/botatum_synthetic-marker/getMe", "/file/botatum_synthetic-marker/media/file"])("redacts %s before logging", path => {
    expect(redactBotApiPath(`failed https://api.test${path}?q=1`)).not.toContain("synthetic-marker");
  });
});
