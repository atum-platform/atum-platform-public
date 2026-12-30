import { expect, test } from "vitest";
import { MacJobFireEnvelopeSchema, MacJobOccurrenceEnvelopeSchema, MacJobGrantEnvelopeSchema,
  MacJobSnapshotEnvelopeSchema, MacJobSnapshotResponseSchema, MacJobModelEnvelopeSchema,
  MacJobRefusalSchema, MacJobGrantResponseSchema, MacJobOccurrenceResponseSchema } from "../src/mac-jobs.js";
const id = "11111111-1111-4111-8111-111111111111";
const base = { meta: { requestId: id, commandId: id, signer: "mac_executor", signerKeyId: "a".repeat(43),
  deviceServiceId: id, sequence: 1, issuedAt: 1000, expiresAt: 2000, nonce: "b".repeat(43), signature: "c".repeat(86) },
  home: { ownerUserId: "@owner:test", agentPrincipal: id, homeId: id, homeEpoch: 1, executorTerm: 1,
    leaseId: id, leaseExpiresAtPlatform: 3000 } };
test("all request operations are closed at each envelope boundary", () => {
  const cases = [
    [MacJobFireEnvelopeSchema, { profile: "atum.controller-job-fire/1", operation: "claim", leaseToken: id }],
    [MacJobFireEnvelopeSchema, { profile: "atum.controller-job-fire/1", operation: "complete", leaseToken: id, armId: id, occurrenceId: id, outcome: "queued" }],
    [MacJobGrantEnvelopeSchema, { token: "a".repeat(43) }],
    ...[
      { operation: "claim", leaseToken: id, scheduleId: "job", occurrenceAt: 1000, definitionDigest: "a".repeat(64), catchupWindowMs: 120000, roomId: "!r:test" },
      { operation: "dispatch", leaseToken: id, occurrenceId: id },
      { operation: "complete", occurrenceId: id, outcome: "answered", usage: { computeSeconds: 2 } },
      { operation: "published", occurrenceId: id, publishedEvent: "$e:test" },
    ].map(request => [MacJobOccurrenceEnvelopeSchema, { ...request, executorId: id, protocol: 3 }] as const),
  ] as const;
  for (const [schema, request] of cases) {
    const body = { ...base, request };
    expect(schema.safeParse(body).success).toBe(true);
    for (const invalid of [{ ...body, signatureValid: true }, { ...body, meta: { ...base.meta, owner: id } },
      { ...body, home: { ...base.home, extra: 1 } }, { ...body, request: { ...request, extra: 1 } },
      { ...body, meta: { ...base.meta, expiresAt: 7201001 } }]) expect(schema.safeParse(invalid).success).toBe(false);
  }
});
test("refusals preserve only typed placement detail; normalized failures forbid database text", () => {
  for (const reason of ["stale_home_epoch", "stale_executor_term", "wrong_lease", "lease_expired", "wrong_signer_location", "move_in_progress"]) {
    const refusal = { profile: "atum.mac-job-fire/1", code: "lease_lost", detail: { kind: "placement_authority", reason } };
    expect(MacJobRefusalSchema.safeParse(refusal).success).toBe(true);
    expect(MacJobRefusalSchema.safeParse({ ...refusal, detail: { ...refusal.detail, exception: "secret" } }).success).toBe(false);
  }
  for (const code of ["matrix_invalid", "denied", "not_found", "conflict", "busy", "unavailable"]) {
    expect(MacJobRefusalSchema.safeParse({ profile: "atum.mac-job-fire/1", code }).success).toBe(true);
    expect(MacJobRefusalSchema.safeParse({ profile: "atum.mac-job-fire/1", code, detail: "db text" }).success).toBe(false);
  }
});
test("responses reject extra authority or secret fields and incomplete grant pairs", () => {
  expect(MacJobGrantResponseSchema.safeParse({ state: "revoked" }).success).toBe(true);
  expect(MacJobGrantResponseSchema.safeParse({ state: "revoked", token: "secret" }).success).toBe(false);
  const occurrence = { occurrenceId: id, state: "claimed", scheduleId: "job", occurrenceAt: 1, agentPrincipal: id, executorId: id, roomId: "!r:test" };
  expect(MacJobOccurrenceResponseSchema.safeParse(occurrence).success).toBe(true);
  expect(MacJobOccurrenceResponseSchema.safeParse({ ...occurrence, arbitrary: 1 }).success).toBe(false);
});

test("snapshot and gateway Mac transport are closed and match desktop shapes", () => {
  const snapshot = { ...base, profile: "atum.mac-job-snapshot/1" };
  expect(MacJobSnapshotEnvelopeSchema.safeParse(snapshot).success).toBe(true);
  expect(MacJobSnapshotEnvelopeSchema.safeParse({ ...base, request: { profile: snapshot.profile } }).success).toBe(false);
  expect(MacJobSnapshotResponseSchema.safeParse({ profile: snapshot.profile, selected: false, generation: null, managedJobIds: [] }).success).toBe(true);
  expect(MacJobSnapshotResponseSchema.safeParse({ profile: snapshot.profile, selected: true, generation: "a".repeat(64), managedJobIds: ["ar_test"] }).success).toBe(true);
  const request = { method: "POST", path: "/v1/chat/completions", grantDigest: "b".repeat(64) };
  expect(MacJobModelEnvelopeSchema.safeParse({ ...base, request }).success).toBe(true);
  expect(MacJobModelEnvelopeSchema.safeParse({ ...base, request: { ...request, token: "a".repeat(43) } }).success).toBe(false);
});
