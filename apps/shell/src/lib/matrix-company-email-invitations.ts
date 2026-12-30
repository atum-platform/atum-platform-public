import { createCipheriv, createDecipheriv, createHmac, randomBytes, randomUUID } from "node:crypto";

import { identifierFingerprint } from "./identifier-fingerprint.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";

export interface CompanyEmailInvitationService {
  enabled(): boolean;
  /** True when the mail sender (SES) is configured. Independent of creation readiness. */
  deliveryConfigured(): boolean;
  autoClaimState(): "active" | "verification_required";
  create(owner: DomainIdentity, companyId: string, input: unknown): Promise<unknown>;
  /**
   * Member-add email target (company-workspace/1.12). Queues an address-bound invitation under the member-add
   * request receipt and NEVER looks the address up as an account: no MAS call, no account-dependent branch,
   * so the status, body and timing class are the same whether or not an account exists. Identity is verified at claim.
   */
  memberAdd(owner: DomainIdentity, companyId: string, input: unknown): Promise<unknown>;
  claim(owner: DomainIdentity, input: unknown): Promise<unknown>;
  /** Mail state of one invitation the caller created (or administers). Never returns address or token. */
  mailStatus(owner: DomainIdentity, companyId: string, invitationId: string): Promise<unknown>;
}

export interface CompanyEmailInvitationConfiguration {
  enabled(): boolean;
  /** False until the MAS operator-addition invariant is proved in production. */
  verifiedFactsEnabled(): boolean;
  /** Whether the SES sender is configured; the sender itself runs in the cron worker. */
  deliveryConfigured(): boolean;
  inviteLinkPepper(): string | undefined;
  encryptionKey(): string | undefined;
}

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/u;
const MATRIX_USER = /^@[a-z0-9._=\/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const KEY_VERSION = 1;

function fail(status: 400 | 409 | 429 | 503, reason?: ConstructorParameters<typeof MatrixAuthorityError>[4]): never {
  throw new MatrixAuthorityError(status, undefined, undefined, undefined, reason);
}

function inputObject(input: unknown): Record<string, unknown> {
  if (!input || typeof input !== "object" || Array.isArray(input)) fail(400);
  return input as Record<string, unknown>;
}

function normalizeEmail(value: unknown): string {
  if (typeof value !== "string") fail(400);
  const normalized = value.trim().toLowerCase();
  if (!normalized || normalized.length > 254 || !EMAIL.test(normalized)) fail(400);
  return normalized;
}

function secretKey(value: string | undefined, minimumBytes = 32): Buffer {
  if (!value || value.trim() !== value || /[\r\n\0]/u.test(value)) fail(503, "email_invite_identity_unavailable");
  const decoded = Buffer.from(value, "base64url");
  if (decoded.length !== minimumBytes || decoded.toString("base64url") !== value) fail(503, "email_invite_identity_unavailable");
  return decoded;
}

/** True when the key is exactly the strict shape the creator requires (32 bytes, canonical base64url). */
export function isWellFormedEncryptionKey(value: string | undefined): boolean {
  try { secretKey(value); return true; } catch { return false; }
}

/** AES-GCM envelope: version || nonce || tag || ciphertext, represented as Postgres bytea hex.
 * Also seals personal contact invitations (0558), which the same cron sender opens. */
export function sealEnvelope(label: "recipient" | "token", plaintext: string, rawKey: string | undefined): string {
  const key = secretKey(rawKey);
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(Buffer.from(`atum.company-email-invitation/v1\0${label}`, "utf8"));
  const ciphertext = Buffer.concat([cipher.update(plaintext, "utf8"), cipher.final()]);
  return `\\x${Buffer.concat([Buffer.from([1]), nonce, cipher.getAuthTag(), ciphertext]).toString("hex")}`;
}

/** Inverse of `seal`; the cron sender is the only caller. Throws on any mismatch, never returns partial data. */
export function openEnvelope(label: "recipient" | "token", sealed: string, rawKey: string | undefined): string {
  const key = secretKey(rawKey);
  if (typeof sealed !== "string" || !/^\\x[0-9a-f]{60,4096}$/u.test(sealed)) fail(503, "email_invite_identity_unavailable");
  const bytes = Buffer.from(sealed.slice(2), "hex");
  if (bytes[0] !== 1 || bytes.length < 30) fail(503, "email_invite_identity_unavailable");
  const decipher = createDecipheriv("aes-256-gcm", key, bytes.subarray(1, 13));
  decipher.setAAD(Buffer.from(`atum.company-email-invitation/v1\0${label}`, "utf8"));
  decipher.setAuthTag(bytes.subarray(13, 29));
  try {
    return Buffer.concat([decipher.update(bytes.subarray(29)), decipher.final()]).toString("utf8");
  } catch { return fail(503, "email_invite_identity_unavailable"); }
}

function tokenDigest(token: string, pepper: string | undefined): string {
  if (!pepper || Buffer.byteLength(pepper, "utf8") < 32 || /[\r\n\0]/u.test(pepper))
    fail(503, "email_invite_identity_unavailable");
  return createHmac("sha256", pepper).update(`atum.company-workspace/1.2\0${token}`, "utf8").digest("hex");
}

function response(value: unknown, kind: "create" | "claim"): unknown {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail(503, "email_invite_identity_unavailable");
  const item = value as Record<string, unknown>;
  if (kind === "create") {
    if (Object.keys(item).sort().join(",") !== "expiresAt,invitationId,mailStatus,replayed,schemaVersion,state"
      || item.schemaVersion !== 10 || !UUID.test(String(item.invitationId)) || item.state !== "accepted"
      || item.mailStatus !== "accepted" || !Number.isSafeInteger(item.expiresAt) || typeof item.replayed !== "boolean")
      fail(503, "email_invite_identity_unavailable");
  } else if (Object.keys(item).sort().join(",") !== "outcomes,replayed,schemaVersion"
    || item.schemaVersion !== 10 || !Array.isArray(item.outcomes) || item.outcomes.length > 100
    || typeof item.replayed !== "boolean") fail(503, "email_invite_identity_unavailable");
  return value;
}

function statusResponse(value: unknown): unknown {
  const item = value as Record<string, unknown> | null;
  if (!item || typeof item !== "object" || Array.isArray(item)
    || Object.keys(item).sort().join(",") !== "failure,invitationId,mailStatus,schemaVersion,sentAt"
    || item.schemaVersion !== 10 || !UUID.test(String(item.invitationId))
    || !["queued", "sent", "failed", "cancelled"].includes(String(item.mailStatus))
    || !(item.sentAt === null || Number.isSafeInteger(item.sentAt))
    || !(item.failure === null || ["rejected", "exhausted", "unconfirmed"].includes(String(item.failure))))
    fail(503, "email_invite_identity_unavailable");
  return value;
}

export function companyEmailInvitations(dependencies: {
  rpc: Rpc;
  mas: Pick<MasAuthority, "emailByAddress" | "verifiedEmails">;
  config: CompanyEmailInvitationConfiguration;
}): CompanyEmailInvitationService {
  const available = () => {
    if (!dependencies.config.enabled() || !dependencies.mas.emailByAddress) return false;
    try {
      secretKey(dependencies.config.encryptionKey());
      tokenDigest("configuration-probe", dependencies.config.inviteLinkPepper());
      return identifierFingerprint("email", "configuration-probe@example.invalid") !== null;
    } catch { return false; }
  };
  const requireAvailable = () => { if (!available()) fail(503, "email_invite_identity_unavailable"); };
  const fingerprint = (email: string) => {
    const value = identifierFingerprint("email", email);
    if (value === null) fail(503, "email_invite_identity_unavailable");
    return value;
  };
  return {
    enabled: available,
    deliveryConfigured: () => dependencies.config.deliveryConfigured(),
    autoClaimState: () => available() && dependencies.config.verifiedFactsEnabled() && dependencies.mas.verifiedEmails
      ? "active" : "verification_required",
    async create(owner, companyId, raw) {
      requireAvailable();
      const input = inputObject(raw);
      if (Object.keys(input).sort().join(",") !== "email,locale,requestId" || !UUID.test(String(input.requestId))
        || !["vi", "en"].includes(String(input.locale))) fail(400);
      const email = normalizeEmail(input.email);
      // Authority is checked before the private MAS lookup and rechecked by create.
      // Coordinator decision 2026-11-06 (PR #801 round 3): exact-email people search is an owner-approved product
      // feature (roster search finds people by exact email), so whether an address has an account is not a secret
      // this route must hide. What it must not do is fail differently by account state: a VERIFIED match becomes a
      // directory invitation the invitee sees in the app; an unverified match and an absent address both become the
      // same address-bound invitation (no 503 for "unverified"). Every outcome returns the same accepted envelope.
      const authorized = await dependencies.rpc("company_email_invitation_authorize",
        { p_actor: owner.principal, p_company: companyId });
      if (authorized !== true) fail(503, "email_invite_identity_unavailable");
      if (!dependencies.mas.emailByAddress) fail(503, "email_invite_identity_unavailable");
      const resolution = await dependencies.mas.emailByAddress(email);
      const target = resolution.state === "verified" && MATRIX_USER.test(resolution.matrixUser)
        ? resolution.matrixUser : null;
      const token = randomBytes(32).toString("base64url");
      const answer = await dependencies.rpc("company_email_invitation_create", {
        p_actor: owner.principal,
        p_company: companyId,
        p_request: input.requestId,
        p_email_fingerprint: fingerprint(email),
        p_fingerprint_key_version: KEY_VERSION,
        p_target_matrix_user: target,
        p_link: randomUUID(),
        p_token_digest: tokenDigest(token, dependencies.config.inviteLinkPepper()),
        p_recipient_ciphertext: sealEnvelope("recipient", email, dependencies.config.encryptionKey()),
        p_token_ciphertext: sealEnvelope("token", token, dependencies.config.encryptionKey()),
        p_locale: input.locale,
      });
      return response(answer, "create");
    },
    async memberAdd(owner, companyId, raw) {
      requireAvailable();
      const input = inputObject(raw);
      if (Object.keys(input).sort().join(",") !== "email,locale,requestId,role" || !UUID.test(String(input.requestId))
        || !["vi", "en"].includes(String(input.locale)) || input.role !== "member") fail(400);
      const email = normalizeEmail(input.email);
      const token = randomBytes(32).toString("base64url");
      const answer = await dependencies.rpc("company_member_add_email_v112", {
        p_actor: owner.principal,
        p_company: companyId,
        p_request: input.requestId,
        p_role: input.role,
        p_email_fingerprint: fingerprint(email),
        p_fingerprint_key_version: KEY_VERSION,
        p_link: randomUUID(),
        p_token_digest: tokenDigest(token, dependencies.config.inviteLinkPepper()),
        p_recipient_ciphertext: sealEnvelope("recipient", email, dependencies.config.encryptionKey()),
        p_token_ciphertext: sealEnvelope("token", token, dependencies.config.encryptionKey()),
        p_locale: input.locale,
      });
      return answer;
    },
    async mailStatus(owner, companyId, invitationId) {
      requireAvailable();
      if (!UUID.test(companyId) || !UUID.test(invitationId)) fail(400);
      const answer = await dependencies.rpc("company_email_invitation_status",
        { p_actor: owner.principal, p_company: companyId, p_invitation: invitationId });
      return statusResponse(answer);
    },
    async claim(owner, raw) {
      requireAvailable();
      const input = inputObject(raw);
      if (Object.keys(input).join(",") !== "requestId" || !UUID.test(String(input.requestId))) fail(400);
      if (!dependencies.config.verifiedFactsEnabled() || !dependencies.mas.verifiedEmails)
        fail(503, "email_invite_verification_unavailable");
      const facts = await dependencies.mas.verifiedEmails({ issuer: owner.issuer, masUser: owner.subject });
      if (facts.state !== "verified") fail(503, "email_invite_verification_unavailable");
      const fingerprints = [...new Set(facts.facts.map(fact => fingerprint(normalizeEmail(fact.email))))]
        .map(value => ({ fingerprint: value, keyVersion: KEY_VERSION }));
      const answer = await dependencies.rpc("company_email_invitation_claim", {
        p_actor: owner.principal, p_issuer: owner.issuer, p_request: input.requestId, p_fingerprints: fingerprints,
      });
      return response(answer, "claim");
    },
  };
}
