import { describe, expect, it } from "vitest";

import { cloudBody, isJsonContentType } from "../matrix-cloud-domain";

describe("cloud JSON content type", () => {
  it("admits application/json with or without a UTF-8 charset", () => {
    for (const value of ["application/json", "application/json; charset=utf-8", "Application/JSON;charset=UTF-8", 'application/json; charset="utf-8"']) {
      expect(isJsonContentType(value), value).toBe(true);
    }
  });

  it("refuses other media types and charsets", () => {
    for (const value of [null, "", "text/plain", "application/jsonp", "application/json; charset=latin1", "application/json; boundary=x"]) {
      expect(isJsonContentType(value), String(value)).toBe(false);
    }
  });

  it("parses a body sent the way Electron's fetch sends it (charset=utf-8)", async () => {
    const request = new Request("https://example.test/x", {
      method: "POST",
      headers: { "content-type": "application/json; charset=utf-8" },
      body: JSON.stringify({ enabled: true })
    });
    await expect(cloudBody(request)).resolves.toEqual({ enabled: true });
  });
});
