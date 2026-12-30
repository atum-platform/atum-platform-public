// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { roomVerifierCanary } from "../app-bots/room-verifier-canary.ts";

const now = Date.parse("2026-10-25T00:00:00.000Z");
const env = {
  ATUM_MATRIX_DOMAIN_ENABLED: "true",
  ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: "never-log-this-token",
  ATUM_MATRIX_ROOM_VERIFIER_CANARY_ROOM_ID: "!canary:atumplatform.com",
  ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-11-24T00:00:00.000Z",
};

describe("room verifier canary", () => {
  it("performs one read and reports only the closed ok code", async () => {
    const read = vi.fn(async () => "ok" as const);
    const report = vi.fn();
    await expect(roomVerifierCanary({ env, now: () => now, read, report })).resolves.toEqual({ code: "ok" });
    expect(read).toHaveBeenCalledOnce();
    expect(read).toHaveBeenCalledWith("!canary:atumplatform.com");
    expect(report).toHaveBeenCalledWith("atum_room_verifier_canary", { code: "ok" });
    expect(JSON.stringify(report.mock.calls)).not.toContain("never-log-this-token");
    expect(JSON.stringify(report.mock.calls)).not.toContain("!canary");
  });

  it("surfaces a 401/403 probe as the closed credential_refused alert", async () => {
    const report = vi.fn();
    await expect(roomVerifierCanary({ env, now: () => now,
      read: async () => "credential_refused", report })).resolves.toEqual({ code: "credential_refused" });
    expect(report).toHaveBeenCalledWith("atum_room_verifier_canary", { code: "credential_refused" });
  });

  it("alerts seven days before expiry and after the recorded expiry", async () => {
    await expect(roomVerifierCanary({ env: { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-11-01T00:00:00.000Z" },
      now: () => now, read: async () => "ok", report: vi.fn() })).resolves.toEqual({ code: "expires_soon" });
    await expect(roomVerifierCanary({ env: { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-10-24T00:00:00.000Z" },
      now: () => now, read: async () => "ok", report: vi.fn() })).resolves.toEqual({ code: "expired" });
  });

  it("accepts real MAS nanosecond UTC timestamps across ok, expires_soon, and expired", async () => {
    const masExpiresAt = "2027-01-06T19:34:30.847679803Z";
    const masEnv = { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: masExpiresAt };
    const report = vi.fn();

    await expect(roomVerifierCanary({
      env: masEnv,
      now: () => Date.parse("2026-12-08T00:00:00.000Z"),
      read: async () => "ok",
      report,
    })).resolves.toEqual({ code: "ok" });
    await expect(roomVerifierCanary({
      env: masEnv,
      now: () => Date.parse("2026-12-30T19:34:30.847Z"),
      read: async () => "ok",
      report,
    })).resolves.toEqual({ code: "expires_soon" });
    await expect(roomVerifierCanary({
      env: masEnv,
      now: () => Date.parse("2027-01-06T19:34:30.848Z"),
      read: async () => "ok",
      report,
    })).resolves.toEqual({ code: "expired" });
    expect(JSON.stringify(report.mock.calls)).not.toContain(masExpiresAt);
  });

  it("accepts canonical UTC timestamps with 0, 3, 6, and 9 fractional digits", async () => {
    for (const expiresAt of [
      "2026-11-24T00:00:00Z",
      "2026-11-24T00:00:00.123Z",
      "2026-11-24T00:00:00.123456Z",
      "2026-11-24T00:00:00.123456789Z",
      "2028-02-29T12:00:00.123456789Z",
    ]) {
      const read = vi.fn(async () => "ok" as const);
      await expect(roomVerifierCanary({
        env: { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: expiresAt },
        now: () => now,
        read,
        report: vi.fn(),
      })).resolves.toEqual({ code: "ok" });
      expect(read).toHaveBeenCalledOnce();
    }
  });

  it("distinguishes a dead canary room from credential refusal", async () => {
    await expect(roomVerifierCanary({ env, now: () => now,
      read: async () => "room_not_found", report: vi.fn() })).resolves.toEqual({ code: "room_not_found" });
  });

  it("does no I/O when disabled or incompletely configured", async () => {
    const read = vi.fn(async () => "ok" as const);
    for (const partial of [
      { ...env, ATUM_MATRIX_DOMAIN_ENABLED: "false" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: "" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_CANARY_ROOM_ID: "" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "invalid" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2027-01-06T19:34:30.1234567890Z" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2027-01-06T19:34:30.Z" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2027-01-06T19:34:30+00:00" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-02-30T00:00:00Z" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-02-29T00:00:00Z" },
      { ...env, ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT: "2026-04-31T00:00:00Z" },
    ]) {
      await expect(roomVerifierCanary({ env: partial, now: () => now, read, report: vi.fn() }))
        .resolves.toEqual({ code: "not_configured" });
    }
    expect(read).not.toHaveBeenCalled();
  });

  it("collapses transport and configuration failures to unavailable", async () => {
    await expect(roomVerifierCanary({ env, now: () => now,
      read: async () => { throw new Error("private upstream detail"); }, report: vi.fn() }))
      .resolves.toEqual({ code: "unavailable" });
  });
});
