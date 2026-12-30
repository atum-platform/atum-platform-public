import { createHash, createPrivateKey, createPublicKey, randomUUID, sign } from "node:crypto";
import {
  WORK_PHONE_ASSERTION_TYP,
  WORK_PHONE_LIMITS,
  WorkPhoneAssertionClaimsSchema,
  WorkPhoneAssertionHeaderSchema,
  WorkPhoneJwksResponseSchema,
  type WorkPhoneJwksResponse,
  type WorkPhonePurpose,
} from "@atum/protocol";

const SEED_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

export interface WorkPhoneAssertionMintInput {
  owner: string;
  purpose: WorkPhonePurpose;
  mac: { id: string; epoch: number; route: number };
  env: string;
  phone: { id: string; epoch: number };
  phoneKeyId: string;
  grantGen: number;
  clsGen: number;
  jti?: string;
  lifetimeSeconds?: number;
}

export interface WorkPhoneAssertionSigner {
  readonly issuer: string;
  readonly kid: string;
  readonly jwks: WorkPhoneJwksResponse;
  mint(input: WorkPhoneAssertionMintInput, now?: number): { assertion: string; expiresAt: number };
}

/**
 * Purpose-separated Ed25519 assertion signer for RD-7 Mobile Work (`atum-work-phone+jwt`).
 * Completely isolated from `atum-connect-assertion.ts` (separate env vars, separate key material,
 * separate `typ` and JWKS endpoint).
 */
export function workPhoneAssertionSigner(
  env: Record<string, string | undefined>,
): WorkPhoneAssertionSigner {
  const encoded = env.ATUM_WORK_PHONE_ASSERTION_PRIVATE_KEY ?? "";
  const seed = Buffer.from(encoded, "base64url");
  if (seed.length !== 32 || seed.toString("base64url") !== encoded) {
    throw new Error("work_phone_signer_unavailable");
  }
  const privateKey = createPrivateKey({
    key: Buffer.concat([SEED_PKCS8_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
  const publicKey = createPublicKey(privateKey);
  const kid = createHash("sha256")
    .update(publicKey.export({ format: "der", type: "spki" }))
    .digest("base64url");
  if (env.ATUM_WORK_PHONE_ASSERTION_KEY_ID !== kid) {
    throw new Error("work_phone_signer_unavailable");
  }
  const issuer = env.ATUM_WORK_PHONE_ASSERTION_ISSUER;
  if (!issuer) throw new Error("work_phone_policy_unavailable");
  let parsedIssuer: URL;
  try {
    parsedIssuer = new URL(issuer);
  } catch {
    throw new Error("work_phone_policy_unavailable");
  }
  if (parsedIssuer.protocol !== "https:" || parsedIssuer.origin !== issuer) {
    throw new Error("work_phone_policy_unavailable");
  }

  const exportedJwk = publicKey.export({ format: "jwk" }) as { kty?: string; crv?: string; x?: string };
  const jwks = WorkPhoneJwksResponseSchema.parse({
    keys: [
      {
        kty: exportedJwk.kty,
        crv: exportedJwk.crv,
        x: exportedJwk.x,
        kid,
        alg: "EdDSA",
        use: "sig",
      },
    ],
  });

  return {
    issuer,
    kid,
    jwks,
    mint(input: WorkPhoneAssertionMintInput, now = Math.floor(Date.now() / 1000)) {
      const lifetime = input.lifetimeSeconds ?? WORK_PHONE_LIMITS.assertionLifetimeMaxSeconds;
      if (
        !Number.isInteger(now)
        || now < 0
        || !Number.isInteger(lifetime)
        || lifetime < 1
        || lifetime > WORK_PHONE_LIMITS.assertionLifetimeMaxSeconds
      ) {
        throw new Error("invalid_work_phone_assertion_lifetime");
      }
      const exp = now + lifetime;
      const header = WorkPhoneAssertionHeaderSchema.parse({
        alg: "EdDSA",
        typ: WORK_PHONE_ASSERTION_TYP,
        kid,
      });
      const claims = WorkPhoneAssertionClaimsSchema.parse({
        iss: issuer,
        aud: `atum-work-phone:${input.mac.id}`,
        sub: input.owner,
        iat: now,
        exp,
        jti: input.jti ?? randomUUID(),
        space: "personal",
        purpose: input.purpose,
        mac: {
          id: input.mac.id,
          epoch: input.mac.epoch,
          route: input.mac.route,
        },
        env: input.env,
        phone: {
          id: input.phone.id,
          epoch: input.phone.epoch,
        },
        cnf: {
          jkt: input.phoneKeyId,
        },
        grant_gen: input.grantGen,
        cls_gen: input.clsGen,
      });
      const encode = (value: unknown) => Buffer.from(JSON.stringify(value), "utf8").toString("base64url");
      const signingInput = `${encode(header)}.${encode(claims)}`;
      const sig = sign(null, Buffer.from(signingInput, "utf8"), privateKey).toString("base64url");
      return {
        assertion: `${signingInput}.${sig}`,
        expiresAt: exp,
      };
    },
  };
}
