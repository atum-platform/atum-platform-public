import { createHash, createPrivateKey, createPublicKey, randomUUID, sign } from "node:crypto";
import {
  COMPANY_WORK_ASSERTION_TYP,
  COMPANY_WORK_LIMITS,
  CompanyWorkJwksResponseSchema,
  CompanyWorkJwtHeaderSchema,
  CompanyWorkReadAssertionClaimsSchema,
  CompanyWorkTicketClaimsSchema,
  type CompanyWorkAuthority,
  type CompanyWorkClientKind,
  type CompanyWorkEcP256Jwk,
  type CompanyWorkEnabledActionKind,
  type CompanyWorkJwksResponse,
  type CompanyWorkRole,
} from "@atum/protocol";

const SEED_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

export interface CompanyWorkReadAssertionMintInput {
  memberRef: string;
  company: string;
  cgen: number;
  inc: number;
  host: { id: string; epoch: number; link: number };
  designation: { id: string; epoch: number; agen: number };
  env: string;
  authority: CompanyWorkAuthority;
  client: { kind: CompanyWorkClientKind; id: string; epoch: number; jkt: string };
  jti?: string;
  lifetimeSeconds?: number;
}

export interface CompanyWorkTicketMintInput {
  kind: CompanyWorkEnabledActionKind;
  company: string;
  cgen: number;
  inc: number;
  host: { id: string; epoch: number; link: number };
  designation: { id: string; epoch: number; agen: number };
  env: string;
  authority: "reply" | "approve";
  client: { kind: CompanyWorkClientKind; id: string; epoch: number; jkt: string };
  act: { ticket: string; actionId: string; digest: string };
  actor: { ref: string; role: CompanyWorkRole; authority: "reply" | "approve" };
  cnf: { purpose: "identity"; jkt: string; jwk: CompanyWorkEcP256Jwk };
  stampedAt: string;
  jti?: string;
}

export interface CompanyWorkAssertionSigner {
  readonly issuer: string;
  readonly kid: string;
  readonly jwks: CompanyWorkJwksResponse;
  mintReadAssertion(
    input: CompanyWorkReadAssertionMintInput,
    now?: number,
  ): { assertion: string; expiresAt: number };
  mintActionTicket(
    input: CompanyWorkTicketMintInput,
    now?: number,
  ): { ticket: string; expiresAt: number };
}

/**
 * Purpose-separated Ed25519 assertion & action-ticket signer for Company Work
 * (`atum-company-work+jwt`, Plan Rev 4 §6.1, §6.3, boundary rule B6).
 * Completely isolated from `atum-connect-assertion.ts` and `atum-work-phone-assertion.ts`
 * (separate env vars, separate key material, separate `typ`, `space: "company"`, and JWKS endpoint).
 */
export function companyWorkAssertionSigner(
  env: Record<string, string | undefined>,
): CompanyWorkAssertionSigner {
  const encoded = env.ATUM_COMPANY_WORK_ASSERTION_PRIVATE_KEY ?? "";
  const seed = Buffer.from(encoded, "base64url");
  if (seed.length !== 32 || seed.toString("base64url") !== encoded) {
    throw new Error("company_work_signer_unavailable");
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
  if (env.ATUM_COMPANY_WORK_ASSERTION_KEY_ID !== kid) {
    throw new Error("company_work_signer_unavailable");
  }
  const issuer = env.ATUM_COMPANY_WORK_ASSERTION_ISSUER;
  if (!issuer) throw new Error("company_work_policy_unavailable");
  let parsedIssuer: URL;
  try {
    parsedIssuer = new URL(issuer);
  } catch {
    throw new Error("company_work_policy_unavailable");
  }
  if (parsedIssuer.protocol !== "https:" || parsedIssuer.origin !== issuer) {
    throw new Error("company_work_policy_unavailable");
  }

  const exportedJwk = publicKey.export({ format: "jwk" }) as {
    kty?: string;
    crv?: string;
    x?: string;
  };
  const jwks = CompanyWorkJwksResponseSchema.parse({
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

  const encode = (value: unknown) =>
    Buffer.from(JSON.stringify(value), "utf8").toString("base64url");

  function signJwt(claims: unknown): string {
    const header = CompanyWorkJwtHeaderSchema.parse({
      alg: "EdDSA",
      typ: COMPANY_WORK_ASSERTION_TYP,
      kid,
    });
    const signingInput = `${encode(header)}.${encode(claims)}`;
    const sig = sign(null, Buffer.from(signingInput, "utf8"), privateKey).toString("base64url");
    return `${signingInput}.${sig}`;
  }

  return {
    issuer,
    kid,
    jwks,
    mintReadAssertion(
      input: CompanyWorkReadAssertionMintInput,
      now = Math.floor(Date.now() / 1000),
    ) {
      const lifetime = input.lifetimeSeconds ?? COMPANY_WORK_LIMITS.assertionLifetimeMaxSeconds;
      if (
        !Number.isInteger(now)
        || now < 0
        || !Number.isInteger(lifetime)
        || lifetime < 1
        || lifetime > COMPANY_WORK_LIMITS.assertionLifetimeMaxSeconds
      ) {
        throw new Error("invalid_company_work_assertion_lifetime");
      }
      const exp = now + lifetime;
      const claims = CompanyWorkReadAssertionClaimsSchema.parse({
        iss: issuer,
        aud: `atum-company-work:${input.host.id}`,
        sub: input.memberRef,
        iat: now,
        exp,
        jti: input.jti ?? randomUUID(),
        space: "company",
        purpose: "read",
        company: input.company,
        cgen: input.cgen,
        inc: input.inc,
        host: {
          id: input.host.id,
          epoch: input.host.epoch,
          link: input.host.link,
        },
        designation: {
          id: input.designation.id,
          epoch: input.designation.epoch,
          agen: input.designation.agen,
        },
        env: input.env,
        authority: input.authority,
        client: {
          kind: input.client.kind,
          id: input.client.id,
          epoch: input.client.epoch,
          jkt: input.client.jkt,
        },
      });
      return {
        assertion: signJwt(claims),
        expiresAt: exp,
      };
    },
    mintActionTicket(input: CompanyWorkTicketMintInput, now = Math.floor(Date.now() / 1000)) {
      if (!Number.isInteger(now) || now < 0) {
        throw new Error("invalid_company_work_ticket_iat");
      }
      const exp = now + COMPANY_WORK_LIMITS.ticketLifetimeSeconds;
      const claims = CompanyWorkTicketClaimsSchema.parse({
        iss: issuer,
        aud: `atum-company-work:${input.host.id}`,
        sub: input.actor.ref,
        iat: now,
        exp,
        jti: input.jti ?? randomUUID(),
        space: "company",
        purpose: input.kind,
        company: input.company,
        cgen: input.cgen,
        inc: input.inc,
        host: {
          id: input.host.id,
          epoch: input.host.epoch,
          link: input.host.link,
        },
        designation: {
          id: input.designation.id,
          epoch: input.designation.epoch,
          agen: input.designation.agen,
        },
        env: input.env,
        authority: input.authority,
        client: {
          kind: input.client.kind,
          id: input.client.id,
          epoch: input.client.epoch,
          jkt: input.client.jkt,
        },
        act: {
          ticket: input.act.ticket,
          actionId: input.act.actionId,
          digest: input.act.digest,
        },
        actor: {
          ref: input.actor.ref,
          role: input.actor.role,
          authority: input.actor.authority,
        },
        cnf: {
          purpose: input.cnf.purpose,
          jkt: input.cnf.jkt,
          jwk: {
            kty: input.cnf.jwk.kty,
            crv: input.cnf.jwk.crv,
            x: input.cnf.jwk.x,
            y: input.cnf.jwk.y,
          },
        },
        stampedAt: input.stampedAt,
      });
      return {
        ticket: signJwt(claims),
        expiresAt: exp,
      };
    },
  };
}
