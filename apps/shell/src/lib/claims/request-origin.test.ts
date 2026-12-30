import { describe, expect, it } from "vitest";
import { isSameOriginBrowserRequest } from "./request-origin";

function request(headers: Record<string, string> = {}, url = "http://localhost:3012/api/identity/claims/redeem") {
  return new Request(url, { headers });
}

describe("claim browser request origin", () => {
  it("accepts browser-declared same-origin traffic across an internal proxy URL", () => {
    expect(isSameOriginBrowserRequest(request({
      origin: "http://127.0.0.1:3012",
      host: "127.0.0.1:3012",
      "sec-fetch-site": "same-origin",
    }))).toBe(true);
  });

  it("rejects cross-site and missing-origin redemption traffic", () => {
    expect(isSameOriginBrowserRequest(request({
      origin: "https://evil.test",
      host: "atum.example",
      "sec-fetch-site": "cross-site",
    }))).toBe(false);
    expect(isSameOriginBrowserRequest(request())).toBe(false);
  });

  it("falls back to the forwarded public origin when Fetch Metadata is absent", () => {
    expect(isSameOriginBrowserRequest(request({
      origin: "https://atum.example",
      host: "internal:3012",
      "x-forwarded-host": "atum.example",
      "x-forwarded-proto": "https",
    }))).toBe(true);
    expect(isSameOriginBrowserRequest(request({
      origin: "https://evil.test",
      host: "atum.example",
    }, "https://atum.example/api/identity/claims/redeem"))).toBe(false);
  });

  it("rejects origin-less traffic when Fetch Metadata is absent", () => {
    expect(isSameOriginBrowserRequest(request())).toBe(false);
  });
});
