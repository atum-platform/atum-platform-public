import {
  AppLaunchEnvelopePayloadSchema,
  AppLaunchV2PayloadSchema,
  LifecycleEnvelopePayloadSchema,
  LifecycleEnvelopeV2PayloadSchema,
  appLaunchSigningInput,
  appLaunchV2SigningInput,
  lifecycleSigningInput,
  lifecycleV2SigningInput,
} from "@atum/protocol";
import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";

const PRIVATE_KEY_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const keyIdPattern = /^[!-~]{1,128}$/;
const canonicalBase64UrlPattern = /^[A-Za-z0-9_-]+$/;

function decodeCanonicalBase64Url(value: string, length: number): Buffer {
  if (!canonicalBase64UrlPattern.test(value) || value.includes("=")) throw new Error("invalid_signing_key");
  const decoded = Buffer.from(value, "base64url");
  if (decoded.length !== length || decoded.toString("base64url") !== value) throw new Error("invalid_signing_key");
  return decoded;
}

export type SignableLifecycleEnvelope = {
  outbox_id: string;
  event_id: string;
  key_id: string;
  profile?: "atum.app-lifecycle/1" | "atum.app-lifecycle/2";
  payload_utf8: string;
};

export type LifecycleSigningStore = {
  assertKey(keyId: string, publicKey: string): Promise<void>;
  prepareNextEnvelope(keyId: string): Promise<SignableLifecycleEnvelope | null>;
  storeSignature(outboxId: string, keyId: string, payloadUtf8: string, signature: string): Promise<void>;
  quarantineEnvelope(outboxId: string, keyId: string, errorCode: string): Promise<void>;
};

function parseCanonicalRequest(canonical: string, kind: "lifecycle" | "launch"): unknown {
  if (typeof canonical !== "string" || !canonical || Buffer.byteLength(canonical, "utf8") > 131_072) {
    throw new Error(`canonical_${kind}_request_invalid`);
  }
  try {
    return JSON.parse(canonical);
  } catch {
    throw new Error(`canonical_${kind}_request_invalid`);
  }
}

function deriveEd25519KeyPair(privateKeySeed: string) {
  const seed = decodeCanonicalBase64Url(privateKeySeed, 32);
  const privateKey = createPrivateKey({
    key: Buffer.concat([PRIVATE_KEY_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
  const publicKeyObject = createPublicKey(privateKey);
  const publicDer = publicKeyObject.export({ format: "der", type: "spki" }) as Buffer;
  const publicKey = publicDer.subarray(-32).toString("base64url");
  return { privateKey, publicKeyObject, publicKey };
}

/**
 * A distinct lifecycle authority. It intentionally shares no store, role, or
 * key with launch signing; each signing worker keeps independent database and
 * cryptographic authority.
 */
export function createLifecycleSigningAuthority(
  store: LifecycleSigningStore,
  keyId: string,
  privateKeySeed: string,
) {
  if (!keyIdPattern.test(keyId)) throw new Error("invalid_lifecycle_signing_key_id");
  const { privateKey, publicKeyObject, publicKey } = deriveEd25519KeyPair(privateKeySeed);

  return {
    keyId,
    publicKey,
    async initialize() {
      await store.assertKey(keyId, publicKey);
    },
    async signNextEnvelope() {
      const signable = await store.prepareNextEnvelope(keyId);
      if (!signable) return null;
      if (signable.key_id !== keyId) throw new Error("lifecycle_signing_authority_mismatch");
      const profile = signable.profile ?? "atum.app-lifecycle/1";
      if (profile !== "atum.app-lifecycle/1" && profile !== "atum.app-lifecycle/2") {
        throw new Error("unsupported_lifecycle_wire_profile");
      }
      let parsed: ReturnType<typeof LifecycleEnvelopePayloadSchema.parse>
        | ReturnType<typeof LifecycleEnvelopeV2PayloadSchema.parse>;
      try {
        parsed = profile === "atum.app-lifecycle/1"
          ? LifecycleEnvelopePayloadSchema.parse(parseCanonicalRequest(signable.payload_utf8, "lifecycle"))
          : LifecycleEnvelopeV2PayloadSchema.parse(parseCanonicalRequest(signable.payload_utf8, "lifecycle"));
      } catch {
        await store.quarantineEnvelope(signable.outbox_id, keyId, "payload_schema_invalid");
        return { outbox_id: signable.outbox_id, quarantined: true };
      }
      if (parsed.profile !== profile || parsed.key_id !== keyId
        || parsed.event.event_id !== signable.event_id) {
        throw new Error("lifecycle_signing_authority_mismatch");
      }
      const signingInput = profile === "atum.app-lifecycle/1"
        ? lifecycleSigningInput(signable.payload_utf8)
        : lifecycleV2SigningInput(signable.payload_utf8);
      const signatureBytes = sign(null, signingInput, privateKey);
      if (!verify(null, signingInput, publicKeyObject, signatureBytes)) {
        throw new Error("lifecycle_signature_self_check_failed");
      }
      const signature = signatureBytes
        .toString("base64url");
      await store.storeSignature(signable.outbox_id, keyId, signable.payload_utf8, signature);
      return {
        outbox_id: signable.outbox_id,
        event_id: signable.event_id,
        lifecycle_key_id: keyId,
        lifecycle_signature: signature,
      };
    },
  };
}

export type SignableLaunchEnvelope = {
  launch_id: string;
  key_id: string;
  payload_utf8: string;
};

export type LaunchSigningStore = {
  assertKey(keyId: string, publicKey: string): Promise<void>;
  prepareNextEnvelope(keyId: string): Promise<SignableLaunchEnvelope | null>;
  storeSignature(launchId: string, keyId: string, payloadUtf8: string, signature: string): Promise<void>;
  quarantineEnvelope(launchId: string, keyId: string): Promise<void>;
};

/**
 * The app-launch authority (`atum.app-launch/1`). It shares the byte and
 * signature discipline of the lifecycle authority but nothing else: its own
 * store, database role, key ring, and signing domain. A process may host both
 * loops, yet a launch key can never sign a lifecycle envelope or vice versa.
 */
export function createLaunchSigningAuthority(
  store: LaunchSigningStore,
  keyId: string,
  privateKeySeed: string,
) {
  if (!keyIdPattern.test(keyId)) throw new Error("invalid_launch_signing_key_id");
  const { privateKey, publicKeyObject, publicKey } = deriveEd25519KeyPair(privateKeySeed);

  return {
    keyId,
    publicKey,
    async initialize() {
      await store.assertKey(keyId, publicKey);
    },
    async signNextEnvelope() {
      const signable = await store.prepareNextEnvelope(keyId);
      if (!signable) return null;
      if (signable.key_id !== keyId) throw new Error("launch_signing_authority_mismatch");
      let parsed: ReturnType<typeof AppLaunchEnvelopePayloadSchema.parse> | ReturnType<typeof AppLaunchV2PayloadSchema.parse>;
      try {
        const raw = parseCanonicalRequest(signable.payload_utf8, "launch");
        parsed = (raw && typeof raw === "object" && "profile" in raw && raw.profile === "atum.app-launch/2"
          ? AppLaunchV2PayloadSchema : AppLaunchEnvelopePayloadSchema).parse(raw);
      } catch {
        await store.quarantineEnvelope(signable.launch_id, keyId);
        return { launch_id: signable.launch_id, quarantined: true };
      }
      if (parsed.key_id !== keyId || parsed.launch.launch_id !== signable.launch_id) {
        throw new Error("launch_signing_authority_mismatch");
      }
      const signingInput = parsed.profile === "atum.app-launch/2"
        ? appLaunchV2SigningInput(signable.payload_utf8) : appLaunchSigningInput(signable.payload_utf8);
      const signatureBytes = sign(null, signingInput, privateKey);
      if (!verify(null, signingInput, publicKeyObject, signatureBytes)) {
        throw new Error("launch_signature_self_check_failed");
      }
      const signature = signatureBytes.toString("base64url");
      await store.storeSignature(signable.launch_id, keyId, signable.payload_utf8, signature);
      return {
        launch_id: signable.launch_id,
        launch_key_id: keyId,
        launch_signature: signature,
      };
    },
  };
}
