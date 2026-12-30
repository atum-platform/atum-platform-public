import { createHash, createPrivateKey, createPublicKey, randomUUID, sign } from "node:crypto";
import {
  WORK_DESKTOP_PEER_ASSERTION_TYP, WORK_DESKTOP_PEER_LIMITS,
  WorkDesktopPeerAssertionClaims11Schema, WorkDesktopPeerAssertionClaimsSchema,
  type WorkDesktopPeerAssertionClaims, type WorkDesktopPeerAssertionClaims11,
} from "@atum/protocol";

const SEED_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const encode = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url");

export function workDesktopPeerAssertionSigner(env: Record<string, string | undefined>) {
  const encoded = env.ATUM_WORK_DESKTOP_PEER_ASSERTION_PRIVATE_KEY ?? "";
  const seed = Buffer.from(encoded, "base64url");
  if (seed.length !== 32 || seed.toString("base64url") !== encoded) {
    throw new Error("desktop_peer_signer_unavailable");
  }
  const privateKey = createPrivateKey({
    key: Buffer.concat([SEED_PKCS8_PREFIX, seed]), format: "der", type: "pkcs8",
  });
  const publicKey = createPublicKey(privateKey);
  const kid = createHash("sha256").update(publicKey.export({ format: "der", type: "spki" })).digest("base64url");
  const issuer = env.ATUM_WORK_DESKTOP_PEER_ASSERTION_ISSUER ?? "https://api.atumplatform.com";
  if (env.ATUM_WORK_DESKTOP_PEER_ASSERTION_KEY_ID !== kid
    || !WorkDesktopPeerAssertionClaimsSchema.shape.iss.safeParse(issuer).success) {
    throw new Error("desktop_peer_signer_unavailable");
  }
  return {
    issuer, kid,
    jwks: { keys: [{ ...publicKey.export({ format: "jwk" }), kid, alg: "EdDSA", use: "sig" }] },
    /** A caller with a `kind` gets 1.1 claims. `assertionId` is the id already recorded with its binding. */
    mint(input: Pick<WorkDesktopPeerAssertionClaims, "sub" | "target" | "env">
      & { caller: WorkDesktopPeerAssertionClaims["caller"] | WorkDesktopPeerAssertionClaims11["caller"] },
      now = Math.floor(Date.now() / 1000), assertionId: string = randomUUID()) {
      const header = { alg: "EdDSA", typ: WORK_DESKTOP_PEER_ASSERTION_TYP, kid };
      const claims = ("kind" in input.caller ? WorkDesktopPeerAssertionClaims11Schema : WorkDesktopPeerAssertionClaimsSchema).parse({
        iss: issuer, aud: "atum-work-desktop-peer:" + input.target.id, sub: input.sub,
        iat: now, exp: now + WORK_DESKTOP_PEER_LIMITS.assertionTtlSeconds, jti: assertionId,
        caller: input.caller, target: input.target, env: input.env,
      });
      const payload = encode(header) + "." + encode(claims);
      const signature = sign(null, Buffer.from(payload), privateKey).toString("base64url");
      return { assertion: payload + "." + signature, expiresAt: claims.exp };
    },
  };
}
