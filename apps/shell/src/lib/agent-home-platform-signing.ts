import {
  createHash,
  createPrivateKey,
  createPublicKey,
  randomBytes,
  randomUUID,
  sign,
  type KeyObject,
} from "node:crypto";

import { canonicalJson } from "@atum/protocol";

export const AGENT_HOME_V24_SIGNING_DOMAIN = "atum.device-service.v3\0";
const ED25519_PRIVATE_SEED_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const KEY_ID = /^[A-Za-z0-9_-]{43}$/u;

export interface AgentHomePlatformSignedMeta {
  requestId: string;
  commandId: string;
  signer: "platform_controller";
  signerKeyId: string;
  sequence: number;
  issuedAt: number;
  expiresAt: number;
  nonce: string;
  signature: string;
}

export interface AgentHomePlatformSigner {
  readonly keyId: string;
  sign<T extends Record<string, unknown>>(
    message: string,
    payload: T,
    options: {
      requestId: string;
      sequence: number;
      metaPath?: "top" | "common";
      replaySeed?: { commandId: string; issuedAt: number; expiresAt: number; nonce: string };
    },
  ): T;
}

function unsignedEnvelope(value: Record<string, unknown>, metaPath: "top" | "common"): Record<string, unknown> {
  const copy = structuredClone(value);
  const holder = metaPath === "common"
    ? copy.common as Record<string, unknown>
    : copy;
  const meta = holder.meta as Record<string, unknown>;
  delete meta.signature;
  return copy;
}

/** Frozen 2.4 signing bytes. The contract inherits device-service/3's domain. */
export function agentHomeV24SignedBytes(
  message: string,
  value: Record<string, unknown>,
  metaPath: "top" | "common" = "top",
): Buffer {
  return Buffer.from(
    `${AGENT_HOME_V24_SIGNING_DOMAIN}${message}\0${canonicalJson(unsignedEnvelope(value, metaPath))}`,
    "utf8",
  );
}

function privateKeyFromSeed(seed: Buffer): KeyObject {
  return createPrivateKey({
    key: Buffer.concat([ED25519_PRIVATE_SEED_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
}

export function createAgentHomePlatformSigner(
  environment: Record<string, string | undefined>,
  options: {
    now?(): number;
    randomBytes?(size: number): Buffer;
    randomUUID?(): string;
  } = {},
): AgentHomePlatformSigner | null {
  const configuredKeyId = environment.ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID;
  const encodedSeed = environment.ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY;
  if (!configuredKeyId && !encodedSeed) return null;
  if (!configuredKeyId || !encodedSeed || !KEY_ID.test(configuredKeyId)) {
    throw new Error("agent_home_platform_signing_config_invalid");
  }
  let seed: Buffer;
  try {
    seed = Buffer.from(encodedSeed, "base64url");
  } catch {
    throw new Error("agent_home_platform_signing_config_invalid");
  }
  if (seed.byteLength !== 32 || seed.toString("base64url") !== encodedSeed) {
    throw new Error("agent_home_platform_signing_config_invalid");
  }
  const privateKey = privateKeyFromSeed(seed);
  const publicDer = createPublicKey(privateKey).export({ format: "der", type: "spki" });
  const actualKeyId = createHash("sha256").update(publicDer).digest("base64url");
  if (actualKeyId !== configuredKeyId) throw new Error("agent_home_platform_signing_key_mismatch");
  const now = options.now ?? Date.now;
  const nonce = options.randomBytes ?? randomBytes;
  const command = options.randomUUID ?? randomUUID;

  return {
    keyId: actualKeyId,
    sign<T extends Record<string, unknown>>(
      message: string,
      payload: T,
      signing: {
        requestId: string;
        sequence: number;
        metaPath?: "top" | "common";
        replaySeed?: { commandId: string; issuedAt: number; expiresAt: number; nonce: string };
      },
    ): T {
      const issuedAt = signing.replaySeed?.issuedAt ?? now();
      if (signing.replaySeed && (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u.test(signing.replaySeed.commandId)
        || !/^[A-Za-z0-9_-]{43}$/u.test(signing.replaySeed.nonce)
        || !Number.isSafeInteger(signing.replaySeed.issuedAt)
        || !Number.isSafeInteger(signing.replaySeed.expiresAt)
        || signing.replaySeed.expiresAt <= signing.replaySeed.issuedAt
        || signing.replaySeed.expiresAt > signing.replaySeed.issuedAt + 7_200_000)) {
        throw new Error("agent_home_platform_signing_seed_invalid");
      }
      const meta: AgentHomePlatformSignedMeta = {
        requestId: signing.requestId,
        commandId: signing.replaySeed?.commandId ?? command(),
        signer: "platform_controller",
        signerKeyId: actualKeyId,
        sequence: signing.sequence,
        issuedAt,
        expiresAt: signing.replaySeed?.expiresAt ?? issuedAt + 15_000,
        nonce: signing.replaySeed?.nonce ?? nonce(32).toString("base64url"),
        signature: "",
      };
      const metaPath = signing.metaPath ?? "top";
      let envelope: Record<string, unknown> = structuredClone(payload);
      if (metaPath === "common") {
        const common = envelope.common;
        if (!common || typeof common !== "object" || Array.isArray(common)) {
          throw new Error("agent_home_platform_signing_payload_invalid");
        }
        const { meta: _untrustedMeta, ...commonPayload } = common as Record<string, unknown>;
        envelope.common = { meta, ...commonPayload };
      } else {
        const { meta: _untrustedMeta, ...topPayload } = envelope;
        envelope = { meta, ...topPayload };
      }
      meta.signature = sign(null, agentHomeV24SignedBytes(message, envelope, metaPath), privateKey).toString("base64url");
      return envelope as T;
    },
  };
}
