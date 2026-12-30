import { createPublicKey, randomBytes, verify } from "node:crypto";
import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { parseLifecycleEnvelope, parseLifecycleV2Envelope } from "@atum/protocol";

import {
  createLifecycleSigningAuthority,
  type LifecycleSigningStore,
} from "./authority.js";

describe("app lifecycle signing authority", () => {
  const payload = {
    profile: "atum.app-lifecycle/1",
    issuer: "https://atum.example",
    audience: "https://moon.example",
    purpose: "app_lifecycle",
    operation: "claim.redeemed",
    app_id: "55555555-5555-4555-8555-555555555555",
    app_version_id: "66666666-6666-4666-8666-666666666666",
    protocol_version: 0,
    key_id: "lifecycle-key-1",
    issued_at: "2026-08-20T05:00:00.000Z",
    expires_at: "2026-08-20T05:05:00.000Z",
    event: {
      profile: "atum.claims/1",
      event_id: "44444444-4444-4444-8444-444444444444",
      type: "claim.redeemed",
      occurred_at: "2026-08-20T05:00:00.000Z",
      app_id: "55555555-5555-4555-8555-555555555555",
      app_version_id: "66666666-6666-4666-8666-666666666666",
      data: {
        claim_id: "11111111-1111-4111-8111-111111111111",
        installation_id: "33333333-3333-4333-8333-333333333333",
        pairwise_subject: `ps_${"A".repeat(43)}`,
        external_account_ref_hash: "d8m1jfV8olDP7hdz4vw6Kn5Ts0wTfCrIL76_rtlA6kI",
      },
    },
  } as const;

  it("signs exact database bytes in the isolated lifecycle domain", async () => {
    const canonical = JSON.stringify(payload);
    const seed = randomBytes(32).toString("base64url");
    let publicKey = "";
    let storedPayload = "";
    let storedSignature = "";
    const store: LifecycleSigningStore = {
      async assertKey(_keyId, candidatePublicKey) { publicKey = candidatePublicKey; },
      async prepareNextEnvelope(keyId) {
        return {
          outbox_id: "77777777-7777-4777-8777-777777777777",
          event_id: payload.event.event_id,
          key_id: keyId,
          payload_utf8: canonical,
        };
      },
      async storeSignature(_outboxId, _keyId, payloadUtf8, signature) {
        storedPayload = payloadUtf8;
        storedSignature = signature;
      },
      async quarantineEnvelope() { assert.fail("must not quarantine valid bytes"); },
    };
    const authority = createLifecycleSigningAuthority(store, payload.key_id, seed);
    await authority.initialize();
    const result = await authority.signNextEnvelope();
    assert.ok(result);
    assert.equal(storedPayload, canonical);

    const key = createPublicKey({
      key: Buffer.concat([
        Buffer.from("302a300506032b6570032100", "hex"),
        Buffer.from(publicKey, "base64url"),
      ]),
      format: "der",
      type: "spki",
    });
    const parsed = parseLifecycleEnvelope({
      profile: payload.profile,
      event_id: payload.event.event_id,
      key_id: payload.key_id,
      signature: storedSignature,
      payload_base64url: Buffer.from(storedPayload, "utf8").toString("base64url"),
    }, {
      issuer: payload.issuer,
      audience: payload.audience,
      appId: payload.app_id,
      appVersionId: payload.app_version_id,
      now: new Date("2026-08-20T05:01:00.000Z"),
      verify: (input, signature) => verify(null, input, key, Buffer.from(signature, "base64url")),
    });
    assert.equal(parsed.payload_utf8, canonical);
    assert.equal(parsed.payload.event.data.pairwise_subject, payload.event.data.pairwise_subject);
  });

  it("selects the frozen v2 signing domain for fake-store v2 bytes", async () => {
    const payloadV2 = {
      ...payload,
      profile: "atum.app-lifecycle/2",
      event: { ...payload.event, data: { ...payload.event.data, link_epoch: 1 } },
    } as const;
    const canonical = JSON.stringify(payloadV2);
    const seed = randomBytes(32).toString("base64url");
    let publicKey = "";
    let storedSignature = "";
    const store: LifecycleSigningStore = {
      async assertKey(_keyId, candidatePublicKey) { publicKey = candidatePublicKey; },
      async prepareNextEnvelope(keyId) {
        return {
          outbox_id: "77777777-7777-4777-8777-777777777778",
          event_id: payloadV2.event.event_id,
          key_id: keyId,
          profile: payloadV2.profile,
          payload_utf8: canonical,
        };
      },
      async storeSignature(_outboxId, _keyId, payloadUtf8, signature) {
        assert.equal(payloadUtf8, canonical);
        storedSignature = signature;
      },
      async quarantineEnvelope() { assert.fail("must not quarantine valid bytes"); },
    };
    const authority = createLifecycleSigningAuthority(store, payloadV2.key_id, seed);
    await authority.initialize();
    await authority.signNextEnvelope();
    const key = createPublicKey({
      key: Buffer.concat([
        Buffer.from("302a300506032b6570032100", "hex"),
        Buffer.from(publicKey, "base64url"),
      ]),
      format: "der", type: "spki",
    });
    const parsed = parseLifecycleV2Envelope({
      profile: payloadV2.profile,
      event_id: payloadV2.event.event_id,
      key_id: payloadV2.key_id,
      signature: storedSignature,
      payload_base64url: Buffer.from(canonical, "utf8").toString("base64url"),
    }, {
      issuer: payloadV2.issuer, audience: payloadV2.audience,
      appId: payloadV2.app_id, appVersionId: payloadV2.app_version_id,
      now: new Date("2026-08-20T05:01:00.000Z"),
      verify: (input, signature) => verify(null, input, key, Buffer.from(signature, "base64url")),
    });
    assert.equal(parsed.payload.event.data.link_epoch, 1);
  });

  it("rejects a malformed database lifecycle payload before signing", async () => {
    const store: LifecycleSigningStore = {
      async assertKey() {},
      async prepareNextEnvelope(keyId) {
        return {
          outbox_id: "77777777-7777-4777-8777-777777777777",
          event_id: payload.event.event_id,
          key_id: keyId,
          payload_utf8: JSON.stringify({ ...payload, protocol_version: 1 }),
        };
      },
      async storeSignature() { assert.fail("must not store a lifecycle signature"); },
      async quarantineEnvelope() { throw new Error("quarantine_failed"); },
    };
    const authority = createLifecycleSigningAuthority(
      store, payload.key_id, randomBytes(32).toString("base64url"),
    );
    await assert.rejects(authority.signNextEnvelope());
  });

  it("quarantines a malformed prepared payload when the store exposes recovery", async () => {
    let quarantined = "";
    const store: LifecycleSigningStore = {
      async assertKey() {},
      async prepareNextEnvelope(keyId) {
        return {
          outbox_id: "77777777-7777-4777-8777-777777777779",
          event_id: payload.event.event_id,
          key_id: keyId,
          profile: "atum.app-lifecycle/2",
          payload_utf8: JSON.stringify(payload),
        };
      },
      async storeSignature() { assert.fail("must not store a lifecycle signature"); },
      async quarantineEnvelope(outboxId, _keyId, errorCode) {
        quarantined = `${outboxId}:${errorCode}`;
      },
    };
    const authority = createLifecycleSigningAuthority(
      store, payload.key_id, randomBytes(32).toString("base64url"),
    );
    const result = await authority.signNextEnvelope();
    assert.deepEqual(result, {
      outbox_id: "77777777-7777-4777-8777-777777777779",
      quarantined: true,
    });
    assert.equal(quarantined,
      "77777777-7777-4777-8777-777777777779:payload_schema_invalid");
  });
});
