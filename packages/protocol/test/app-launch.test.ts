import { createPrivateKey, createPublicKey, generateKeyPairSync, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";

import {
  APP_LAUNCH_PROFILE,
  APP_LAUNCH_SIGNING_DOMAIN,
  AppLaunchEnvelopePayloadSchema,
  appLaunchSigningInput,
  parseAppLaunchEnvelope,
} from "../src/app-launch.js";
import { lifecycleV2SigningInput } from "../src/index.js";

const contract = JSON.parse(readFileSync(
  new URL("../../../spec/app-launch/v1/app-launch-contract.json", import.meta.url),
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

const fixtures = Object.fromEntries(contract.fixtures.map((fixture: any) => [fixture.subject, fixture]));

type Subject = "linked" | "shadow";

function wireForFixture(subject: Subject) {
  const fixture = fixtures[subject];
  return {
    profile: APP_LAUNCH_PROFILE,
    launch_id: fixture.launch_id,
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
  routeId: "readings",
  now: new Date("2026-09-02T10:00:30.000Z"),
  verify: verifier,
};

const expectationsFor = (subject: Subject) => ({ ...expectations, routeId: subject === "linked" ? "readings" : "chat" });

function payloadFor(subject: Subject): any {
  return JSON.parse(Buffer.from(fixtures[subject].payload_base64url, "base64url").toString("utf8"));
}

function signedWireForPayload(payload: any) {
  const bytes = Buffer.from(JSON.stringify(payload));
  return {
    profile: APP_LAUNCH_PROFILE,
    launch_id: payload.launch.launch_id,
    key_id: payload.key_id,
    signature: sign(null, appLaunchSigningInput(bytes), privateKey).toString("base64url"),
    payload_base64url: bytes.toString("base64url"),
  };
}

describe("app launch envelope", () => {
  it("uses its own signing domain", () => {
    expect(APP_LAUNCH_SIGNING_DOMAIN).toBe("atum.app-launch.v1\0");
    expect(contract.signing.domain).toBe(APP_LAUNCH_SIGNING_DOMAIN);
  });

  it.each(["linked", "shadow"] as const)("verifies the frozen %s real-byte fixture", (subject) => {
    const parsed = parseAppLaunchEnvelope(wireForFixture(subject), expectationsFor(subject));
    expect(parsed.payload.operation).toBe("session.create");
    expect(parsed.payload.subject.link_state).toBe(subject);
    expect(parsed.payload.launch.route_id).toBe(subject === "linked" ? "readings" : "chat");
    if (parsed.payload.subject.link_state === "linked") expect(parsed.payload.subject.link_epoch).toBe(1);
  });

  it("binds the route the app was asked to open, always", () => {
    expect(parseAppLaunchEnvelope(wireForFixture("linked"), expectations).payload.launch.route_id).toBe("readings");
    expect(() => parseAppLaunchEnvelope(wireForFixture("linked"), { ...expectations, routeId: "chat" })).toThrow("route binding");
    expect(() => parseAppLaunchEnvelope(wireForFixture("shadow"), expectations)).toThrow("route binding");
  });

  it("refuses an invalid verification clock", () => {
    expect(() => parseAppLaunchEnvelope(wireForFixture("linked"), { ...expectations, now: new Date(Number.NaN) })).toThrow("clock");
  });

  it("rejects a launch signed by a lifecycle key even under the launch domain", () => {
    const lifecycle = generateKeyPairSync("ed25519");
    const bytes = Buffer.from(fixtures.linked.payload_base64url, "base64url");
    const signedByLifecycleKey = {
      ...wireForFixture("linked"),
      signature: sign(null, appLaunchSigningInput(bytes), lifecycle.privateKey).toString("base64url"),
    };
    const launchRingOnly = (input: Uint8Array, signature: string, keyId: string) =>
      keyId === contract.fixture_key.key_id && verifier(input, signature);
    expect(() => parseAppLaunchEnvelope(signedByLifecycleKey, { ...expectations, verify: launchRingOnly })).toThrow("signature");
    expect(verify(null, appLaunchSigningInput(bytes), lifecycle.publicKey, Buffer.from(signedByLifecycleKey.signature, "base64url"))).toBe(true);
  });

  it("honours launch-key rotation overlap and refuses a retired key", () => {
    const next = generateKeyPairSync("ed25519");
    const payload = payloadFor("linked");
    payload.key_id = "launch-fixture-2026-10";
    const bytes = Buffer.from(JSON.stringify(payload));
    const nextWire = {
      ...wireForFixture("linked"),
      key_id: payload.key_id,
      signature: sign(null, appLaunchSigningInput(bytes), next.privateKey).toString("base64url"),
      payload_base64url: bytes.toString("base64url"),
    };
    const ring = (retired: Set<string>) => (input: Uint8Array, signature: string, keyId: string) => {
      if (retired.has(keyId)) return false;
      if (keyId === contract.fixture_key.key_id) return verifier(input, signature);
      if (keyId === payload.key_id) return verify(null, input, next.publicKey, Buffer.from(signature, "base64url"));
      return false;
    };
    const overlap = { ...expectations, verify: ring(new Set()) };
    expect(parseAppLaunchEnvelope(wireForFixture("linked"), overlap).payload.key_id).toBe(contract.fixture_key.key_id);
    expect(parseAppLaunchEnvelope(nextWire, overlap).payload.key_id).toBe(payload.key_id);
    const retired = { ...expectations, verify: ring(new Set([contract.fixture_key.key_id])) };
    expect(() => parseAppLaunchEnvelope(wireForFixture("linked"), retired)).toThrow("signature");
    expect(parseAppLaunchEnvelope(nextWire, retired).payload.key_id).toBe(payload.key_id);
  });

  it("binds exact bytes, not JSON meaning", () => {
    const wire = wireForFixture("linked");
    const original = Buffer.from(wire.payload_base64url, "base64url").toString("utf8");
    const reserialized = JSON.stringify(JSON.parse(original), null, 1);
    expect(JSON.parse(reserialized)).toEqual(JSON.parse(original));
    expect(reserialized).not.toBe(original);
    expect(() => parseAppLaunchEnvelope({
      ...wire,
      payload_base64url: Buffer.from(reserialized).toString("base64url"),
    }, expectations)).toThrow("signature");
  });

  it("holds issuer and audience to one canonical ASCII origin grammar", () => {
    for (const accepted of ["https://atum.example:8443/", "https://atum.example/", "https://a.b-c.example:65535", "https://1.a1.example", "https://x"]) {
      const payload = payloadFor("linked");
      payload.issuer = accepted;
      expect(parseAppLaunchEnvelope(signedWireForPayload(payload), { ...expectations, issuer: accepted }).payload.issuer).toBe(accepted);
    }
    for (const rejected of [
      "https://atum.example:0", "https://atum.example:65536", "https://atum.example:443", "https://Atum.example",
      "https://\u00e9.example", "https://[::1]", "https://user@atum.example", "https://", "http://atum.example",
      "https://atum.example/path", "https://atum.example?x=1", "https://atum.example#f", "https://-bad.example",
      "https://127.0.0.1", "https://0x7f.1", "https://1.2.3.4:8443", "https://atum.example:08443", "https://atum.1",
      "https://atum.example.", "https://atum..example", "https://x:8\u0660", "https://x:\u0668",
    ]) {
      const payload = payloadFor("linked");
      payload.issuer = rejected;
      expect(() => AppLaunchEnvelopePayloadSchema.parse(payload), rejected).toThrow();
    }
  });

  it("enforces payload and key-id bounds", () => {
    const oversized = payloadFor("linked");
    oversized.launch.route_id = "r".repeat(64);
    const bytes = Buffer.concat([Buffer.from(JSON.stringify(oversized)), Buffer.alloc(4_097, 0x20)]);
    expect(bytes.length).toBeGreaterThan(4_096);
    const wire = {
      ...wireForFixture("linked"),
      payload_base64url: bytes.toString("base64url"),
      signature: sign(null, appLaunchSigningInput(bytes), privateKey).toString("base64url"),
    };
    expect(() => parseAppLaunchEnvelope(wire, expectations)).toThrow();
    for (const keyId of ["", "k\u00e9y", "k".repeat(129), "key with space"]) {
      const payload = payloadFor("linked");
      payload.key_id = keyId;
      expect(() => parseAppLaunchEnvelope(signedWireForPayload(payload), expectations), keyId).toThrow();
    }
  });

  it("verifies before parsing signed JSON", () => {
    const verifyFirst = vi.fn(() => false);
    expect(() => parseAppLaunchEnvelope({
      ...wireForFixture("linked"),
      payload_base64url: "__79",
    }, { ...expectations, verify: verifyFirst })).toThrow("signature verification failed");
    expect(verifyFirst).toHaveBeenCalledOnce();
  });

  it("rejects a launch signed under the lifecycle domain", () => {
    const bytes = Buffer.from(fixtures.linked.payload_base64url, "base64url");
    const crossed = {
      ...wireForFixture("linked"),
      signature: sign(null, lifecycleV2SigningInput(bytes), privateKey).toString("base64url"),
    };
    expect(() => parseAppLaunchEnvelope(crossed, expectations)).toThrow("signature");
  });

  it("rejects every signed identity, route, and time-window mismatch", () => {
    for (const [field, value] of [
      ["issuer", "https://other.example"],
      ["audience", "https://other.example"],
      ["app_id", "11111111-1111-4111-8111-111111111111"],
      ["app_version_id", "11111111-1111-4111-8111-111111111111"],
      ["issued_at", "2026-09-02T10:02:31.000Z"],
      ["expires_at", "2026-09-02T10:00:29.000Z"],
    ] as const) {
      const payload = payloadFor("linked");
      payload[field] = value;
      expect(() => parseAppLaunchEnvelope(signedWireForPayload(payload), expectations), field).toThrow();
    }
    const ttl = payloadFor("linked");
    ttl.expires_at = "2026-09-02T10:01:00.001Z";
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(ttl), expectations)).toThrow("TTL");
  });

  it("refuses identity beyond the pairwise subject", () => {
    for (const mutate of [
      (payload: any) => { payload.subject.user_id = "11111111-1111-4111-8111-111111111111"; },
      (payload: any) => { payload.subject.email = "person@example.com"; },
      (payload: any) => { payload.subject.phone = "+84000000000"; },
      (payload: any) => { payload.display_name = "Minh"; },
      (payload: any) => { payload.subject.pairwise_subject = "77777777-7777-4777-8777-777777777777"; },
    ]) {
      const payload = payloadFor("linked");
      mutate(payload);
      expect(() => AppLaunchEnvelopePayloadSchema.parse(payload)).toThrow();
      expect(() => parseAppLaunchEnvelope(signedWireForPayload(payload), expectations)).toThrow();
    }
  });

  it("signs a route id, never a path", () => {
    const withPath = payloadFor("linked");
    withPath.launch = { launch_id: withPath.launch.launch_id, path: "/readings" };
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(withPath), expectations)).toThrow();
    const pathShaped = payloadFor("linked");
    pathShaped.launch.route_id = "/readings";
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(pathShaped), expectations)).toThrow();
  });

  it("keeps link_epoch exactly on linked subjects", () => {
    const missing = payloadFor("linked");
    delete missing.subject.link_epoch;
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(missing), expectations)).toThrow();
    const shadowWithEpoch = payloadFor("shadow");
    shadowWithEpoch.subject.link_epoch = 1;
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(shadowWithEpoch), expectations)).toThrow();
    for (const epoch of [0, -1, 1.5, 2_147_483_648]) {
      const payload = payloadFor("linked");
      payload.subject.link_epoch = epoch;
      expect(() => parseAppLaunchEnvelope(signedWireForPayload(payload), expectations)).toThrow();
    }
  });

  it("rejects hostile signed JSON only after signature verification", () => {
    const hostile = [
      Buffer.from('{"profile":"atum.app-launch/1","profile":"atum.app-launch/1"}'),
      Buffer.from([0xff, 0xfe, 0xfd]),
      Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from("{}")]),
      Buffer.from("{}{}"),
    ];
    for (const bytes of hostile) {
      const wire = {
        ...wireForFixture("linked"),
        payload_base64url: bytes.toString("base64url"),
        signature: sign(null, appLaunchSigningInput(bytes), privateKey).toString("base64url"),
      };
      const verifySpy = vi.fn(verifier);
      expect(() => parseAppLaunchEnvelope(wire, { ...expectations, verify: verifySpy })).toThrow();
      expect(verifySpy).toHaveBeenCalledOnce();
    }
  });

  it("rejects duplicate signed JSON keys after verification", () => {
    const original = Buffer.from(fixtures.linked.payload_base64url, "base64url").toString("utf8");
    const duplicated = Buffer.from(original.replace("{", '{"purpose":"app_launch",'));
    const wire = {
      ...wireForFixture("linked"),
      payload_base64url: duplicated.toString("base64url"),
      signature: sign(null, appLaunchSigningInput(duplicated), privateKey).toString("base64url"),
    };
    const verifySpy = vi.fn(verifier);
    expect(() => parseAppLaunchEnvelope(wire, { ...expectations, verify: verifySpy })).toThrow();
    expect(verifySpy).toHaveBeenCalledOnce();
  });

  it("rejects malformed outer encodings and routing-key disagreement", () => {
    const wire = wireForFixture("linked");
    expect(() => parseAppLaunchEnvelope({ ...wire, payload_base64url: `${wire.payload_base64url}=` }, expectations)).toThrow();
    expect(() => parseAppLaunchEnvelope({ ...wire, payload_base64url: "***" }, expectations)).toThrow();
    expect(() => parseAppLaunchEnvelope({ ...wire, signature: "A".repeat(85) }, expectations)).toThrow();
    expect(() => parseAppLaunchEnvelope({ ...wire, launch_id: "11111111-1111-4111-8111-111111111111" }, expectations)).toThrow("routing fields");
    expect(() => parseAppLaunchEnvelope({ ...wire, key_id: "different-key" }, expectations)).toThrow("routing fields");
  });

  it("executes the remaining signature and key-resolution vectors", () => {
    const wire = wireForFixture("linked");
    const alteredSignature = `${wire.signature[0] === "A" ? "B" : "A"}${wire.signature.slice(1)}`;
    expect(() => parseAppLaunchEnvelope({ ...wire, signature: alteredSignature }, expectations)).toThrow("signature");

    const unknownKeyPayload = payloadFor("linked");
    unknownKeyPayload.key_id = "unknown-key";
    expect(() => parseAppLaunchEnvelope(signedWireForPayload(unknownKeyPayload), {
      ...expectations,
      verify: (input, signature, keyId) => keyId === contract.fixture_key.key_id && verifier(input, signature),
    })).toThrow("signature");
  });

  it("matches the strict parser on extra keys and invalid calendar timestamps", () => {
    for (const mutate of [
      (payload: any) => { payload.extra = true; },
      (payload: any) => { payload.launch.extra = true; },
      (payload: any) => { payload.issued_at = "2026-13-01T00:00:00.000Z"; },
      (payload: any) => { payload.protocol_version = 1; },
      (payload: any) => { payload.purpose = "app_lifecycle"; },
      (payload: any) => { payload.operation = "session.refresh"; },
    ]) {
      const payload = payloadFor("linked");
      mutate(payload);
      expect(() => parseAppLaunchEnvelope(signedWireForPayload(payload), expectations)).toThrow();
    }
  });
});
