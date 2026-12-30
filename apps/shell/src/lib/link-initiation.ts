import "server-only";

import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import { claimRedemptionUri, decodeBindingKey, UUID_PATTERN } from "@/lib/claims";
import { LINK_INITIATION_HINT_COOKIE } from "@/lib/link-initiation-constants";

export { LINK_INITIATION_HINT_COOKIE };

export const LINK_INITIATION_COOKIE = "atum_link_initiation";
export const LINK_INITIATION_TICKET_PATTERN = /^[A-Za-z0-9_-]{43}$/u;
export const LINK_INITIATION_ATTEMPT_PATTERN = LINK_INITIATION_TICKET_PATTERN;
const LINK_INITIATION_AAD = Buffer.from("atum.link-initiation/1", "utf8");

export type LinkInitiationBinding = {
  initiation_id: string;
  user_id: string;
  app_id: string;
  issued_at: number;
};

export function linkInitiationEnabled(environment: Readonly<Record<string, string | undefined>> = process.env) {
  return environment.ATUM_LINK_INITIATION_ENABLED === "true";
}

export function mintLinkInitiationTicket() {
  const ticket = randomBytes(32).toString("base64url");
  const providerAttempt = randomBytes(32).toString("base64url");
  return {
    ticket,
    ticketHash: linkInitiationTokenHash(ticket),
    providerAttempt,
    providerAttemptHash: linkInitiationTokenHash(providerAttempt),
  };
}

export function linkInitiationTicketHash(ticket: string) {
  return linkInitiationTokenHash(ticket);
}

export function linkInitiationTokenHash(token: string) {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

export function linkInitiationStartUrl(
  ticket: string,
  providerAttempt: string,
  environment: Readonly<Record<string, string | undefined>> = process.env,
) {
  const redemption = claimRedemptionUri(environment);
  if (!redemption || !LINK_INITIATION_TICKET_PATTERN.test(ticket)
    || !LINK_INITIATION_ATTEMPT_PATTERN.test(providerAttempt)) return null;
  const url = new URL("/link/start", redemption);
  url.searchParams.set("t", ticket);
  url.searchParams.set("a", providerAttempt);
  return url.toString();
}

export async function issueLinkInitiation(
  service: SupabaseClient,
  userId: string,
  appId: string,
  origin: "desktop" | "browser",
) {
  const { ticket, ticketHash, providerAttempt, providerAttemptHash } = mintLinkInitiationTicket();
  const authorizeUrl = linkInitiationStartUrl(ticket, providerAttempt);
  if (!authorizeUrl) return null;
  const { data, error } = await service.schema("atum").rpc("issue_app_link_initiation_v2", {
    target_user_id: userId,
    target_app_id: appId,
    candidate_origin: origin,
    candidate_ticket_hash: ticketHash,
    candidate_provider_attempt_hash: providerAttemptHash,
    ticket_ttl_seconds: 120,
    binding_ttl_seconds: 1800,
  });
  const result = data as { initiation_id?: unknown } | null;
  if (error || typeof result?.initiation_id !== "string" || !UUID_PATTERN.test(result.initiation_id)) return null;
  return { authorizeUrl, initiationId: result.initiation_id };
}

export function sealLinkInitiationBinding(binding: LinkInitiationBinding, key: Buffer) {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(LINK_INITIATION_AAD);
  const payload = Buffer.concat([cipher.update(JSON.stringify(binding), "utf8"), cipher.final()]);
  return Buffer.concat([iv, cipher.getAuthTag(), payload]).toString("base64url");
}

export function openLinkInitiationBinding(
  sealed: string | undefined,
  key: Buffer,
  maxAgeMs = 30 * 60_000,
): LinkInitiationBinding | null {
  if (!sealed) return null;
  try {
    const raw = Buffer.from(sealed, "base64url");
    if (raw.length <= 28) return null;
    const decipher = createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
    decipher.setAuthTag(raw.subarray(12, 28));
    decipher.setAAD(LINK_INITIATION_AAD);
    const value: unknown = JSON.parse(Buffer.concat([
      decipher.update(raw.subarray(28)), decipher.final(),
    ]).toString("utf8"));
    if (!value || typeof value !== "object" || Array.isArray(value)) return null;
    const record = value as Record<string, unknown>;
    if (Object.keys(record).length !== 4
      || !UUID_PATTERN.test(String(record.initiation_id))
      || !UUID_PATTERN.test(String(record.user_id))
      || !UUID_PATTERN.test(String(record.app_id))
      || typeof record.issued_at !== "number" || !Number.isFinite(record.issued_at)
      || Date.now() - record.issued_at > maxAgeMs || record.issued_at - Date.now() > 60_000) return null;
    return {
      initiation_id: String(record.initiation_id),
      user_id: String(record.user_id),
      app_id: String(record.app_id),
      issued_at: record.issued_at,
    };
  } catch {
    return null;
  }
}

export function linkInitiationKey() {
  return decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
}
