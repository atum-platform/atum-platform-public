import { identifierFingerprint } from "./identifier-fingerprint.ts";

type Resource = { type?: unknown; id?: unknown; attributes?: unknown };
type Page = { data?: unknown; links?: unknown };

export interface AllowanceIdentity {
  kind: "email" | "google";
  fingerprint: string;
}

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function completeResources(value: unknown, type: string, maximum: number): Resource[] {
  if (!object(value) || !Array.isArray(value.data) || value.data.length > maximum || !object(value.links)
    || (value.links.next !== undefined && value.links.next !== null)) throw new Error("allowance_identity_unavailable");
  const resources = value.data as Resource[];
  if (!resources.every(resource => object(resource) && resource.type === type
    && typeof resource.id === "string" && object(resource.attributes))) {
    throw new Error("allowance_identity_unavailable");
  }
  return resources;
}

/** Resolve one stable verified identity without retaining provider payloads. */
export function allowanceIdentityFromMas(
  masUser: string,
  linksPage: Page,
  providersPage: Page,
  emailsPage: Page,
  rawKey = process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY,
): AllowanceIdentity {
  const links = completeResources(linksPage, "upstream-oauth-link", 8);
  const providers = completeResources(providersPage, "upstream-oauth-provider", 32);
  const emails = completeResources(emailsPage, "user-email", 8);
  const googleProviders = new Set(providers.filter(provider =>
    (provider.attributes as Record<string, unknown>).issuer === "https://accounts.google.com")
    .map(provider => provider.id as string));
  const googleSubjects = [...new Set(links.flatMap(link => {
    const attributes = link.attributes as Record<string, unknown>;
    const subject = attributes.subject;
    return attributes.user_id === masUser && googleProviders.has(String(attributes.provider_id))
      && typeof subject === "string" && subject.length >= 1 && subject.length <= 1024
      && subject.trim() === subject && !/[\u0000-\u001f\u007f]/u.test(subject) ? [subject] : [];
  }))];
  if (googleSubjects.length > 1) throw new Error("allowance_identity_ambiguous");
  if (googleSubjects.length === 1) {
    const fingerprint = identifierFingerprint("google", `https://accounts.google.com\0${googleSubjects[0]}`, rawKey);
    if (!fingerprint) throw new Error("allowance_identity_unavailable");
    return { kind: "google", fingerprint };
  }
  const normalizedEmails = [...new Set(emails.flatMap(email => {
    const attributes = email.attributes as Record<string, unknown>;
    const value = attributes.email;
    if (attributes.user_id !== masUser || typeof value !== "string" || value.length > 320) return [];
    const normalized = value.trim().normalize("NFKC").toLowerCase();
    return /^[^\s@]+@[^\s@]+$/u.test(normalized) ? [normalized] : [];
  }))];
  if (normalizedEmails.length !== 1) throw new Error("allowance_identity_unavailable");
  const fingerprint = identifierFingerprint("email", normalizedEmails[0]!, rawKey);
  if (!fingerprint) throw new Error("allowance_identity_unavailable");
  return { kind: "email", fingerprint };
}
