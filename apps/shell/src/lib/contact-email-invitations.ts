import { randomBytes } from "node:crypto";

import { identifierFingerprint } from "./identifier-fingerprint.ts";
import { inviteLinkTokenDigest } from "./invite-link-digest.ts";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";
import { isWellFormedEncryptionKey, sealEnvelope } from "./matrix-company-email-invitations.ts";
import { isPlainObject } from "./http-guards.ts";

/**
 * Personal "join Atum" invitations (0558, owner 2026-11-25 "Add contacts"). An address with no
 * account gets a sign-up invitation; the invitee accepts it by opening the link signed in, which
 * returns the inviter to message. Reuses the Team Space pieces as they are: the email fingerprint,
 * the AES-GCM envelope and key, the bearer digest and pepper, and the cron SES sender. The address
 * is never looked up as an account here (the desktop's exact-email people search already does that
 * before it offers an invitation), so this route answers the same whatever the address is.
 */
export interface ContactInvitationConfiguration {
  enabled(): boolean;
  autoConnectEnabled?: (() => boolean) | undefined;
  inviteLinkPepper(): string | undefined;
  encryptionKey(): string | undefined;
}

export type UserAccountDataReader = (matrixUser: string) => Promise<Record<string, unknown>>;

export interface ContactInvitations {
  invite(owner: DomainIdentity, input: unknown): Promise<ContactInviteResult>;
  accept(owner: DomainIdentity, input: unknown): Promise<ContactAcceptResult>;
}

export type ContactInviteResult =
  | { state: "invited"; expiresAt: number }
  | { state: "limited"; retryAfterSeconds: number };
export type ContactAcceptResult =
  | { state: "accepted"; inviterMatrixUser: string }
  | { state: "self" | "unavailable" };

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/u;
const TOKEN = /^[A-Za-z0-9_-]{43,128}$/u;
const MATRIX_USER = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const IGNORED_MATRIX_USER = /^@[a-z0-9._=/+-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const KEY_VERSION = 1;

const invalid = (): never => { throw new MatrixAuthorityError(400); };
const unavailable = (): never => {
  throw new MatrixAuthorityError(503, undefined, undefined, undefined, "email_invite_identity_unavailable");
};

function exact(input: unknown, keys: string): Record<string, unknown> {
  if (!input || typeof input !== "object" || Array.isArray(input)) invalid();
  const value = input as Record<string, unknown>;
  if (Object.keys(value).sort().join(",") !== keys) invalid();
  return value;
}

function ignoredUsersFromAccountData(globalData: unknown): Record<string, unknown> | null {
  if (!isPlainObject(globalData)) return null;
  if (!Object.hasOwn(globalData, "m.ignored_user_list")) return {};
  const entry = globalData["m.ignored_user_list"];
  if (!isPlainObject(entry) || !Object.hasOwn(entry, "ignored_users")) return null;
  const users = entry.ignored_users;
  if (!isPlainObject(users)) return null;
  for (const key of Object.keys(users)) {
    if (key.length > 255 || !IGNORED_MATRIX_USER.test(key)) return null;
    const value = users[key];
    if (!isPlainObject(value) || Object.keys(value).length !== 0) return null;
  }
  return users;
}

async function canAutoConnect(
  accountData: UserAccountDataReader | undefined,
  inviterMatrixUser: string,
  actorMatrixUser: string,
): Promise<boolean> {
  if (!accountData) return false;
  let inviterGlobal: unknown;
  let actorGlobal: unknown;
  try {
    [inviterGlobal, actorGlobal] = await Promise.all([
      accountData(inviterMatrixUser),
      accountData(actorMatrixUser),
    ]);
  } catch {
    return false;
  }
  const inviterIgnored = ignoredUsersFromAccountData(inviterGlobal);
  const actorIgnored = ignoredUsersFromAccountData(actorGlobal);
  if (inviterIgnored === null || actorIgnored === null) return false;
  if (Object.hasOwn(inviterIgnored, actorMatrixUser) || Object.hasOwn(actorIgnored, inviterMatrixUser)) {
    return false;
  }
  return true;
}

function parseAcceptAnswer(answer: Record<string, unknown> | null): ContactAcceptResult {
  if (answer?.schemaVersion !== 1) unavailable();
  if (answer!.state === "accepted" && typeof answer!.inviterMatrixUser === "string"
    && MATRIX_USER.test(answer!.inviterMatrixUser)) {
    return { state: "accepted", inviterMatrixUser: answer!.inviterMatrixUser };
  }
  if (answer!.state === "self" || answer!.state === "unavailable") return { state: answer!.state };
  return unavailable();
}

export function contactEmailInvitations(dependencies: {
  rpc: Rpc;
  config: ContactInvitationConfiguration;
  accountData?: UserAccountDataReader | undefined;
}): ContactInvitations {
  const ready = () => {
    const { config } = dependencies;
    if (!config.enabled() || !isWellFormedEncryptionKey(config.encryptionKey())) unavailable();
    if (inviteLinkTokenDigest("configuration-probe", config.inviteLinkPepper()) === null) unavailable();
  };
  const digest = (token: string) => inviteLinkTokenDigest(token, dependencies.config.inviteLinkPepper()) ?? unavailable();
  return {
    async invite(owner, raw) {
      ready();
      const input = exact(raw, "email,locale,requestId");
      if (!UUID.test(String(input.requestId)) || !["vi", "en"].includes(String(input.locale))) invalid();
      if (typeof input.email !== "string") invalid();
      const email = (input.email as string).trim().toLowerCase();
      if (!email || email.length > 254 || !EMAIL.test(email)) invalid();
      const fingerprint = identifierFingerprint("email", email) ?? unavailable();
      const token = randomBytes(32).toString("base64url");
      const key = dependencies.config.encryptionKey();
      const answer = await dependencies.rpc("contact_invitation_create", {
        p_actor: owner.principal,
        p_request: input.requestId,
        p_email_fingerprint: fingerprint,
        p_fingerprint_key_version: KEY_VERSION,
        p_token_digest: digest(token),
        p_recipient_ciphertext: sealEnvelope("recipient", email, key),
        p_token_ciphertext: sealEnvelope("token", token, key),
        p_locale: input.locale,
      }) as Record<string, unknown> | null;
      if (answer?.schemaVersion !== 1) unavailable();
      if (answer!.state === "queued" && Number.isSafeInteger(answer!.expiresAt))
        return { state: "invited", expiresAt: Number(answer!.expiresAt) };
      if (answer!.state === "limited" && Number.isSafeInteger(answer!.retryAfterSeconds))
        return { state: "limited", retryAfterSeconds: Math.min(86_400, Math.max(1, Number(answer!.retryAfterSeconds))) };
      return unavailable();
    },
    async accept(owner, raw) {
      ready();
      const input = exact(raw, "token");
      if (typeof input.token !== "string" || !TOKEN.test(input.token)) invalid();
      const tokenDigest = digest(input.token as string);
      if (dependencies.config.autoConnectEnabled?.() !== true) {
        return parseAcceptAnswer(await dependencies.rpc("contact_invitation_accept", {
          p_actor: owner.principal, p_token_digest: tokenDigest,
        }) as Record<string, unknown> | null);
      }
      const peek = await dependencies.rpc("contact_invitation_peek", {
        p_actor: owner.principal, p_token_digest: tokenDigest,
      }) as Record<string, unknown> | null;
      if (peek?.schemaVersion !== 1) unavailable();
      if (peek!.state === "none") {
        return parseAcceptAnswer(await dependencies.rpc("contact_invitation_accept", {
          p_actor: owner.principal, p_token_digest: tokenDigest,
        }) as Record<string, unknown> | null);
      }
      if (peek!.state !== "claimable"
        || typeof peek!.inviterMatrixUser !== "string" || !MATRIX_USER.test(peek!.inviterMatrixUser)
        || typeof peek!.actorMatrixUser !== "string" || !MATRIX_USER.test(peek!.actorMatrixUser)) {
        unavailable();
      }
      const inviterMatrixUser = peek!.inviterMatrixUser as string;
      const actorMatrixUser = peek!.actorMatrixUser as string;
      const connect = await canAutoConnect(dependencies.accountData, inviterMatrixUser, actorMatrixUser);
      return parseAcceptAnswer(await dependencies.rpc("contact_invitation_accept_connect", {
        p_actor: owner.principal,
        p_token_digest: tokenDigest,
        p_connect: connect,
        p_expected_inviter: inviterMatrixUser,
      }) as Record<string, unknown> | null);
    },
  };
}
