import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { describe, expect, it, vi } from "vitest";

import {
  APP_LIFECYCLE_SIGNING_DOMAIN,
  LifecycleEnvelopePayloadSchema,
  LifecycleEnvelopeWireSchema,
  lifecycleSigningInput,
  parseLifecycleEnvelope,
} from "../src/index.js";

const fixture = {
  publicKey: "A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg",
  payload: "eyJhcHBfaWQiOiI1NTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTUiLCJhcHBfdmVyc2lvbl9pZCI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2NiIsImF1ZGllbmNlIjoiaHR0cHM6Ly9tb29uLmV4YW1wbGUiLCJldmVudCI6eyJhcHBfaWQiOiI1NTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTUiLCJhcHBfdmVyc2lvbl9pZCI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2NiIsImRhdGEiOnsiY2xhaW1faWQiOiIxMTExMTExMS0xMTExLTQxMTEtODExMS0xMTExMTExMTExMTEiLCJleHRlcm5hbF9hY2NvdW50X3JlZl9oYXNoIjoiZDhtMWpmVjhvbERQN2hkejR2dzZLbjVUczB3VGZDcklMNzZfcnRsQTZrSSIsImluc3RhbGxhdGlvbl9pZCI6IjMzMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMyIsInBhaXJ3aXNlX3N1YmplY3QiOiJwc19BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBIn0sImV2ZW50X2lkIjoiNDQ0NDQ0NDQtNDQ0NC00NDQ0LTg0NDQtNDQ0NDQ0NDQ0NDQ0Iiwib2NjdXJyZWRfYXQiOiIyMDI2LTA4LTIwVDA1OjAwOjAwLjAwMFoiLCJwcm9maWxlIjoiYXR1bS5jbGFpbXMvMSIsInR5cGUiOiJjbGFpbS5yZWRlZW1lZCJ9LCJleHBpcmVzX2F0IjoiMjAyNi0wOC0yMFQwNTowNTowMC4wMDBaIiwiaXNzdWVkX2F0IjoiMjAyNi0wOC0yMFQwNTowMDowMC4wMDBaIiwiaXNzdWVyIjoiaHR0cHM6Ly9hdHVtLmV4YW1wbGUiLCJrZXlfaWQiOiJmaXh0dXJlLWxpZmVjeWNsZS1rZXktMSIsIm9wZXJhdGlvbiI6ImNsYWltLnJlZGVlbWVkIiwicHJvZmlsZSI6ImF0dW0uYXBwLWxpZmVjeWNsZS8xIiwicHJvdG9jb2xfdmVyc2lvbiI6MCwicHVycG9zZSI6ImFwcF9saWZlY3ljbGUifQ",
  signature: "gc4OdcMuPQrgni6as2FD6bGxjNJLjiGNmXSsG1EGR7q4NrOruyiNsH3ouIYmYLhrtGMejBmGbK2_dvdumCCNAw",
};

const wire = {
  profile: "atum.app-lifecycle/1",
  event_id: "44444444-4444-4444-8444-444444444444",
  key_id: "fixture-lifecycle-key-1",
  signature: fixture.signature,
  payload_base64url: fixture.payload,
};

function verifier(input: Uint8Array, signature: string): boolean {
  const key = createPublicKey({
    key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(fixture.publicKey, "base64url")]),
    format: "der",
    type: "spki",
  });
  return verify(null, input, key, Buffer.from(signature, "base64url"));
}

const expectations = {
  issuer: "https://atum.example",
  audience: "https://moon.example",
  appId: "55555555-5555-4555-8555-555555555555",
  appVersionId: "66666666-6666-4666-8666-666666666666",
  now: new Date("2026-08-20T05:01:00.000Z"),
  verify: verifier,
};

const fixturePrivateKey = createPrivateKey({
  key: Buffer.concat([
    Buffer.from("302e020100300506032b657004220420", "hex"),
    Buffer.from("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", "base64url"),
  ]),
  format: "der",
  type: "pkcs8",
});

function signedWireForBytes(bytes: Uint8Array): typeof wire {
  return {
    ...wire,
    payload_base64url: Buffer.from(bytes).toString("base64url"),
    signature: sign(null, lifecycleSigningInput(bytes), fixturePrivateKey).toString("base64url"),
  };
}

function fixturePayload(): any {
  return JSON.parse(Buffer.from(fixture.payload, "base64url").toString("utf8"));
}

describe("app lifecycle envelope", () => {
  it("verifies the frozen real-byte fixture", () => {
    const parsed = parseLifecycleEnvelope(wire, expectations);
    expect(parsed.payload.event.data.pairwise_subject).toMatch(/^ps_[A-Za-z0-9_-]{43}$/u);
  });

  it("verifies before parsing signed JSON", () => {
    const verifyFirst = vi.fn(() => false);
    expect(() => parseLifecycleEnvelope({ ...wire, payload_base64url: "__79" }, {
      ...expectations,
      verify: verifyFirst,
    })).toThrow("signature verification failed");
    expect(verifyFirst).toHaveBeenCalledOnce();
  });

  it("rejects tampering, wrong audience, replay-id disagreement, and legacy UUID subjects", () => {
    expect(() => parseLifecycleEnvelope({ ...wire, signature: `A${wire.signature.slice(1)}` }, expectations)).toThrow();
    expect(() => parseLifecycleEnvelope(wire, { ...expectations, audience: "https://other.example" })).toThrow();
    expect(() => parseLifecycleEnvelope({ ...wire, event_id: "11111111-1111-4111-8111-111111111111" }, expectations)).toThrow();
    const decoded = JSON.parse(Buffer.from(fixture.payload, "base64url").toString("utf8"));
    decoded.event.data.pairwise_subject = "77777777-7777-4777-8777-777777777777";
    expect(() => LifecycleEnvelopePayloadSchema.parse(decoded)).toThrow();
  });

  it("rejects every signed identity and time-window mismatch", () => {
    for (const [field, value] of [
      ["issuer", "https://other.example"],
      ["audience", "https://other.example"],
      ["app_id", "11111111-1111-4111-8111-111111111111"],
      ["app_version_id", "11111111-1111-4111-8111-111111111111"],
      ["issued_at", "2026-08-20T05:03:01.000Z"],
      ["expires_at", "2026-08-20T05:00:59.000Z"],
    ] as const) {
      const payload = fixturePayload();
      payload[field] = value;
      const bytes = Buffer.from(JSON.stringify(payload));
      expect(() => parseLifecycleEnvelope(signedWireForBytes(bytes), expectations), field).toThrow();
    }
    const ttl = fixturePayload();
    ttl.expires_at = "2026-08-20T05:10:00.001Z";
    expect(() => parseLifecycleEnvelope(signedWireForBytes(Buffer.from(JSON.stringify(ttl))), expectations)).toThrow("TTL");
  });

  it("rejects hostile signed JSON only after signature verification", () => {
    const hostile = [
      Buffer.from('{"profile":"atum.app-lifecycle/1","profile":"atum.app-lifecycle/1"}'),
      Buffer.from([0xff, 0xfe, 0xfd]),
      Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from("{}")]),
      Buffer.from("{}{}"),
    ];
    for (const bytes of hostile) {
      const verifySpy = vi.fn(verifier);
      expect(() => parseLifecycleEnvelope(signedWireForBytes(bytes), { ...expectations, verify: verifySpy })).toThrow();
      expect(verifySpy).toHaveBeenCalledOnce();
      verifySpy.mockClear();
    }
  });

  it("rejects malformed outer encodings, unknown keys, and routing-key disagreement", () => {
    expect(() => parseLifecycleEnvelope({ ...wire, payload_base64url: `${wire.payload_base64url}=` }, expectations)).toThrow();
    expect(() => parseLifecycleEnvelope({ ...wire, payload_base64url: "***" }, expectations)).toThrow();
    expect(() => parseLifecycleEnvelope({ ...wire, signature: "A".repeat(85) }, expectations)).toThrow();
    expect(() => parseLifecycleEnvelope(wire, { ...expectations, verify: () => false })).toThrow("signature");
    expect(() => parseLifecycleEnvelope({ ...wire, key_id: "different-key" }, expectations)).toThrow("routing fields");
  });

  it("uses a domain distinct from execution and grant authority", () => {
    expect(APP_LIFECYCLE_SIGNING_DOMAIN).not.toBe("atum.execution-request.v1\0");
    expect(APP_LIFECYCLE_SIGNING_DOMAIN).not.toBe("atum.agent-grant.v1\0");
    const payload = Buffer.from(fixture.payload, "base64url");
    expect(sign(null, lifecycleSigningInput(payload), fixturePrivateKey).toString("base64url")).toBe(fixture.signature);
    expect(LifecycleEnvelopeWireSchema.parse(wire)).toEqual(wire);
  });
});
