import { randomBytes, randomUUID, createPublicKey, verify } from "node:crypto";
import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { parseAppLaunchEnvelope } from "@atum/protocol";

import { createLaunchSigningAuthority, type LaunchSigningStore } from "./authority.js";
import { runLifecycleWorker } from "./lifecycle-runtime.js";

const keyId = "launch-2026-09-v1";
const launchId = "77777777-7777-4777-8777-777777777777";

// Whatever bytes the database hands over are the bytes that get signed; the
// unit test only needs a schema-valid payload, the Postgres seam test proves
// the real jsonb serialisation crosses unchanged.
function postgresPayload(overrides: Record<string, unknown> = {}): string {
  const payload = {
    app_id: "55555555-5555-4555-8555-555555555555",
    app_version_id: "66666666-6666-4666-8666-666666666666",
    audience: "https://moon.example",
    expires_at: "2026-09-02T10:01:00.000Z",
    issued_at: "2026-09-02T10:00:00.000Z",
    issuer: "https://atum.example",
    key_id: keyId,
    launch: { launch_id: launchId, route_id: "readings" },
    operation: "session.create",
    profile: "atum.app-launch/1",
    protocol_version: 0,
    purpose: "app_launch",
    subject: {
      installation_id: "88888888-8888-4888-8888-888888888888",
      link_epoch: 1,
      link_state: "linked",
      pairwise_subject: `ps_${"d".repeat(43)}`,
    },
    ...overrides,
  };
  return JSON.stringify(payload);
}

function storeFor(payload: string | null) {
  const calls = { asserted: "", stored: null as null | { launchId: string; keyId: string; payload: string; signature: string }, quarantined: null as null | string };
  const store: LaunchSigningStore = {
    async assertKey(_keyId, publicKey) { calls.asserted = publicKey; },
    async prepareNextEnvelope(requestedKeyId) {
      return payload === null ? null : { launch_id: launchId, key_id: requestedKeyId, payload_utf8: payload };
    },
    async storeSignature(id, requestedKeyId, storedPayload, signature) {
      calls.stored = { launchId: id, keyId: requestedKeyId, payload: storedPayload, signature };
    },
    async quarantineEnvelope(id) { calls.quarantined = id; },
  };
  return { store, calls };
}

describe("launch signing authority", () => {
  it("signs exactly the database-authored bytes under the launch domain and the protocol verifier accepts them", async () => {
    const seed = randomBytes(32).toString("base64url");
    const payload = postgresPayload();
    const { store, calls } = storeFor(payload);
    const authority = createLaunchSigningAuthority(store, keyId, seed);
    await authority.initialize();
    assert.equal(calls.asserted, authority.publicKey);

    const result = await authority.signNextEnvelope();
    assert.ok(result && "launch_signature" in result);
    assert.equal(calls.stored?.payload, payload);
    assert.equal(calls.stored?.launchId, launchId);

    const spki = createPublicKey({
      key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(authority.publicKey, "base64url")]),
      format: "der",
      type: "spki",
    });
    const wire = {
      profile: "atum.app-launch/1",
      launch_id: launchId,
      key_id: keyId,
      signature: result.launch_signature,
      payload_base64url: Buffer.from(payload, "utf8").toString("base64url"),
    };
    const parsed = parseAppLaunchEnvelope(wire, {
      issuer: "https://atum.example",
      audience: "https://moon.example",
      appId: "55555555-5555-4555-8555-555555555555",
      appVersionId: "66666666-6666-4666-8666-666666666666",
      routeId: "readings",
      now: new Date("2026-09-02T10:00:30.000Z"),
      verify: (input, signature, requestedKeyId) =>
        requestedKeyId === keyId && verify(null, input, spki, Buffer.from(signature, "base64url")),
    });
    assert.equal(parsed.payload.subject.link_state, "linked");
    // A lifecycle-domain verification of the same bytes must fail.
    assert.equal(
      verify(null, Buffer.concat([Buffer.from("atum.app-lifecycle.v2\0", "ascii"), Buffer.from(payload)]), spki,
        Buffer.from(result.launch_signature, "base64url")),
      false,
    );
  });

  it("quarantines a row whose bytes do not parse as a launch payload and keeps draining", async () => {
    const { store, calls } = storeFor(postgresPayload({ subject: { link_state: "shadow", pairwise_subject: `ps_${"d".repeat(43)}`, installation_id: "88888888-8888-4888-8888-888888888888", link_epoch: 1 } }));
    const authority = createLaunchSigningAuthority(store, keyId, randomBytes(32).toString("base64url"));
    const result = await authority.signNextEnvelope();
    assert.deepEqual(result, { launch_id: launchId, quarantined: true });
    assert.equal(calls.quarantined, launchId);
    assert.equal(calls.stored, null);

    const reports: string[] = [];
    let polls = 0;
    const loop = await runLifecycleWorker(
      { async signNextEnvelope() { polls += 1; return polls === 1 ? { launch_id: launchId, quarantined: true } : null; } },
      50,
      { isStopping: () => polls >= 2, async idle() {}, report: (event, metadata) => { reports.push(`${event}:${metadata?.outboxId}`); } },
    );
    assert.deepEqual(loop, { status: "stopped" });
    assert.deepEqual(reports, [`envelope_quarantined:${launchId}`]);
  });

  it("refuses a row prepared for another key or another launch id", async () => {
    const seed = randomBytes(32).toString("base64url");
    const { store } = storeFor(postgresPayload({ key_id: "launch-other" }));
    const authority = createLaunchSigningAuthority(store, keyId, seed);
    await assert.rejects(authority.signNextEnvelope(), /launch_signing_authority_mismatch/);

    const mismatched = storeFor(postgresPayload({ launch: { launch_id: randomUUID(), route_id: "readings" } }));
    await assert.rejects(
      createLaunchSigningAuthority(mismatched.store, keyId, seed).signNextEnvelope(),
      /launch_signing_authority_mismatch/,
    );
  });

  it("rejects a malformed key id or seed before touching the store", () => {
    assert.throws(() => createLaunchSigningAuthority(storeFor(null).store, "bad key", randomBytes(32).toString("base64url")), /invalid_launch_signing_key_id/);
    assert.throws(() => createLaunchSigningAuthority(storeFor(null).store, keyId, "short"), /invalid_signing_key/);
  });
});
