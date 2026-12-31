import { expect, it } from "vitest";
import {
  GOOGLE_ACCESS_SCOPES, GOOGLE_PERSONAL_PROFILE, GOOGLE_PERSONAL_SCOPES, GoogleConnectRequestSchema,
  GoogleLimitedStatusRecordSchema, GooglePersonalCallbackResultSchema, GooglePersonalConnectRequestSchema,
  GooglePersonalDisconnectRequestSchema, GooglePersonalScopesSchema, GooglePersonalStatusResponseSchema,
  GoogleStatusResponseSchema, GoogleScopeSetSchema,
} from "../src/google-connection.js";

it("keeps /1 full grants distinct from the opt-in personal profile", () => {
  const input = { profile: GOOGLE_PERSONAL_PROFILE, requestId: "68400000-0000-4000-8000-000000000001",
    returnTo: "desktop", services: ["calendar", "gmail"], expectedRevision: 0 };
  expect(GooglePersonalConnectRequestSchema.safeParse(input).success).toBe(true);
  expect(GoogleConnectRequestSchema.safeParse(input).success).toBe(false);
  const stored = { profile: GOOGLE_PERSONAL_PROFILE, state: "ready", revision: 2,
    scopes: GOOGLE_PERSONAL_SCOPES, approvedAgents: ["main"], googleEmail: "owner@example.test",
    latchState: "none", modelPolicy: "google_protected_only", connectedAt: 123 };
  const ready = { ...stored, readOnlyConnectEnabled: false };
  expect(GoogleLimitedStatusRecordSchema.safeParse(stored).success).toBe(true);
  expect(GoogleLimitedStatusRecordSchema.safeParse(ready).success).toBe(false);
  expect(GoogleLimitedStatusRecordSchema.safeParse({ ...stored, scopes: GOOGLE_ACCESS_SCOPES }).success).toBe(false);
  expect(GooglePersonalStatusResponseSchema.safeParse(stored).success).toBe(false);
  expect(GooglePersonalStatusResponseSchema.safeParse(ready).success).toBe(true);
  expect(GoogleStatusResponseSchema.safeParse(stored).success).toBe(false);
  expect(GooglePersonalStatusResponseSchema.safeParse({ ...ready, googleEmail: undefined }).success).toBe(false);
  expect(GooglePersonalStatusResponseSchema.safeParse({ ...ready, scopes: GOOGLE_ACCESS_SCOPES }).success).toBe(true);
  expect(GoogleScopeSetSchema.safeParse(GOOGLE_PERSONAL_SCOPES).success).toBe(false);
  for (let mask = 1; mask < 8; mask++) {
    const selected = GOOGLE_PERSONAL_SCOPES.filter((_, i) => i < 2 || (mask & (1 << (i - 2))));
    expect(GooglePersonalScopesSchema.safeParse(selected).success).toBe(true);
  }
});

it("requires a boolean offer flag on /3 status only", () => {
  const disconnected = { profile: "atum.google-connection/1", state: "disconnected", revision: 0,
    scopes: [], approvedAgents: ["main"], latchState: "none", modelPolicy: "none" };
  expect(GoogleStatusResponseSchema.safeParse(disconnected).success).toBe(true);
  expect(GoogleStatusResponseSchema.safeParse({ ...disconnected, readOnlyConnectEnabled: true }).success).toBe(false);
  const profile = GOOGLE_PERSONAL_PROFILE;
  for (const readOnlyConnectEnabled of [true, false, undefined, "false", 1, null]) {
    expect(GooglePersonalStatusResponseSchema.safeParse({ ...disconnected, profile, readOnlyConnectEnabled }).success)
      .toBe(typeof readOnlyConnectEnabled === "boolean");
  }
  const requestId = "68400000-0000-4000-8000-000000000001";
  const request = { profile, requestId, expectedRevision: 0, readOnlyConnectEnabled: true };
  expect(GooglePersonalConnectRequestSchema.safeParse({ ...request, services: ["gmail"], returnTo: "desktop" }).success).toBe(false);
  expect(GooglePersonalDisconnectRequestSchema.safeParse(request).success).toBe(false);
  expect(GooglePersonalCallbackResultSchema.safeParse({ profile, state: "connected", operationId: requestId,
    readOnlyConnectEnabled: true }).success).toBe(false);
});
