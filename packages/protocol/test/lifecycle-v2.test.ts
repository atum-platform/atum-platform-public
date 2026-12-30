import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";

import {
  APP_LIFECYCLE_V2_PROFILE,
  APP_LIFECYCLE_V2_SIGNING_DOMAIN,
  LifecycleEnvelopeV2PayloadSchema,
  LifecycleEnvelopeV2WireSchema,
  lifecycleSigningInput,
  lifecycleV2SigningInput,
  parseLifecycleEnvelope,
  parseLifecycleV2Envelope,
} from "../src/index.js";

const contract = JSON.parse(readFileSync(
  new URL("../../../spec/lifecycle/v2/lifecycle-contract.json", import.meta.url),
  "utf8",
));
const v1Contract = JSON.parse(readFileSync(
  new URL("../../../spec/lifecycle/v1/lifecycle-contract.json", import.meta.url),
  "utf8",
));

const publicKey = createPublicKey({
  key: Buffer.concat([
    Buffer.from("302a300506032b6570032100", "hex"),
    Buffer.from(contract.fixture_key.public_key_base64url, "base64url"),
  ]),
  format: "der",
  type: "spki",
});

const privateKey = createPrivateKey({
  key: Buffer.concat([
    Buffer.from("302e020100300506032b657004220420", "hex"),
    Buffer.from(contract.fixture_key.private_key_seed_base64url, "base64url"),
  ]),
  format: "der",
  type: "pkcs8",
});

const fixtures = Object.fromEntries(contract.fixtures.map((fixture: any) => [fixture.operation, fixture]));

function wireForFixture(operation: "claim.redeemed" | "link.unlinked") {
  const fixture = fixtures[operation];
  return {
    profile: APP_LIFECYCLE_V2_PROFILE,
    event_id: fixture.event_id,
    key_id: contract.fixture_key.key_id,
    signature: fixture.signature_base64url,
    payload_base64url: fixture.payload_base64url,
  };
}

function verifier(input: Uint8Array, signature: string): boolean {
  return verify(null, input, publicKey, Buffer.from(signature, "base64url"));
}

const expectations = {
  issuer: "https://atum.example",
  audience: "https://moon.example",
  appId: "55555555-5555-4555-8555-555555555555",
  appVersionId: "66666666-6666-4666-8666-666666666666",
  now: new Date("2026-08-20T05:03:00.000Z"),
  verify: verifier,
};

function payloadFor(operation: "claim.redeemed" | "link.unlinked"): any {
  return JSON.parse(Buffer.from(fixtures[operation].payload_base64url, "base64url").toString("utf8"));
}

function signedWireForPayload(payload: any) {
  const bytes = Buffer.from(JSON.stringify(payload));
  return {
    profile: APP_LIFECYCLE_V2_PROFILE,
    event_id: payload.event.event_id,
    key_id: payload.key_id,
    signature: sign(null, lifecycleV2SigningInput(bytes), privateKey).toString("base64url"),
    payload_base64url: bytes.toString("base64url"),
  };
}

describe("app lifecycle v2 envelope", () => {
  it.each(["claim.redeemed", "link.unlinked"] as const)("verifies the frozen %s real-byte fixture", (operation) => {
    const parsed = parseLifecycleV2Envelope(wireForFixture(operation), expectations);
    expect(parsed.payload.operation).toBe(operation);
    expect(parsed.payload.event.type).toBe(operation);
    expect(parsed.payload.event.data.link_epoch).toBe(operation === "claim.redeemed" ? 1 : 2);
  });

  it("verifies before parsing signed JSON", () => {
    const verifyFirst = vi.fn(() => false);
    expect(() => parseLifecycleV2Envelope({
      ...wireForFixture("claim.redeemed"),
      payload_base64url: "__79",
    }, { ...expectations, verify: verifyFirst })).toThrow("signature verification failed");
    expect(verifyFirst).toHaveBeenCalledOnce();
  });

  it("binds operation to the discriminated event", () => {
    const payload = payloadFor("claim.redeemed");
    payload.operation = "link.unlinked";
    expect(() => parseLifecycleV2Envelope(signedWireForPayload(payload), expectations)).toThrow();
    payload.operation = "identity.deleted";
    expect(() => parseLifecycleV2Envelope(signedWireForPayload(payload), expectations)).toThrow();
  });

  it.each([undefined, 0, -1, 1.5, 2_147_483_648])("rejects link_epoch %s", (linkEpoch) => {
    const payload = payloadFor("claim.redeemed");
    if (linkEpoch === undefined) delete payload.event.data.link_epoch;
    else payload.event.data.link_epoch = linkEpoch;
    expect(() => parseLifecycleV2Envelope(signedWireForPayload(payload), expectations)).toThrow();
  });

  it("forbids unstable link IDs and deletion-by-inference", () => {
    const claim = payloadFor("claim.redeemed");
    claim.event.data.link_id = "11111111-1111-4111-8111-111111111111";
    expect(() => LifecycleEnvelopeV2PayloadSchema.parse(claim)).toThrow();

    const unlink = payloadFor("link.unlinked");
    unlink.event.data.data_disposition = "app_deletes";
    expect(() => LifecycleEnvelopeV2PayloadSchema.parse(unlink)).toThrow();
  });

  it("rejects every signed identity and time-window mismatch", () => {
    for (const [field, value] of [
      ["issuer", "https://other.example"],
      ["audience", "https://other.example"],
      ["app_id", "11111111-1111-4111-8111-111111111111"],
      ["app_version_id", "11111111-1111-4111-8111-111111111111"],
      ["issued_at", "2026-08-20T05:05:01.000Z"],
      ["expires_at", "2026-08-20T05:02:59.000Z"],
    ] as const) {
      const payload = payloadFor("claim.redeemed");
      payload[field] = value;
      expect(() => parseLifecycleV2Envelope(signedWireForPayload(payload), expectations), field).toThrow();
    }
    const ttl = payloadFor("claim.redeemed");
    ttl.expires_at = "2026-08-20T05:10:00.001Z";
    expect(() => parseLifecycleV2Envelope(signedWireForPayload(ttl), expectations)).toThrow("TTL");
  });

  it("rejects hostile signed JSON only after signature verification", () => {
    const hostile = [
      Buffer.from('{"profile":"atum.app-lifecycle/2","profile":"atum.app-lifecycle/2"}'),
      Buffer.from([0xff, 0xfe, 0xfd]),
      Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from("{}")]),
      Buffer.from("{}{}"),
    ];
    for (const bytes of hostile) {
      const wire = {
        ...wireForFixture("claim.redeemed"),
        payload_base64url: bytes.toString("base64url"),
        signature: sign(null, lifecycleV2SigningInput(bytes), privateKey).toString("base64url"),
      };
      const verifySpy = vi.fn(verifier);
      expect(() => parseLifecycleV2Envelope(wire, { ...expectations, verify: verifySpy })).toThrow();
      expect(verifySpy).toHaveBeenCalledOnce();
    }
  });

  it("rejects malformed outer encodings and routing-key disagreement", () => {
    const wire = wireForFixture("claim.redeemed");
    expect(() => parseLifecycleV2Envelope({ ...wire, payload_base64url: `${wire.payload_base64url}=` }, expectations)).toThrow();
    expect(() => parseLifecycleV2Envelope({ ...wire, payload_base64url: "***" }, expectations)).toThrow();
    expect(() => parseLifecycleV2Envelope({ ...wire, signature: "A".repeat(85) }, expectations)).toThrow();
    expect(() => parseLifecycleV2Envelope({ ...wire, event_id: "11111111-1111-4111-8111-111111111111" }, expectations)).toThrow("routing fields");
    expect(() => parseLifecycleV2Envelope({ ...wire, key_id: "different-key" }, expectations)).toThrow("routing fields");
  });

  it("executes the remaining mandatory signature and key-resolution vectors", () => {
    const wire = wireForFixture("claim.redeemed");
    const alteredSignature = `${wire.signature[0] === "A" ? "B" : "A"}${wire.signature.slice(1)}`;
    expect(alteredSignature).toHaveLength(86);
    expect(() => parseLifecycleV2Envelope({ ...wire, signature: alteredSignature }, expectations)).toThrow("signature");

    const unknownKeyPayload = payloadFor("claim.redeemed");
    unknownKeyPayload.key_id = "unknown-key";
    const unknownKeyWire = signedWireForPayload(unknownKeyPayload);
    expect(() => parseLifecycleV2Envelope(unknownKeyWire, {
      ...expectations,
      verify: (input, signature, keyId) => keyId === contract.fixture_key.key_id && verifier(input, signature),
    })).toThrow("signature");
  });

  it("rejects legacy subjects and a v1 payload carried under the v2 wire profile", () => {
    const legacySubject = payloadFor("claim.redeemed");
    legacySubject.event.data.pairwise_subject = "77777777-7777-4777-8777-777777777777";
    expect(() => parseLifecycleV2Envelope(signedWireForPayload(legacySubject), expectations)).toThrow();

    const v1Payload = Buffer.from(v1Contract.fixture.payload_base64url, "base64url");
    const v1AsV2 = {
      profile: APP_LIFECYCLE_V2_PROFILE,
      event_id: v1Contract.fixture.event_id,
      key_id: v1Contract.fixture.key_id,
      signature: sign(null, lifecycleV2SigningInput(v1Payload), privateKey).toString("base64url"),
      payload_base64url: v1Payload.toString("base64url"),
    };
    expect(() => parseLifecycleV2Envelope(v1AsV2, expectations)).toThrow();
  });

  it("binds Unicode-normalized bytes instead of normalized JSON meaning", () => {
    const composed = payloadFor("claim.redeemed");
    composed.issuer = "https://é.example";
    const composedWire = signedWireForPayload(composed);
    expect(parseLifecycleV2Envelope(composedWire, {
      ...expectations,
      issuer: composed.issuer,
    }).payload.issuer).toBe(composed.issuer);

    const decomposed = structuredClone(composed);
    decomposed.issuer = "https://e\u0301.example";
    expect(decomposed.issuer.normalize("NFC")).toBe(composed.issuer);
    expect(() => parseLifecycleV2Envelope({
      ...composedWire,
      payload_base64url: Buffer.from(JSON.stringify(decomposed)).toString("base64url"),
    }, { ...expectations, issuer: decomposed.issuer })).toThrow("signature");
  });

  it("matches the strict parser on extra keys and invalid calendar timestamps", () => {
    for (const mutate of [
      (payload: any) => { payload.extra = true; },
      (payload: any) => { payload.event.extra = true; },
      (payload: any) => { payload.event.occurred_at = "2026-13-01T00:00:00.000Z"; },
      (payload: any) => { payload.event.occurred_at = "2026-02-31T00:00:00.000Z"; },
    ]) {
      const payload = payloadFor("claim.redeemed");
      mutate(payload);
      expect(() => parseLifecycleV2Envelope(signedWireForPayload(payload), expectations)).toThrow();
    }
  });

  it("separates v1 and v2 profiles and signing domains", () => {
    expect(APP_LIFECYCLE_V2_SIGNING_DOMAIN).toBe("atum.app-lifecycle.v2\0");
    const wire = wireForFixture("claim.redeemed");
    const payload = Buffer.from(wire.payload_base64url, "base64url");
    expect(verify(null, lifecycleV2SigningInput(payload), publicKey, Buffer.from(wire.signature, "base64url"))).toBe(true);
    expect(verify(null, lifecycleSigningInput(payload), publicKey, Buffer.from(wire.signature, "base64url"))).toBe(false);
    expect(() => parseLifecycleEnvelope(wire, expectations)).toThrow();
    expect(LifecycleEnvelopeV2WireSchema.parse(wire)).toEqual(wire);
  });
});
