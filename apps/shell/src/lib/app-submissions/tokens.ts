import "server-only";

import { createHash, randomBytes, randomInt } from "node:crypto";

/**
 * Developer intake tokens: `atumdev_<key id>_<secret>`.
 * - key id: 12 ASCII alphanumerics, the public lookup handle (also the stored `prefix` tail);
 * - secret: 32 random bytes, base64url (43 characters).
 * The database stores only `sha256(token)` (hex). The clear token is returned once by the
 * issuing admin route and never stored or shown again (§2.14, the `bot_api_tokens` shape).
 */
const TOKEN_PATTERN = /^atumdev_([A-Za-z0-9]{12})_[A-Za-z0-9_-]{43}$/u;
const KEY_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

export interface ParsedDeveloperToken { keyId: string; digest: string }

export function developerTokenDigest(token: string): string {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

/** `null` for anything that is not a well-formed developer token. */
export function parseDeveloperToken(token: string): ParsedDeveloperToken | null {
  const match = TOKEN_PATTERN.exec(token);
  return match ? { keyId: match[1]!, digest: developerTokenDigest(token) } : null;
}

/** A bearer credential from `Authorization: Bearer <token>`, or null. */
export function bearerToken(request: Request): string | null {
  const header = request.headers.get("authorization") ?? "";
  const match = /^Bearer ([^\s]{1,256})$/u.exec(header);
  return match ? match[1]! : null;
}

export function generateDeveloperToken(): { token: string; keyId: string; digest: string } {
  let keyId = "";
  for (let index = 0; index < 12; index += 1) keyId += KEY_ALPHABET[randomInt(KEY_ALPHABET.length)];
  const token = `atumdev_${keyId}_${randomBytes(32).toString("base64url")}`;
  return { token, keyId, digest: developerTokenDigest(token) };
}

/** A domain-proof challenge: 32 random bytes shown once; only the digest is stored (§2.12). */
export function generateChallengeToken(): { token: string; digest: string } {
  const token = randomBytes(32).toString("base64url");
  return { token, digest: createHash("sha256").update(token, "utf8").digest("hex") };
}
