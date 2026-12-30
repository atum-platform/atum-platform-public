// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { isAllowedSpecialistBaseUrl } from "../server";

describe("specialist bearer transport", () => {
  it("accepts HTTPS providers in every environment", () => {
    expect(isAllowedSpecialistBaseUrl(new URL("https://andy.example"), { NODE_ENV: "production" })).toBe(true);
  });

  it("permits HTTP only for loopback development", () => {
    expect(isAllowedSpecialistBaseUrl(new URL("http://127.0.0.1:3002"), { NODE_ENV: "development" })).toBe(true);
    expect(isAllowedSpecialistBaseUrl(new URL("http://localhost:3002"), { NODE_ENV: "test" })).toBe(true);
    expect(isAllowedSpecialistBaseUrl(new URL("http://andy.internal:3002"), { NODE_ENV: "development" })).toBe(false);
  });

  it("rejects HTTP in production even on loopback", () => {
    expect(isAllowedSpecialistBaseUrl(new URL("http://127.0.0.1:3002"), { NODE_ENV: "production" })).toBe(false);
  });
});
